//! SpdpSedpDiscovery — combined SPDP + SEDP discovery plugin.
//!
//! Wraps SpdpEndpoints and SedpEndpoints into a single Discovery vtable.
//! Wires SPDP → SEDP notification so that when SPDP discovers a remote
//! participant, SEDP immediately creates the proxy endpoints needed for
//! endpoint-level discovery and data exchange.
//!
//! Usage:
//!   const disc = try SpdpSedpDiscovery.init(alloc, transport, domain_id, period_ms);
//!   defer disc.deinit();                      // after participant.deinit()
//!   const discovery = disc.toDiscovery();
//!   // Pass discovery to DomainParticipantFactoryImpl.init(...)

const std = @import("std");
const builtin = @import("builtin");
const iface = @import("interface.zig");
const spdp = @import("spdp.zig");
const sedp = @import("sedp.zig");
const wlp_mod = @import("wlp.zig");
const type_lookup_mod = @import("type_lookup.zig");
const build_opts = @import("build_options");
const source_gate = @import("source_gate.zig");
const tr = @import("../transport/interface.zig");
const trace = @import("../trace.zig");
const header_mod = @import("../rtps/message/header.zig");
const msg_submessage = @import("../rtps/message/submessage.zig");
const writer_sm = @import("../rtps/writer_sm.zig");
const runtime_mod = @import("../runtime/core.zig");
const CloseLatch = @import("../runtime/close_latch.zig").CloseLatch;
const QueuedReceive = @import("../transport/queued_receive.zig").QueuedReceive;
const IngressBudget = @import("../transport/ingress_budget.zig").IngressBudget;
const Mutex = @import("../util/mutex.zig").Mutex;

pub const Discovery = iface.Discovery;
pub const Callbacks = iface.Callbacks;
pub const Guid = iface.Guid;
pub const Transport = tr.Transport;
const Locator = tr.Locator;
pub const ParticipantAnnouncement = iface.ParticipantAnnouncement;
pub const WriterAnnouncement = iface.WriterAnnouncement;
pub const ReaderAnnouncement = iface.ReaderAnnouncement;

pub const SpdpSedpDiscovery = struct {
    alloc: std.mem.Allocator,
    transport: Transport,
    domain_id: u32,
    announcement_period_ms: u32,
    initial_burst_extra_count: u32 = spdp.SpdpEndpoints.DEFAULT_INITIAL_BURST_EXTRA_COUNT,
    initial_burst_period_ms: u32 = spdp.SpdpEndpoints.DEFAULT_INITIAL_BURST_PERIOD_MS,
    unicast_reply_on_discovery: bool = true,
    tracer: ?trace.Tracer = null,
    spdp: *spdp.SpdpEndpoints,
    sedp: *sedp.SedpEndpoints,
    wlp: *wlp_mod.WlpEndpoints,
    type_lookup: *type_lookup_mod.TypeLookupEndpoints,
    /// Between the sources, SPDP and SEDP and the broker's view, and the
    /// participant's callbacks: one reconciled account of each entity.
    gate: source_gate.Gate = undefined,
    /// What the participant's endpoints prepared, announced by `sedp`. Kept
    /// across `reset`: a participant prepares its endpoints before it
    /// starts, and its start makes the parts new after a stopped one.
    announcements: sedp.LocalAnnouncements = .{},

    /// With a runtime (`attachRuntime`): the contexts that process received
    /// datagrams, one at a time, and run discovery timers.
    runtime: ?*runtime_mod.Runtime = null,
    ingress: runtime_mod.Context = undefined,
    ingress_latch: CloseLatch = .{},
    /// Bounds what SPDP and SEDP have queued for `ingress`, together.
    ingress_budget: IngressBudget = undefined,
    timers: runtime_mod.Context = undefined,
    timers_latch: CloseLatch = .{},
    heartbeat_timer: runtime_mod.Timer = undefined,
    heartbeats: writer_sm.HeartbeatBatch,
    /// The plugin serves one participant at a time. Once that participant
    /// has stopped it, the next one gets fresh SPDP, SEDP and WLP state, on
    /// any runtime.
    phase: enum { fresh, started, stopping, stopped } = .fresh,
    /// Guards `phase` and the replacement of the parts and runtime:
    /// participants are created and deleted on different threads.
    mu: Mutex = .{},
    test_hooks: if (builtin.is_test) TestHooks else void = if (builtin.is_test) .{} else {},
    ingress_limit: u32 = ingress_pending_limit,

    /// Seams for deterministic tests of races; absent outside test builds.
    pub const TestHooks = struct {
        /// Runs once in `stop`, after the plugin is marked stopping and
        /// before its parts stop.
        while_stopping: ?*const fn (self: *Self) void = null,
    };

    /// Bound on the datagrams queued for ingress and not yet processed. A
    /// placeholder, as the participant's own.
    pub const ingress_pending_limit: u32 = 256;

    const Self = @This();

    /// Create and wire the combined SPDP + SEDP discovery plugin.
    /// `domain_id` and `announcement_period_ms` are forwarded to SpdpEndpoints.
    pub fn init(
        alloc: std.mem.Allocator,
        transport: Transport,
        domain_id: u32,
        announcement_period_ms: u32,
    ) !*Self {
        const self = try alloc.create(Self);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .heartbeats = .{ .alloc = alloc, .transport = transport },
            .domain_id = domain_id,
            .announcement_period_ms = announcement_period_ms,
            .spdp = undefined,
            .sedp = undefined,
            .wlp = undefined,
            .type_lookup = undefined,
        };
        try self.initParts(.fresh);
        return self;
    }

    /// Creates and wires SPDP, SEDP, WLP and TypeLookup.
    /// The gate is `.fresh` (undefined) on init, or `.replace`d on reset:
    /// released once the new parts exist.
    fn initParts(self: *Self, gate: enum { fresh, replace }) !void {
        const alloc = self.alloc;
        const sp = try spdp.SpdpEndpoints.init(
            alloc,
            self.transport,
            self.domain_id,
            self.announcement_period_ms,
        );
        errdefer sp.deinit();
        sp.setInitialBurst(self.initial_burst_extra_count, self.initial_burst_period_ms);
        sp.setUnicastReplyOnDiscovery(self.unicast_reply_on_discovery);

        const se = try sedp.SedpEndpoints.init(alloc, self.transport);
        errdefer se.deinit();
        se.useAnnouncements(&self.announcements);

        const wl = try wlp_mod.WlpEndpoints.init(alloc, self.transport);
        errdefer wl.deinit();

        const tl = try type_lookup_mod.TypeLookupEndpoints.init(alloc, self.transport);
        errdefer tl.deinit();

        self.spdp = sp;
        self.sedp = se;
        self.wlp = wl;
        self.type_lookup = tl;
        if (gate == .replace) self.gate.deinit();
        self.gate.init(alloc, sp, se);
        if (self.tracer) |t| {
            sp.setTracer(t);
            se.setTracer(t);
            wl.setTracer(t);
            tl.setTracer(t);
        }

        // Only direct discovery starts SEDP. WLP and TypeLookup follow
        // the participant installed by the gate, from either source.
        sp.setSedp(se, sedp.SedpEndpoints.onParticipantDiscovered, sedp.SedpEndpoints.onParticipantLost);

        // WLP and TypeLookup share SEDP's metatraffic unicast listener rather
        // than opening a second one on the same port (see sedp.zig's
        // setWlpDispatch).
        se.setWlpDispatch(self, tryHandle);

        // Wire SEDP → SPDP relay: unicast SPDP responses arrive on the metatraffic
        // unicast port (RTPS §9.6.1.1), which SEDP owns.  Forward them to SPDP.
        se.setSpdpRelay(sp, spdp.SpdpEndpoints.handleRelayedData);
        // Wire SPDP → SEDP relay: peers (e.g. CycloneDDS via set-cover across
        // multiple readers) may send SEDP/WLP/TypeLookup traffic to the
        // metatraffic multicast port (RTPS §9.6.1.1), which SPDP owns.
        sp.setMulticastMetatrafficFn(se, sedp.SedpEndpoints.handleMulticastMetatraffic);
        // Wire SEDP → SPDP BYE: SPDP participant BYE messages arriving on the
        // metatraffic unicast port are forwarded to the SPDP handler.
        se.setSpdpByeFn(sp, spdp.SpdpEndpoints.removePeer);
        // Wire SPDP silence detection → SEDP liveness probe.
        sp.setBeginProbeFn(se, sedp.SedpEndpoints.beginProbe);
        // Wire SEDP probe result → SPDP participant eviction/renewal.
        se.setProbeResultFn(sp, spdp.SpdpEndpoints.onProbeResult);
        // Wire SEDP-traffic-seen → SPDP: stop targeted-retransmit once real SEDP
        // endpoint data has been received from a peer.
        se.setSedpSeenFn(sp, spdp.SpdpEndpoints.markSedpSeen);
    }

    /// Frees SPDP, SEDP, WLP and TypeLookup and, with a runtime, its closed
    /// contexts.
    fn deinitParts(self: *Self) void {
        self.gate.deinit();
        self.type_lookup.deinit();
        self.wlp.deinit();
        self.sedp.deinit();
        self.spdp.deinit();
        if (self.runtime != null) {
            self.ingress.deinit();
            self.timers.deinit();
            self.ingress_budget.deinit();
        }
    }

    pub fn setInitialBurst(self: *Self, extra_count: u32, period_ms: u32) void {
        self.initial_burst_extra_count = extra_count;
        self.initial_burst_period_ms = period_ms;
        self.spdp.setInitialBurst(extra_count, period_ms);
    }

    pub fn setUnicastReplyOnDiscovery(self: *Self, enabled: bool) void {
        self.unicast_reply_on_discovery = enabled;
        self.spdp.setUnicastReplyOnDiscovery(enabled);
    }

    pub fn deinit(self: *Self) void {
        self.deinitParts();
        self.announcements.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Gives a participant after a stopped one, or one on another runtime
    /// than a participant that never started, the state of a new plugin on
    /// `rt`: nothing of the earlier participant's peers or announcements
    /// remains. What endpoints prepared (`announcements`) is kept: the new
    /// parts announce it. Unstarted or stopped, the old parts have nothing
    /// armed or queued. With `mu` held.
    fn reset(self: *Self, rt: ?*runtime_mod.Runtime) !void {
        std.debug.assert(self.phase == .fresh or self.phase == .stopped);
        const sp = self.spdp;
        const se = self.sedp;
        const wl = self.wlp;
        const tl = self.type_lookup;
        try self.initParts(.replace);
        tl.deinit();
        wl.deinit();
        se.deinit();
        sp.deinit();
        if (self.runtime != null) {
            self.ingress.deinit();
            self.timers.deinit();
            self.ingress_budget.deinit();
        }
        self.runtime = null;
        self.ingress_latch = .{};
        self.timers_latch = .{};
        self.phase = .fresh;
        if (rt) |r| self.attachParts(r);
    }

    /// Runs discovery on `rt` instead of threads of its own: SPDP's
    /// announcements and lease checks and the built-in writers' heartbeats
    /// are timers on its clock, and what discovery receives is queued for
    /// its ingress context (docs/design/concurrency/runtime.md#thread-mapping).
    /// Call before `start`; attaching the runtime already attached is a
    /// no-op. A started plugin stays on its runtime until it has stopped;
    /// after that, the next participant's runtime replaces it.
    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime) error{ AttachedElsewhere, OutOfMemory }!void {
        self.mu.lock();
        defer self.mu.unlock();
        switch (self.phase) {
            .started, .stopping => if (self.runtime != rt) return error.AttachedElsewhere,
            .stopped => try self.reset(rt),
            .fresh => if (self.runtime) |cur| {
                if (cur != rt) try self.reset(rt);
            } else self.attachParts(rt),
        }
    }

    /// Configure the discovery ingress receive queue limit before `attachRuntime`.
    pub fn setIngressPendingLimit(self: *Self, limit: u32) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.ingress_limit = @max(1, limit);
    }

    /// Puts the parts' work on `rt`, in new contexts.
    fn attachParts(self: *Self, rt: *runtime_mod.Runtime) void {
        self.runtime = rt;
        self.ingress = runtime_mod.Context.init(rt, @max(1, self.ingress_limit));
        self.ingress.on_closed = self.ingress_latch.hook();
        // Only timer fires run here, with internal credit.
        self.timers = runtime_mod.Context.init(rt, 0);
        self.timers.on_closed = self.timers_latch.hook();
        self.heartbeat_timer = runtime_mod.Timer.init(&self.timers, onHeartbeatTimer);
        self.ingress_budget = QueuedReceive.budgetFor(&self.ingress);
        self.spdp.attachRuntime(rt, &self.ingress, &self.ingress_budget, &self.timers);
        self.sedp.attachRuntime(rt, &self.ingress, &self.ingress_budget);
        self.wlp.attachRuntime(rt);
        self.type_lookup.attachRuntime(rt, &self.timers);
    }

    /// Set the wire tracer on SPDP, SEDP, WLP and TypeLookup state machines.
    /// Call before the factory creates a participant (before `start()` is invoked).
    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
        self.spdp.setTracer(t);
        self.sedp.setTracer(t);
        self.wlp.setTracer(t);
        self.type_lookup.setTracer(t);
    }

    pub fn toDiscovery(self: *Self) Discovery {
        return .{ .ctx = self, .vtable = &vtable };
    }

    // ── Discovery vtable ──────────────────────────────────────────────────────

    const vtable = Discovery.Vtable{
        .start = vtStart,
        .stop = vtStop,
        .prepare_writer = vtPrepareWriter,
        .adopt_writer = vtAdoptWriter,
        .abandon_writer = vtAbandonWriter,
        .announce_writer = vtAnnounceWriter,
        .retract_writer = vtRetractWriter,
        .prepare_reader = vtPrepareReader,
        .adopt_reader = vtAdoptReader,
        .abandon_reader = vtAbandonReader,
        .announce_reader = vtAnnounceReader,
        .retract_reader = vtRetractReader,
        .deinit = vtDeinit,
        .wlp_tick = vtWlpTick,
        .attach_runtime = vtAttachRuntime,
        .update_locators = vtUpdateLocators,
        .update_user_data = vtUpdateUserData,
        .copy_local_sample = vtCopyLocalSample,
        .committed_endpoints = vtCommittedEndpoints,
        .set_endpoint_observer = vtSetEndpointObserver,
        .broker_evidence = vtBrokerEvidence,
        .set_ingress_pending_limit = vtSetIngressPendingLimit,
        .type_judgement = vtTypeJudgement,
    };

    /// Asks only while discovery runs.
    fn vtTypeJudgement(ctx: *anyopaque, query: *const iface.TypeQuery) ?iface.TypeJudgement {
        if (!build_opts.type_lookup) return .unresolved;
        const self: *Self = @ptrCast(@alignCast(ctx));
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.phase != .started) return null;
        }
        return self.type_lookup.judgement(query);
    }

    /// Only while discovery runs: the participant stops what feeds this
    /// before it stops discovery.
    fn vtBrokerEvidence(ctx: *anyopaque, ev: *const iface.BrokerEvidence) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.phase != .started) return;
        }
        self.gate.broker(ev);
    }

    fn vtCommittedEndpoints(ctx: *anyopaque, alloc: std.mem.Allocator) error{OutOfMemory}![]iface.CommittedEndpoint {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.announcements.committed(alloc);
    }

    fn vtSetEndpointObserver(ctx: *anyopaque, observer: ?iface.EndpointObserver) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.setObserver(observer);
    }

    /// SPDP's announced payload.
    fn vtCopyLocalSample(ctx: *anyopaque, alloc: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.spdp.copyLocalSample(alloc);
    }

    /// SPDP's announcement carries it.
    fn vtUpdateUserData(ctx: *anyopaque, user_data: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.phase != .started) return;
        }
        return self.spdp.updateUserData(user_data);
    }

    /// Only SPDP's announcement carries locators. This participant's own
    /// SEDP and WLP proxies keep the ones it started with: they include
    /// loopback, which always reaches it.
    fn vtUpdateLocators(ctx: *anyopaque, metatraffic_unicast: []const Locator, default_unicast: []const Locator) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.phase != .started) return;
        }
        return self.spdp.updateLocators(metatraffic_unicast, default_unicast);
    }

    fn vtAttachRuntime(ctx: *anyopaque, rt: *runtime_mod.Runtime) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.attachRuntime(rt);
    }

    fn vtSetIngressPendingLimit(ctx: *anyopaque, limit: u32) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.setIngressPendingLimit(limit);
    }

    fn vtWlpTick(ctx: *anyopaque, now_ns: i64, info: iface.WlpTickInfo) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.wlp.tick(now_ns, info);
    }

    fn vtStart(
        ctx: *anyopaque,
        local: *const ParticipantAnnouncement,
        cbs: *const Callbacks,
    ) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        {
            self.mu.lock();
            defer self.mu.unlock();
            switch (self.phase) {
                // Another participant's: one at a time.
                .started, .stopping => return error.AlreadyStarted,
                // On the runtime the participant attached, if any.
                .stopped => try self.reset(self.runtime),
                .fresh => {},
            }
            self.phase = .started;
        }
        // The participant stops only what started.
        errdefer self.stopParts();
        // WLP has no listener of its own: it receives through SEDP's, which
        // hands it what SEDP's endpoints do not take, from the moment SEDP
        // listens (on the runtime, in a runtime context as that happens). So
        // its endpoints exist first. SEDP then listens before SPDP fires its
        // initial announcement and remote peers begin sending SEDP and WLP
        // traffic.
        // This participant's tracer, replacing the one a previous
        // participant's start installed.
        self.setTracer(local.tracer orelse trace.Tracer.noop());
        // The sources report through the gate.
        self.gate.setRemoteEndpointLimit(local.max_remote_endpoints, local.guid.prefix);
        self.gate.setRemoteParticipantLimit(local.max_remote_participants);
        const up = self.gate.start(cbs);
        errdefer self.gate.stop();
        try self.wlp.start(local, up);
        // The type metadata of this participant's topic types is announced
        // on its endpoints (PID_TYPE_INFORMATION) and served; peers' types
        // are fetched.
        const type_lookup = build_opts.type_lookup and local.type_lookup;
        if (type_lookup) try self.type_lookup.start(local, up);
        self.gate.wlp = self.wlp;
        self.gate.type_lookup = if (type_lookup) self.type_lookup else null;
        try self.sedp.start(local, up);
        if (self.runtime) |rt| {
            for (self.builtinWriters()) |maybe| {
                if (maybe) |w| w.useSharedHeartbeat();
            }
            _ = rt.armTimer(&self.heartbeat_timer, rt.clock.nowNs() + writer_sm.StatefulWriter.HB_INTERVAL_NS);
        }

        // SPDP deliberately never "discovers" this participant itself (see
        // spdp.zig's processSpdpPayload "ignore our own announcements" check --
        // a legitimate anti-echo optimization: a participant already knows its
        // own info, it doesn't need to receive its own multicast back to learn
        // it). But SEDP's built-in publications/subscriptions writer<->reader
        // matching is bootstrapped ONLY via that same SPDP "participant
        // discovered" notification (see sedp.onParticipantDiscovered, wired
        // below via setSedp) -- so without this call, the local participant's
        // own SEDP built-in writers never get a matched-reader-proxy for its
        // own SEDP built-in readers, and endpoint-discovery data for user
        // topics never transmits between a participant and itself, at any
        // timing: a writer and reader on the same participant/topic would
        // never match over the real transport.
        //
        // Fix: call the exact same function SPDP uses for every genuinely
        // remote discovered participant, once, for ourselves -- reusing the
        // proven-correct proxy-wiring/data-exchange path rather than adding a
        // separate self-matching shortcut. ParticipantAnnouncement and
        // ParticipantData share every field this needs (see interface.zig);
        // vendor_id uses the same VENDOR_ID constant SPDP stamps on its own
        // outgoing announcement.
        //
        // default_unicast/multicast_locators_for_data must mirror the plain
        // default_unicast/multicast_locators fields, NOT their zero default:
        // sedp.zig's handleEndpointChange falls back to participant_locs'
        // *_for_data fields specifically (the locators reachable by this
        // participant's user-data transport) when an endpoint's own
        // announcement omits explicit locators (the normal case -- zzdds
        // never sets per-endpoint locators locally). For a real remote
        // participant, spdp.zig's filterKnownParticipantLocators populates
        // these by duplicating the plain locators whenever no data_reachable
        // override is configured (the common case, matched here) -- leaving
        // them at `&.{}` would make every local writer/reader look
        // unreachable and silently drop the match without a real proxy.
        const self_data = iface.ParticipantData{
            .guid = local.guid,
            .domain_id = local.domain_id,
            .domain_tag = local.domain_tag,
            .name = local.name,
            .user_data = local.user_data,
            .metatraffic_unicast_locators = local.metatraffic_unicast_locators,
            .metatraffic_multicast_locators = local.metatraffic_multicast_locators,
            .default_unicast_locators = local.default_unicast_locators,
            .default_multicast_locators = local.default_multicast_locators,
            .default_unicast_locators_for_data = local.default_unicast_locators,
            .default_multicast_locators_for_data = local.default_multicast_locators,
            .lease_duration_ms = local.lease_duration_ms,
            .builtin_endpoint_set = local.builtin_endpoint_set,
            .vendor_id = header_mod.VENDOR_ID,
        };
        sedp.SedpEndpoints.onParticipantDiscovered(self.sedp, &self_data);
        wlp_mod.WlpEndpoints.onParticipantDiscovered(self.wlp, &self_data);

        // Peers learn of the TypeLookup service from the participant sample. Our
        // own endpoints don't use it, so the self-match above leaves it out.
        var announced = local.*;
        if (type_lookup) announced.builtin_endpoint_set |= type_lookup_mod.advertised_endpoints;
        try self.spdp.start(&announced, up);
    }

    fn builtinWriters(self: *Self) [5]?*writer_sm.StatefulWriter {
        return .{ self.sedp.pub_writer, self.sedp.sub_writer, self.wlp.pair.writer, self.type_lookup.requests.writer, self.type_lookup.replies.writer };
    }

    fn onHeartbeatTimer(timer: *runtime_mod.Timer, turn: *runtime_mod.Turn) void {
        const self: *Self = @fieldParentPtr("heartbeat_timer", timer);
        const writers = self.builtinWriters();
        for (writers) |maybe| {
            if (maybe) |w| w.collectPeriodicHeartbeats(&self.heartbeats);
        }
        self.heartbeats.flush();
        for (writers) |maybe| {
            if (maybe) |w| {
                w.checkProbeDeadlines();
                w.checkConnectionGenerations();
            }
        }
        self.mu.lock();
        defer self.mu.unlock();
        if (self.phase == .started)
            _ = turn.runtime.armTimer(timer, turn.now_ns + writer_sm.StatefulWriter.HB_INTERVAL_NS);
    }

    fn vtStop(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.stopParts();
    }

    /// SEDP's receive-side fallback, for what its own endpoints don't take.
    fn tryHandle(ctx: *anyopaque, sm: msg_submessage.SubMessage, src_prefix: iface.GuidPrefix) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return wlp_mod.WlpEndpoints.tryHandleFromSedp(self.wlp, sm, src_prefix) or
            type_lookup_mod.TypeLookupEndpoints.tryHandle(self.type_lookup, sm, src_prefix);
    }

    fn stopParts(self: *Self) void {
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.phase != .started) return;
            // Not replaced while they stop.
            self.phase = .stopping;
        }
        if (builtin.is_test) {
            if (self.test_hooks.while_stopping) |hook| {
                self.test_hooks.while_stopping = null;
                hook(self);
            }
        }
        if (self.runtime) |rt| rt.cancelTimer(&self.heartbeat_timer);
        self.spdp.stop();
        self.type_lookup.stop();
        self.wlp.stop();
        self.sedp.stop();
        self.gate.stop();
        if (self.runtime != null) {
            // Unlistened and disarmed above: what is queued is dropped, and a
            // turn running elsewhere finishes first. Never stopped from
            // inside one of these turns: participant deletion does not run
            // in discovery's work.
            const ingress_closed = self.ingress_latch.close(&self.ingress, QueuedReceive.discard);
            const timers_closed = self.timers_latch.close(&self.timers, discardTimer);
            std.debug.assert(ingress_closed and timers_closed);
            self.heartbeats.deinit();
        }
        self.mu.lock();
        defer self.mu.unlock();
        self.phase = .stopped;
    }

    /// A queued fire is the timer's own embedded request: nothing to free.
    fn discardTimer(_: *runtime_mod.Request) void {}

    fn vtPrepareWriter(ctx: *anyopaque, info: *const iface.WriterAnnouncement) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.announcements.prepareWriter(self.alloc, info);
    }

    fn vtAdoptWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.adoptWriter(guid);
    }

    fn vtAbandonWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.abandonWriter(guid);
    }

    fn vtAnnounceWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.announceWriter(guid);
    }

    fn vtRetractWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.retractWriter(guid);
    }

    fn vtPrepareReader(ctx: *anyopaque, info: *const iface.ReaderAnnouncement) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.announcements.prepareReader(self.alloc, info);
    }

    fn vtAdoptReader(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.adoptReader(guid);
    }

    fn vtAbandonReader(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.abandonReader(guid);
    }

    fn vtAnnounceReader(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.announceReader(guid);
    }

    fn vtRetractReader(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.announcements.retractReader(guid);
    }

    fn vtDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deinit();
    }
};

test "a reset releases the gate it replaces" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const d = try SpdpSedpDiscovery.init(alloc, mt.transport(), 0, 1000);
    defer d.deinit();

    const Silent = struct {
        fn participant(_: *anyopaque, _: *const iface.ParticipantData) void {}
        fn guid(_: *anyopaque, _: iface.Guid) void {}
        fn writer(_: *anyopaque, _: *const iface.WriterData) void {}
        fn reader(_: *anyopaque, _: *const iface.ReaderData) void {}
        fn wlp(_: *anyopaque, _: iface.GuidPrefix, _: u8) void {}
    };
    var ctx: u8 = 0;
    const cbs: Callbacks = .{
        .ctx = &ctx,
        .on_participant_discovered = Silent.participant,
        .on_participant_lost = Silent.guid,
        .on_writer_discovered = Silent.writer,
        .on_writer_lost = Silent.guid,
        .on_reader_discovered = Silent.reader,
        .on_reader_lost = Silent.guid,
        .on_wlp_alive = Silent.wlp,
    };
    // The gate keeps a broker endpoint record, and its evidence.
    const prefix: iface.GuidPrefix = .{ .bytes = @splat(0x33) };
    const w: iface.Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    const record = try sedp.encodeWriterData(alloc, &.{
        .guid = w,
        .participant_guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0xc1 } },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    defer alloc.free(record);
    _ = d.gate.start(&cbs);
    d.gate.broker(&.{ .kind = .writer, .guid = std.mem.toBytes(w), .change = .{ .upsert = .{
        .version = .{ .incarnation = @splat(1), .revision = 1 },
        .vendor_id = @import("../rtps/message/header.zig").VENDOR_ID,
        .payload = record,
    } } });
    try std.testing.expectEqual(@as(u32, 1), d.gate.kept.count());
    d.gate.stop();
    d.phase = .stopped;
    try d.reset(null);
}
