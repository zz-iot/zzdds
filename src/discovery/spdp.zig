//! SPDP — Simple Participant Discovery Protocol (RTPS 2.5 §8.5.3).
//!
//! SpdpEndpoints manages the two SPDP built-in endpoints:
//!   - StatelessWriter: periodically multicasts SPDPdiscoveredParticipantData
//!   - StatelessReader: receives those announcements from peers
//!
//! On `start()`:
//!   1. Serialise the local ParticipantAnnouncement to PL-CDR and write it into
//!      the StatelessWriter cache.
//!   2. Register the SPDP multicast locator as the writer's reader-locator.
//!   3. Call transport.listen + joinMulticast on the SPDP multicast port.
//!   4. On a runtime (`attachRuntime`), arm timers: one for the next
//!      announcement, which calls reannounce() (bumping the SN before
//!      resending), and one for the earliest lease expiry or liveness probe
//!      (docs/design/concurrency/runtime.md#thread-mapping). No thread is
//!      started.
//!
//! PL-CDR encoding is hand-written (no dependency on zidl-generated code here).

const std = @import("std");
const WideValue = @import("../util/wide_value.zig").WideValue;
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const iface = @import("interface.zig");
const origin = @import("origin.zig");
const wire_codec = @import("wire_codec.zig");
const tr_iface = @import("../transport/interface.zig");
const guid_mod = @import("../rtps/guid.zig");
const pid_mod = @import("../rtps/pid.zig");
const writer_sm_mod = @import("../rtps/writer_sm.zig");
const reader_sm_mod = @import("../rtps/reader_sm.zig");
const parser_mod = @import("../rtps/message/parser.zig");
const history_mod = @import("../rtps/history.zig");
const mutex_mod = @import("../util/mutex.zig");
const time_mod = @import("../util/time.zig");
const sn_mod = @import("../rtps/sequence_number.zig");
const header_mod = @import("../rtps/message/header.zig");
const bootstrap_rtps = @import("../broker/bootstrap_rtps.zig");
const runtime_mod = @import("../runtime/core.zig");
const QueuedReceive = @import("../transport/queued_receive.zig").QueuedReceive;
const IngressBudget = @import("../transport/ingress_budget.zig").IngressBudget;
const zidl_cdr = @import("zidl_cdr");
const Disc = @import("zzdds_disc_generated");

const Transport = tr_iface.Transport;
const Locator = tr_iface.Locator;
const LocatorKind = tr_iface.LocatorKind;
const LocatorWire = tr_iface.LocatorWire;
const ReceiveHandler = tr_iface.ReceiveHandler;
const Guid = guid_mod.Guid;
const GuidPrefix = guid_mod.GuidPrefix;
const EntityIds = guid_mod.EntityIds;
const StatelessWriter = writer_sm_mod.StatelessWriter;
const StatelessReader = reader_sm_mod.StatelessReader;
const CacheChange = history_mod.CacheChange;
const ChangeKind = history_mod.ChangeKind;
const RtpsTimestamp = time_mod.RtpsTimestamp;
const Mutex = mutex_mod.Mutex;
const SequenceNumber = sn_mod.SequenceNumber;
const Callbacks = iface.Callbacks;
const ParticipantAnnouncement = iface.ParticipantAnnouncement;
const ParticipantData = iface.ParticipantData;
const Discovery = iface.Discovery;
const BuiltinEndpointSet = pid_mod.BuiltinEndpointSet;

/// Floor for genuine SPDP re-announcement intervals fed into the EMA in
/// processSpdpPayload. Real-world SPDP periods are seconds, never sub-100ms;
/// anything faster is almost certainly duplicate delivery of the same
/// announcement (e.g. a multi-homed peer transmitting redundantly across
/// several local interfaces), not a legitimately fast announcer.
const MIN_PLAUSIBLE_INTERVAL_NS: i64 = 50_000_000; // 50ms

/// Cap on the announcement silence that starts a liveness probe. The trigger
/// is min(3x the observed interval, this), so a peer announcing frequently
/// (every 100 ms, say: a 300 ms trigger) is probed quickly, and one whose
/// interval is unknown or very long still is within 5 s.
const MAX_PROBE_TRIGGER_NS: i64 = 5_000_000_000;

/// How long one liveness-probe attempt waits for an ACKNACK.
const PROBE_TIMEOUT_NS: i64 = 1_000_000_000;

/// Liveness-probe attempts before a silent participant is lost, unless its
/// lease runs out first: one lost HEARTBEAT or ACKNACK is not a lost peer.
pub const PROBE_ATTEMPTS: u8 = 3;

// ── State for one known remote participant ────────────────────────────────────

pub const KnownParticipant = struct {
    data: ParticipantData,
    /// Monotonic expiry timestamp in ns (from timer_clock.nowNs()).
    expires_ns: i64,
    alloc: std.mem.Allocator,
    /// Monotonic timestamp (ns) of the most recently received SPDP announcement.
    last_seen_ns: i64,
    /// Smoothed (EMA) inter-announcement interval in ns; 0 until two announcements observed.
    observed_interval_ns: i64,
    /// True while a liveness probe is outstanding for this participant.
    probe_active: bool,
    /// While a probe is outstanding: when its current attempt fails. A
    /// failure reported before then belongs to an earlier attempt (each of
    /// the SEDP writers probing reports its own).
    probe_deadline_ns: i64 = 0,
    /// Attempts of the outstanding probe that have failed.
    probe_failures: u8 = 0,
    /// SPDP builtin writer SN of the most recently processed announcement. Multi-homed
    /// peers commonly resend the *same* SPDP sample redundantly across several local
    /// interfaces within microseconds of each other; a repeated SN identifies that as
    /// duplicate delivery rather than a genuine (fast) re-announcement, so it doesn't
    /// poison observed_interval_ns. See processSpdpPayload.
    last_writer_sn: SequenceNumber,
    /// True once real SEDP endpoint traffic (a DiscoveredWriterData or
    /// DiscoveredReaderData) has been received from this participant. Set by
    /// SEDP via markSedpSeen; carried forward across re-announcements (a fresh
    /// decode always starts false). See the SEDP-traffic-seen heuristic in
    /// processSpdpPayload.
    sedp_seen: bool,

    /// When this participant's silence starts a liveness probe, unless one
    /// is outstanding or no announcement has been timed yet.
    fn probeDueNs(self: *const KnownParticipant) ?i64 {
        if (self.probe_active or self.last_seen_ns <= 0) return null;
        const trigger = if (self.observed_interval_ns > 0)
            @min(3 * self.observed_interval_ns, MAX_PROBE_TRIGGER_NS)
        else
            MAX_PROBE_TRIGGER_NS;
        return self.last_seen_ns + trigger;
    }

    /// When this participant next needs a lease check: its expiry or its
    /// probe, whichever is first.
    fn checkDueNs(self: *const KnownParticipant) i64 {
        const probe = self.probeDueNs() orelse return self.expires_ns;
        return @min(probe, self.expires_ns);
    }

    pub fn deinit(self: *KnownParticipant) void {
        self.alloc.free(self.data.domain_tag);
        self.alloc.free(self.data.name);
        self.alloc.free(self.data.user_data);
        self.alloc.free(self.data.metatraffic_unicast_locators);
        self.alloc.free(self.data.metatraffic_multicast_locators);
        self.alloc.free(self.data.default_unicast_locators);
        self.alloc.free(self.data.default_multicast_locators);
        self.alloc.free(self.data.default_unicast_locators_for_data);
        self.alloc.free(self.data.default_multicast_locators_for_data);
    }
};

// ── SpdpEndpoints ─────────────────────────────────────────────────────────────

/// SPDP built-in endpoints and their announcement and lease timers.
/// Implements SPDP participant discovery only. Endpoint announce/retract vtable
/// methods are no-ops here; `SpdpSedpDiscovery` composes this with `SedpEndpoints`
/// and routes endpoint discovery calls to SEDP.
pub const SpdpEndpoints = struct {
    alloc: std.mem.Allocator,
    transport: Transport,
    domain_id: u32,
    /// Guarded by `mu`. The local participant's domain tag, owned, set by
    /// `start` with `callbacks`: an announcement is taken only when its
    /// domain ID and tag both match (RTPS 2.5 §8.5.5.1).
    domain_tag: []u8 = &.{},

    // RTPS state machines
    //
    // `writer` starts null and is published exactly once, in `start()`, under
    // `mu`. Every other read/write of this field must also go under `mu` (a
    // snapshot-then-release pattern — never call into the writer itself while
    // holding `mu`, per the lock-order note on `processSpdpPayload`) even
    // though the pointer itself never changes after publication: without that,
    // the initial publish and a concurrent early read (e.g. from the receive
    // thread right after `transport.listen()` is wired up) race per TSan.
    writer: ?*StatelessWriter,
    reader: StatelessReader,

    // Known remote participants (protected by mu)
    mu: Mutex,
    known: std.AutoHashMap(GuidPrefix, KnownParticipant),
    unsupported_locator_mu: Mutex,
    unsupported_locator_kinds: std.AutoHashMap(i32, void),

    announcement_period_ms: u32,
    initial_burst_extra_count: u32 = DEFAULT_INITIAL_BURST_EXTRA_COUNT,
    initial_burst_period_ms: u32 = DEFAULT_INITIAL_BURST_PERIOD_MS,
    /// Guarded by `mu`. When true (default), incumbents whose startup burst has
    /// finished send an immediate unicast SPDP reply to newly discovered peers.
    unicast_reply_on_discovery: bool = true,
    /// Guarded by `mu`. Remaining extra startup resends before switching to the
    /// steady-state / fast-announce periodic schedule.
    startup_burst_remaining: u32 = 0,
    /// Guarded by `mu`. Lightweight xorshift64 PRNG state for ±25% burst jitter.
    jitter_state: u64 = 0,

    /// With a runtime (`attachRuntime`), received datagrams are queued for a
    /// runtime context, and announcements and lease checks are timers in a
    /// context of their own. Without one, nothing announces periodically or
    /// checks leases: tests drive `checkLeases` themselves.
    runtime: ?*runtime_mod.Runtime = null,
    rx: QueuedReceive = undefined,
    announce_timer: runtime_mod.Timer = undefined,
    lease_timer: runtime_mod.Timer = undefined,
    /// Guarded by `mu`. When the last announcement (regular or startup burst) went out.
    last_announce_ns: i64 = 0,
    /// Guarded by `mu`. When the last fresh-SN regular announcement went out.
    last_regular_announce_ns: i64 = 0,
    /// Guarded by `mu`. Set by `stop`, after which nothing re-arms.
    timers_stopping: bool = false,

    // Set in start()
    callbacks: ?*const Callbacks,
    spdp_multicast_port: u16,
    /// Guarded by `announce_mu`. The local participant's announcement, its
    /// slices owned, for encoding it again with new locators
    /// (updateLocators). Null before `start`.
    local: ?ParticipantAnnouncement = null,
    /// Guarded by `announce_mu`. `local`, encoded: what each announcement
    /// sends.
    local_payload: ?[]u8, // PL-CDR bytes, owned
    /// Orders replacing the announcement with writing it to the writer.
    /// Taken before `mu`, and before the writer's own locks.
    announce_mu: Mutex = .{},

    // Pluggable clock (default: realtime; swap for ManualClock in tests).
    clock: time_mod.Clock,

    // Wire trace (zero-size when disabled).
    tracer: trace.Tracer,

    // SEDP callbacks: called when a participant is (re-)discovered, so SEDP
    // can wire up the RTPS proxies, and when it is lost, so SEDP can drop them.
    on_participant_discovered_sedp: ?*const fn (
        ctx: *anyopaque,
        data: *const ParticipantData,
    ) void,
    on_participant_lost_sedp: ?*const fn (ctx: *anyopaque, prefix: GuidPrefix) void,
    sedp_ctx: ?*anyopaque,
    // Relay for non-SPDP metatraffic (SEDP, WLP, TypeLookup) arriving on the
    // metatraffic multicast port (RTPS §9.6.1.1).
    multicast_metatraffic_fn: ?*const fn (*anyopaque, []const u8, Locator, tr_iface.Channel) void = null,
    multicast_metatraffic_ctx: ?*anyopaque = null,

    // Held from a participant's addition to or removal from `known` until
    // the callbacks reporting it have returned, so those reports reach
    // DCPS and SEDP in the order the changes happened: a loss reported
    // after the rediscovery that followed it would undo the rediscovery's
    // matches. Taken before `mu`.
    lifecycle_mu: Mutex,

    // Fast-announce: when a new participant is discovered, halve the announcement
    // period for 2× the normal period instead of blasting an immediate unicast
    // reply (which causes an N² burst when N participants start simultaneously).
    // Monotonic ns timestamp; 0 = not in fast mode. Written by discovery callbacks,
    // read by the announcement timer — accessed via atomic to avoid needing the mutex.
    fast_announce_until_ns: WideValue(i64),

    // Liveness probe: when SPDP silence exceeds the probe trigger threshold,
    // SPDP calls begin_probe_fn to start a directed non-final HB probe via the
    // SEDP reliable writers.  The probe result fires back via onProbeResult.
    begin_probe_fn: ?*const fn (*anyopaque, GuidPrefix, i64) void,
    begin_probe_ctx: ?*anyopaque,

    // Set in start() from ParticipantAnnouncement.data_reachable. Null (the
    // default) means the local participant's data transport is the same as
    // this discovery transport — see filterKnownParticipantLocators.
    data_reachable: ?iface.DataLocatorReachability,

    // Whether start() bound a receive handler on spdp_multicast_port.
    multicast_listening: bool = false,
    // Optional cap on distinct remote participants retained in `known` (0 = unlimited).
    max_remote_participants: u32 = 0,
    /// Off, peers' announcements are ignored (`ParticipantAnnouncement`),
    /// and nothing is announced periodically.
    peer_discovery: bool = true,
    /// Peers' announcements ignored without peer discovery.
    ignored_announcements: std.atomic.Value(u32) = .init(0),
    // Remote SPDP announcements dropped because `max_remote_participants` was reached.
    remote_participant_drops: std.atomic.Value(u32) = .init(0),

    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        transport: Transport,
        domain_id: u32,
        announcement_period_ms: u32,
    ) !*Self {
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .domain_id = domain_id,
            .writer = null,
            .reader = StatelessReader.init(Guid{
                .prefix = GuidPrefix.unknown,
                .entity_id = EntityIds.spdp_builtin_participant_reader,
            }),
            .mu = .{},
            .known = std.AutoHashMap(GuidPrefix, KnownParticipant).init(alloc),
            .unsupported_locator_mu = .{},
            .unsupported_locator_kinds = std.AutoHashMap(i32, void).init(alloc),
            .announcement_period_ms = announcement_period_ms,
            .callbacks = null,
            .spdp_multicast_port = 0,
            .local_payload = null,
            .clock = time_mod.monotonicClock(),
            .tracer = trace.Tracer.noop(),
            .on_participant_discovered_sedp = null,
            .on_participant_lost_sedp = null,
            .sedp_ctx = null,
            .lifecycle_mu = .{},
            .fast_announce_until_ns = WideValue(i64).init(0),
            .begin_probe_fn = null,
            .begin_probe_ctx = null,
            .data_reachable = null,
        };
        return self;
    }

    pub const DEFAULT_INITIAL_BURST_EXTRA_COUNT: u32 = 2;
    pub const DEFAULT_INITIAL_BURST_PERIOD_MS: u32 = 100;

    /// Configure the extra startup SPDP announcement burst (must be called before `start`).
    /// `extra_count = 0` disables the startup burst.
    pub fn setInitialBurst(self: *Self, extra_count: u32, period_ms: u32) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.initial_burst_extra_count = extra_count;
        self.initial_burst_period_ms = period_ms;
    }

    /// Enable or disable immediate targeted unicast SPDP replies when an
    /// incumbent discovers a new remote participant.
    pub fn setUnicastReplyOnDiscovery(self: *Self, enabled: bool) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.unicast_reply_on_discovery = enabled;
    }

    pub fn deinit(self: *Self) void {
        // No other thread should still be touching `self` by this point
        // (callers must `stop()`, which cancels the timers and unlistens
        // the receive callback, before `deinit()`), but the lock is cheap and
        // keeps every access to `self.writer` uniformly guarded.
        self.mu.lock();
        const w_opt = self.writer;
        self.mu.unlock();
        if (w_opt) |w| w.deinit();
        if (self.local_payload) |p| self.alloc.free(p);
        if (self.local) |*l| freeLocal(self.alloc, l);
        self.alloc.free(self.domain_tag);
        var it = self.known.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit();
        self.known.deinit();
        self.unsupported_locator_mu.lock();
        self.unsupported_locator_kinds.deinit();
        self.unsupported_locator_mu.unlock();
        self.alloc.destroy(self);
    }

    /// Override the wire tracer used by the SPDP StatelessWriter.
    /// Must be called before `start()` to take effect.
    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
    }

    /// Swap the clock implementation. Pass a ManualClock for deterministic tests.
    pub fn setClock(self: *Self, c: time_mod.Clock) void {
        self.clock = c;
    }

    /// Runs on `rt`, on its clock: received datagrams are processed in
    /// `ingress`, and announcements and lease checks are timers in `timers`.
    /// Call once, before `start`.
    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime, ingress: *runtime_mod.Context, budget: *IngressBudget, timers: *runtime_mod.Context) void {
        self.runtime = rt;
        self.clock = rt.clock;
        self.rx = QueuedReceive.init(self.alloc, ingress, budget, .{ .ctx = self, .on_receive = onReceive });
        self.announce_timer = runtime_mod.Timer.init(timers, onAnnounceTimer);
        self.lease_timer = runtime_mod.Timer.init(timers, onLeaseTimer);
    }

    fn receiveHandler(self: *Self) ReceiveHandler {
        if (self.runtime != null) return self.rx.handler();
        return .{ .ctx = self, .on_receive = onReceive };
    }

    /// Wire a relay for non-SPDP metatraffic datagrams arriving on the
    /// metatraffic multicast port (e.g. SEDP/WLP/TypeLookup sent to
    /// PID_METATRAFFIC_MULTICAST_LOCATOR by peers like CycloneDDS).
    pub fn setMulticastMetatrafficFn(
        self: *Self,
        ctx: *anyopaque,
        cb: *const fn (*anyopaque, []const u8, Locator, tr_iface.Channel) void,
    ) void {
        self.multicast_metatraffic_ctx = ctx;
        self.multicast_metatraffic_fn = cb;
    }

    /// Optionally wire in the SEDP layer to be notified when participants change.
    pub fn setSedp(
        self: *Self,
        ctx: *anyopaque,
        discovered: *const fn (*anyopaque, *const ParticipantData) void,
        lost: *const fn (*anyopaque, GuidPrefix) void,
    ) void {
        self.on_participant_discovered_sedp = discovered;
        self.on_participant_lost_sedp = lost;
        self.sedp_ctx = ctx;
    }

    /// With lifecycle_mu held: reports a participant removed from `known`.
    /// SEDP first, so no more of its endpoints are delivered, then DCPS.
    fn notifyLostLocked(self: *Self, guid: Guid) void {
        if (self.on_participant_lost_sedp) |cb| cb(self.sedp_ctx.?, guid.prefix);
        if (self.callbacks) |cbs| cbs.on_participant_lost(cbs.ctx, guid);
    }

    /// Wire the SEDP liveness-probe initiator.  When SPDP detects announcement
    /// silence, it calls fn_ptr(ctx, prefix, deadline_ns) to kick off a directed
    /// non-final HB probe on the SEDP reliable writers.
    pub fn setBeginProbeFn(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, GuidPrefix, i64) void,
    ) void {
        self.begin_probe_fn = fn_ptr;
        self.begin_probe_ctx = ctx;
    }

    /// Called by SEDP when a liveness probe resolves.
    ///   alive=true  → reset the participant's expiry/last-seen; clear probe flag.
    ///   alive=false → try again, up to PROBE_ATTEMPTS attempts within its
    ///                 lease; after the last, evict the participant and fire
    ///                 on_participant_lost.
    pub fn onProbeResult(ctx: *anyopaque, prefix: GuidPrefix, alive: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        // Only a failed probe can remove the participant.
        if (!alive) self.lifecycle_mu.lock();
        defer if (!alive) self.lifecycle_mu.unlock();
        self.mu.lock();
        const kp_ptr = self.known.getPtr(prefix) orelse {
            self.mu.unlock();
            return;
        };
        // Guard against a stale probe result arriving after re-announcement or
        // a second probe fired by a different SEDP writer.
        if (!kp_ptr.probe_active) {
            self.mu.unlock();
            return;
        }
        if (!alive) {
            const now_ns = self.clock.nowNs();
            // Reported for an earlier attempt, by the other SEDP writer.
            if (now_ns < kp_ptr.probe_deadline_ns) {
                self.mu.unlock();
                return;
            }
            kp_ptr.probe_failures += 1;
            if (kp_ptr.probe_failures < PROBE_ATTEMPTS and now_ns < kp_ptr.expires_ns) {
                kp_ptr.probe_deadline_ns = now_ns + PROBE_TIMEOUT_NS;
                const deadline_ns = kp_ptr.probe_deadline_ns;
                log.spdp.debug("spdp: liveness probe {d} of {x} failed; trying again", .{ kp_ptr.probe_failures, prefix.bytes });
                self.mu.unlock();
                // Outside `mu`, as in checkLeases: it takes the SEDP writers' locks.
                if (self.begin_probe_fn) |f| f(self.begin_probe_ctx.?, prefix, deadline_ns);
                return;
            }
        }
        kp_ptr.probe_active = false;
        kp_ptr.probe_failures = 0;
        if (alive) {
            const now_ns = self.clock.nowNs();
            kp_ptr.expires_ns = now_ns + @as(i64, @intCast(kp_ptr.data.lease_duration_ms)) * std.time.ns_per_ms;
            kp_ptr.last_seen_ns = now_ns;
            // Its next probe may be due before the checks are armed for.
            self.armLeaseLocked(kp_ptr.checkDueNs());
            self.mu.unlock();
        } else {
            var kp = self.known.fetchRemove(prefix).?;
            self.mu.unlock();
            const guid = kp.value.data.guid;
            kp.value.deinit();
            self.notifyLostLocked(guid);
        }
    }

    /// Called by SEDP when a DiscoveredWriterData or DiscoveredReaderData is
    /// received from `prefix`. Marks the participant so processSpdpPayload
    /// stops retransmitting SPDP on its behalf. A no-op if the participant
    /// isn't (or is no longer) known.
    pub fn markSedpSeen(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        if (self.known.getPtr(prefix)) |kp| kp.sedp_seen = true;
    }

    pub fn start(
        self: *Self,
        local: *const ParticipantAnnouncement,
        callbacks: *const Callbacks,
    ) !void {
        // `callbacks` is published with the writer, below.
        self.data_reachable = local.data_reachable;

        // Fix the GUID prefix now that we know it.
        self.reader.guid.prefix = local.guid.prefix;

        // Determine SPDP well-known multicast port from the announced locators.
        // Default = first metatraffic multicast locator's port; fall back to 7400.
        self.spdp_multicast_port = if (local.metatraffic_multicast_locators.len > 0)
            switch (local.metatraffic_multicast_locators[0]) {
                .udp_v4 => |u| u.port,
                .udp_v6 => |u| u.port,
                else => 7400,
            }
        else
            7400;

        // Build the StatelessWriter for the SPDP participant writer. Built up
        // fully through a local (`new_writer`) and only published to the
        // shared `self.writer` field (under `self.mu`) once it's ready to
        // receive traffic — `self.transport.listen()` below is the point
        // where another thread first gets a chance to read `self.writer`
        // (via `onReceive` -> `processSpdpPayload`), and that read is also
        // taken under `self.mu` (see there), so this publish establishes the
        // happens-before relationship TSan otherwise flags as a race.
        const writer_guid = Guid{
            .prefix = local.guid.prefix,
            .entity_id = EntityIds.spdp_builtin_participant_writer,
        };
        const new_writer = try StatelessWriter.init(
            self.alloc,
            writer_guid,
            self.transport,
            1, // keep_last 1: always the latest announcement
            EntityIds.spdp_builtin_participant_reader,
        );
        // Owned by this function until published to `self.writer` below; any
        // `try` between here and the publish (or after it, e.g. the timer
        // thread spawn) that returns an error before ownership has
        // transferred must not leak `new_writer`. Once published, `self`'s
        // own teardown path (`deinit()`) owns it instead, so the errdefer
        // must not also free it then — hence the `writer_published` guard.
        var writer_published = false;
        errdefer if (!writer_published) new_writer.deinit();
        new_writer.setTracer(self.tracer);

        // Encode the participant announcement to PL-CDR, keeping it to
        // encode again with new locators.
        const payload = blk: {
            var owned = try dupeLocal(self.alloc, local);
            errdefer freeLocal(self.alloc, &owned);
            const p = try encodeSpdpParticipant(self.alloc, &owned);
            // Owned by `self` from here, freed by deinit.
            self.announce_mu.lock();
            defer self.announce_mu.unlock();
            if (self.local_payload) |old| self.alloc.free(old);
            if (self.local) |*l| freeLocal(self.alloc, l);
            self.local_payload = p;
            self.local = owned;
            break :blk p;
        };

        // Store the announcement in the writer cache (SN = 1).
        _ = try new_writer.write(
            .alive,
            RtpsTimestamp.now(),
            history_mod.INSTANCE_HANDLE_NIL,
            std.mem.zeroes([16]u8),
            payload,
        );

        // Register all multicast locators as reader-locators on the SPDP writer.
        for (local.metatraffic_multicast_locators) |loc| {
            try new_writer.addReaderLocator(.{ .locator = loc });
        }

        // Register initial_peers as unicast reader-locators so SPDP announcements
        // are sent directly to each configured peer at startup.
        for (local.initial_peers) |peer_str| {
            if (parseLocatorStr(peer_str)) |loc| {
                new_writer.addReaderLocator(.{ .locator = loc }) catch {};
            } else {
                log.spdp.warn("spdp: ignoring unparseable initial_peer '{s}'", .{peer_str});
            }
        }

        const domain_tag = try self.alloc.dupe(u8, local.domain_tag);

        // The receive path takes nothing until `callbacks` is set (see
        // processSpdpPayload): SEDP listens first, and relays a peer's
        // unicast announcement here before this runs.
        self.mu.lock();
        self.writer = new_writer;
        self.callbacks = callbacks;
        self.max_remote_participants = local.max_remote_participants;
        self.peer_discovery = local.peer_discovery;
        self.alloc.free(self.domain_tag);
        self.domain_tag = domain_tag;
        self.mu.unlock();
        writer_published = true;

        // Listen on SPDP multicast port and join multicast groups only when
        // multicast locators are configured (saving a UDP socket/PCB on
        // unicast-only MCU deployments).
        if (local.metatraffic_multicast_locators.len > 0) {
            const listen_locator = Locator.udp4(.{ 0, 0, 0, 0 }, self.spdp_multicast_port);
            // Non-fatal: writer still sends and unicast paths remain open if this fails.
            if (self.transport.listen(&listen_locator, self.receiveHandler())) |_| {
                self.multicast_listening = true;
            } else |err| {
                log.spdp.warn("spdp: listen failed: {}", .{err});
            }
            for (local.metatraffic_multicast_locators) |loc| {
                self.transport.joinMulticast(&loc) catch |err| {
                    log.spdp.warn("spdp: joinMulticast failed: {}", .{err});
                };
            }
        }

        // Send an immediate announcement before arming the timer, so there's
        // no window where its first fire could race this send and both end up
        // transmitting the same SN.
        new_writer.sendAll();

        // Without peer discovery there is no one to announce to.
        if (local.peer_discovery) {
            self.mu.lock();
            defer self.mu.unlock();
            self.startup_burst_remaining = self.initial_burst_extra_count;
            if (self.runtime) |rt| {
                self.last_announce_ns = rt.clock.nowNs();
                self.last_regular_announce_ns = self.last_announce_ns;
                self.jitter_state = seedJitter(local.guid.prefix.bytes, self.last_announce_ns);
                if (!self.timers_stopping) _ = rt.armTimer(&self.announce_timer, self.nextAnnounceNs(self.last_announce_ns));
            }
        }
    }

    /// A copy of the SPDP payload this participant announces now, exactly
    /// (encapsulation included), for binding to a broker introduction; null
    /// before `start`.
    pub fn copyLocalSample(self: *Self, alloc: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        self.announce_mu.lock();
        defer self.announce_mu.unlock();
        const payload = self.local_payload orelse return null;
        return try alloc.dupe(u8, payload);
    }

    /// Re-announce with a fresh sequence number, then transmit. Called once per
    /// periodic announcement cycle (never per-interface — the transport layer
    /// fans a single logical send out to every joined interface using the same
    /// cached change/SN, so redundant per-interface copies stay deduplicable by
    /// receivers). Without this, every re-announcement for the life of the
    /// process would carry the same SN the participant was created with, which
    /// a peer's own SPDP dedup logic could (reasonably) mistake for redundant
    /// delivery of one announcement rather than a genuine new one.
    fn reannounce(self: *Self) void {
        self.announce_mu.lock();
        defer self.announce_mu.unlock();
        self.writeAnnouncementLocked();
    }

    /// Resends the currently cached SPDP announcement without advancing the
    /// writer sequence number. Used by the startup burst so peers that missed
    /// the first datagram discover immediately, while peers that already
    /// received it see `same_sn` (leaving their observed interval EMA and
    /// liveness-probe trigger untouched).
    fn resendCurrentAnnouncement(self: *Self) void {
        self.mu.lock();
        const w_opt = self.writer;
        self.mu.unlock();
        if (w_opt) |w| w.sendAll();
    }

    /// Writes `local_payload` with a fresh sequence number, and sends it.
    /// With `announce_mu` held.
    fn writeAnnouncementLocked(self: *Self) void {
        self.mu.lock();
        const w_opt = self.writer;
        self.mu.unlock();
        const w = w_opt orelse return;
        const payload = self.local_payload orelse return;
        _ = w.write(
            .alive,
            RtpsTimestamp.now(),
            history_mod.INSTANCE_HANDLE_NIL,
            std.mem.zeroes([16]u8),
            payload,
        ) catch return;
        w.sendAll();
    }

    /// Announces the local participant with these unicast locators from now
    /// on (an interface was added or removed), at once, and at the fast
    /// announcement rate for a while, so peers learn them quickly despite a
    /// lost datagram. Fails changing nothing; a no-op before `start`.
    pub fn updateLocators(self: *Self, metatraffic_unicast: []const Locator, default_unicast: []const Locator) !void {
        self.announce_mu.lock();
        defer self.announce_mu.unlock();
        const old = self.local orelse return;
        const meta = try self.alloc.dupe(Locator, metatraffic_unicast);
        errdefer self.alloc.free(meta);
        const def = try self.alloc.dupe(Locator, default_unicast);
        errdefer self.alloc.free(def);
        var next = old;
        next.metatraffic_unicast_locators = meta;
        next.default_unicast_locators = def;
        const payload = try encodeSpdpParticipant(self.alloc, &next);

        self.alloc.free(old.metatraffic_unicast_locators);
        self.alloc.free(old.default_unicast_locators);
        if (self.local_payload) |p| self.alloc.free(p);
        self.local = next;
        self.local_payload = payload;
        log.spdp.info("spdp: announcing new locators: {d} metatraffic and {d} default unicast", .{ meta.len, def.len });

        self.writeAnnouncementLocked();
        self.announceFastLocked();
    }

    /// Announces at the fast rate for two periods, from now. With
    /// `announce_mu` held.
    fn announceFastLocked(self: *Self) void {
        const until_ns = self.clock.nowNs() + 2 * @as(i64, self.announcement_period_ms) * std.time.ns_per_ms;
        self.fast_announce_until_ns.store(until_ns, .release);
        if (self.runtime) |rt| {
            self.mu.lock();
            defer self.mu.unlock();
            // Without peer discovery there is no one to announce to.
            if (!self.timers_stopping and self.peer_discovery) _ = rt.armTimerNoLater(&self.announce_timer, self.nextAnnounceNs(self.last_announce_ns));
        }
    }

    /// Announces the local participant with `user_data` from now on, at
    /// once, and at the fast announcement rate for a while, as
    /// `updateLocators` does. Fails changing nothing; a no-op before `start`.
    pub fn updateUserData(self: *Self, user_data: []const u8) !void {
        self.announce_mu.lock();
        defer self.announce_mu.unlock();
        const old = self.local orelse return;
        const owned = try self.alloc.dupe(u8, user_data);
        errdefer self.alloc.free(owned);
        var next = old;
        next.user_data = owned;
        const payload = try encodeSpdpParticipant(self.alloc, &next);

        self.alloc.free(old.user_data);
        if (self.local_payload) |p| self.alloc.free(p);
        self.local = next;
        self.local_payload = payload;
        log.spdp.info("spdp: announcing new USER_DATA ({d} bytes)", .{owned.len});

        self.writeAnnouncementLocked();
        self.announceFastLocked();
    }

    pub fn stop(self: *Self) void {
        if (self.runtime) |rt| {
            // Under `mu`, so no arming site can re-arm after the cancels.
            self.mu.lock();
            self.timers_stopping = true;
            self.mu.unlock();
            rt.cancelTimer(&self.announce_timer);
            rt.cancelTimer(&self.lease_timer);
        }
        // Unlisten from transport if we bound the multicast port.
        if (self.multicast_listening) {
            self.multicast_listening = false;
            const listen_locator = Locator.udp4(.{ 0, 0, 0, 0 }, self.spdp_multicast_port);
            self.transport.unlisten(&listen_locator, self.receiveHandler());
        }
    }

    // ── Transport receive callback ────────────────────────────────────────────

    fn onReceive(ctx: *anyopaque, data: []const u8, from: Locator, channel: tr_iface.Channel) void {
        const self: *Self = @ptrCast(@alignCast(ctx));

        // Parse the RTPS message.
        var it = parser_mod.MessageIterator.init(data) catch return;
        var param_buf: [32]@import("../rtps/message/submessage.zig").InlineQosParam = undefined;
        // The vendor INFO_SRC names, as the broker exchange reads it.
        var vendor = it.header.vendor_id;
        var has_non_spdp = false;

        while (it.next(&param_buf) catch return) |sm| {
            switch (sm) {
                .info_src => |s| vendor = .{ .bytes = s.vendor_id },
                .data => |d| {
                    if (!d.writer_entity_id.eql(EntityIds.spdp_builtin_participant_writer)) {
                        has_non_spdp = true;
                        continue;
                    }
                    if (bootstrap_rtps.isServiceIntroduction(vendor, d)) continue;
                    const src_prefix = it.header.guid_prefix;
                    // BYE detection: STATUS_INFO with DISPOSED (0x1) or UNREGISTERED (0x2).
                    // Per RTPS §9.4.5.11 the status bytes are always big-endian.
                    const is_bye = blk: {
                        if (d.inline_qos) |iq| {
                            if (iq.get(.status_info)) |si| {
                                if (si.len >= 4) break :blk std.mem.readInt(u32, si[0..4], .big) & 0x3 != 0;
                            }
                        }
                        break :blk false;
                    };
                    if (is_bye) {
                        removePeer(self, src_prefix);
                        continue;
                    }
                    const payload = d.serialized_payload;
                    if (payload.len == 0) continue;
                    self.processSpdpPayload(src_prefix, d.writer_sn, payload, it.header.vendor_id);
                },
                .heartbeat, .gap, .acknack, .nack_frag, .data_frag, .heartbeat_frag => {
                    has_non_spdp = true;
                },
                else => {},
            }
        }
        if (has_non_spdp) {
            if (self.multicast_metatraffic_fn) |f| {
                f(self.multicast_metatraffic_ctx.?, data, from, channel);
            }
        }
    }

    /// Relay entry point: called by SEDP when an SPDP DATA arrives on the
    /// metatraffic unicast port (Cyclone sends unicast responses there per RTPS §9.6.1.1).
    pub fn handleRelayedData(
        ctx: *anyopaque,
        prefix: GuidPrefix,
        writer_sn: SequenceNumber,
        payload: []const u8,
        vendor_id: header_mod.VendorId,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.processSpdpPayload(prefix, writer_sn, payload, vendor_id);
    }

    /// Called when a peer participant's SPDP BYE (dispose/unregister) is received.
    /// Removes the participant from the known map and fires on_participant_lost.
    pub fn removePeer(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.lifecycle_mu.lock();
        defer self.lifecycle_mu.unlock();
        self.mu.lock();
        const kp_opt = self.known.fetchRemove(prefix);
        self.mu.unlock();
        if (kp_opt) |kp| {
            var kp2 = kp;
            self.notifyLostLocked(kp2.value.data.guid);
            kp2.value.deinit();
        }
    }

    pub fn processSpdpPayload(
        self: *Self,
        guid_prefix: GuidPrefix,
        writer_sn: SequenceNumber,
        payload: []const u8,
        vendor_id: header_mod.VendorId,
    ) void {
        // Ignore our own announcements, and any before start(): SEDP relays
        // a peer's unicast announcement from before then, which with no
        // callbacks would make the peer known without discovering it, so its
        // later announcements would not either. The peer announces again.
        self.mu.lock();
        const own_writer_guid_prefix = if (self.writer) |w| w.guid.prefix else null;
        const started = self.callbacks != null;
        const peer_discovery = self.peer_discovery;
        self.mu.unlock();
        if (!started) return;
        // Without peer discovery no peer is learned this way: the broker's
        // view is the only source.
        if (!peer_discovery) {
            _ = self.ignored_announcements.fetchAdd(1, .monotonic);
            return;
        }
        if (own_writer_guid_prefix) |p| {
            if (p.eql(guid_prefix)) return;
        }

        log.spdp.debug("spdp: received from {x}", .{guid_prefix.bytes});

        var kp = decodeSpdpParticipant(self.alloc, guid_prefix, self.domain_id, payload, vendor_id) catch |err| {
            log.spdp.warn("spdp: decode error: {}", .{err});
            return;
        };
        // Drop another domain's announcement (PID_DOMAIN_ID, PID_DOMAIN_TAG)
        // before learning its locators or refreshing participant state, as
        // RTPS 2.5 §8.5.5.1 checks both before any association. An absent
        // domain ID means the receiver's own domain; an absent tag, "".
        const same_domain = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            break :blk iface.sameDomain(kp.data.domain_id, kp.data.domain_tag, self.domain_id, self.domain_tag);
        };
        if (!same_domain) {
            log.spdp.debug("spdp: ignoring {x}: domain {d} tag \"{s}\" is not this participant's", .{ guid_prefix.bytes, kp.data.domain_id, kp.data.domain_tag });
            kp.deinit();
            return;
        }
        self.filterKnownParticipantLocators(&kp);
        const now_ns = self.clock.nowNs();
        kp.expires_ns = now_ns + @as(i64, @intCast(kp.data.lease_duration_ms)) * std.time.ns_per_ms;
        kp.last_seen_ns = now_ns;
        kp.observed_interval_ns = 0; // updated below for re-announcements
        kp.probe_active = false; // receiving an announcement resolves any probe
        kp.last_writer_sn = writer_sn;

        // was_probing: true when a re-announcement arrives while a liveness probe is
        // in flight for this participant.  We must cancel the SEDP probe deadline
        // after releasing spdp.mu so that checkProbeDeadlines does not report a
        // participant that is demonstrably alive as failing its probe.
        // (Calling begin_probe_fn acquires writer.mu; spdp.mu must not be held.)
        //
        // Implementation note: discovery callbacks (on_participant_discovered, SEDP
        // wiring, addReaderLocator) must run INSIDE the block-scoped lock using
        // &kp.data (the stack-local copy).  They must NOT be called after the lock
        // is released with a pointer into gop.value_ptr, because a concurrent
        // hashmap mutation (re-announcement or eviction) could rehash and free the
        // pointed-to memory, causing use-after-free / "switch on corrupt value" panics.
        var was_probing = false;
        // SEDP-traffic-seen heuristic: if a peer keeps re-announcing itself over
        // SPDP but we've never received real SEDP endpoint traffic from it, our
        // own SPDP announcement may never have reached it (or was lost). Retransmit
        // it directly to the peer's unicast locators on every such re-announcement,
        // rather than waiting for the next periodic/fast-announce cycle. Populated
        // under the lock below; sent after releasing it (same discipline as
        // was_probing/begin_probe_fn — no network I/O while holding self.mu).
        var retransmit_locators: []Locator = &.{};
        // A known participant announcing different locators (its host
        // gained or lost an interface).
        var locators_changed = false;
        var builtins_changed = false;
        // A known participant announcing different USER_DATA.
        var user_data_changed = false;
        // Late-joiner unicast reply: once our own initial startup burst has
        // finished (`startup_burst_remaining == 0`), an incoming SPDP from an
        // unknown peer means a late joiner just arrived while our next periodic
        // announcement may be up to `announcement_period_ms` away. Reply once
        // directly to its metatraffic unicast locators *before* firing
        // `on_participant_discovered_sedp` so the joiner installs our SEDP
        // writer proxies before our SEDP replay arrives (eliminating both the
        // fast-announce wait and the 1 s SEDP heartbeat retry). Sent with no
        // locks held to avoid re-entrancy deadlocks on synchronous transports;
        // skipped while `startup_burst_remaining > 0` so simultaneous cold
        // starts rely on their multicast burst without an N^2 unicast storm.
        {
            self.mu.lock();
            const within_cap = self.max_remote_participants == 0 or
                self.known.count() < self.max_remote_participants;
            const reply_writer = if (within_cap and
                self.unicast_reply_on_discovery and
                self.startup_burst_remaining == 0 and
                !self.known.contains(guid_prefix))
                self.writer
            else
                null;
            self.mu.unlock();
            if (reply_writer) |w| {
                for (kp.data.metatraffic_unicast_locators) |loc| {
                    w.sendToLocator(loc);
                }
            }
        }
        {
            self.lifecycle_mu.lock();
            defer self.lifecycle_mu.unlock();
            self.mu.lock();
            defer self.mu.unlock();

            if (self.max_remote_participants != 0 and
                !self.known.contains(guid_prefix) and
                self.known.count() >= self.max_remote_participants)
            {
                _ = self.remote_participant_drops.fetchAdd(1, .monotonic);
                kp.deinit();
                return;
            }
            const gop = self.known.getOrPut(guid_prefix) catch return;
            const is_new = !gop.found_existing;
            if (gop.found_existing) {
                // A sample older than the one already processed, delivered
                // late (reordered, or by a slower interface of a multi-homed
                // peer): out of date, so it changes nothing, its locators
                // least of all. With either sequence number unknown their
                // order is too, and the sample is taken as current.
                const prev_sn = gop.value_ptr.last_writer_sn;
                if (writer_sn != sn_mod.SEQUENCENUMBER_UNKNOWN and prev_sn != sn_mod.SEQUENCENUMBER_UNKNOWN and writer_sn < prev_sn) {
                    kp.deinit();
                    return;
                }
                // Update the smoothed announcement interval from the previous observation.
                const prev_last_seen = gop.value_ptr.last_seen_ns;
                const prev_interval = gop.value_ptr.observed_interval_ns;
                const same_sn = writer_sn != sn_mod.SEQUENCENUMBER_UNKNOWN and
                    writer_sn == gop.value_ptr.last_writer_sn;
                // True only for a genuinely new, plausibly-spaced re-announcement —
                // never for same-SN or implausibly-fast duplicate redelivery (see the
                // last_writer_sn field doc and MIN_PLAUSIBLE_INTERVAL_NS above). Gates
                // the SEDP-traffic-seen retransmit below so a multi-homed peer's
                // redundant per-interface copies of one announcement don't each
                // trigger their own unicast retransmit.
                var is_genuine_reannounce = false;
                if (same_sn) {
                    // Redelivery of the same SPDP sample (e.g. a multi-homed peer sending
                    // redundantly across several local interfaces within microseconds of
                    // each other). Not a genuine re-announcement — leave the EMA untouched,
                    // and keep last_seen_ns anchored to the original arrival rather than
                    // this duplicate's, so a slow secondary-path copy can't shift the
                    // baseline the next genuine re-announcement's interval is measured from.
                    kp.observed_interval_ns = prev_interval;
                    kp.last_seen_ns = prev_last_seen;
                } else if (prev_last_seen > 0 and now_ns > prev_last_seen) {
                    const interval = now_ns - prev_last_seen;
                    if (interval < MIN_PLAUSIBLE_INTERVAL_NS) {
                        // Backstop for peers that bump the SN on each redundant copy instead
                        // of reusing it: implausibly short for a real SPDP period, so treat
                        // it the same as a same-SN duplicate rather than let it poison the EMA
                        // — including keeping last_seen_ns anchored to the original arrival.
                        kp.observed_interval_ns = prev_interval;
                        kp.last_seen_ns = prev_last_seen;
                    } else {
                        kp.observed_interval_ns = if (prev_interval == 0)
                            interval
                        else
                            @divTrunc(prev_interval + interval, 2); // EMA α=0.5
                        is_genuine_reannounce = true;
                    }
                } else {
                    kp.observed_interval_ns = prev_interval;
                }
                // Capture whether a probe was active before we overwrite the entry.
                was_probing = gop.value_ptr.probe_active;
                builtins_changed = !same_sn and gop.value_ptr.data.builtin_endpoint_set != kp.data.builtin_endpoint_set;
                locators_changed = !same_sn and !participantLocatorsEql(&gop.value_ptr.data, &kp.data);
                user_data_changed = !same_sn and !std.mem.eql(u8, gop.value_ptr.data.user_data, kp.data.user_data);
                // Carry sedp_seen forward — a fresh decode always starts false.
                kp.sedp_seen = gop.value_ptr.sedp_seen;
                if (is_genuine_reannounce and !kp.sedp_seen) {
                    retransmit_locators = self.alloc.dupe(
                        Locator,
                        kp.data.metatraffic_unicast_locators,
                    ) catch &.{};
                }
                gop.value_ptr.deinit();
            }
            gop.value_ptr.* = kp;
            self.armLeaseLocked(kp.checkDueNs());

            if (locators_changed) {
                log.spdp.info("spdp: participant {x} announced new locators", .{guid_prefix.bytes});
                // SEDP's built-in proxies for it are matched
                // afresh, with the new locators: each side then replays its
                // endpoints to the other, which reach DCPS again as
                // refreshes, so their matches move to the new locators too.
                // DCPS keeps the participant and its endpoints.
                if (self.on_participant_lost_sedp) |cb| cb(self.sedp_ctx.?, guid_prefix);
                if (self.on_participant_discovered_sedp) |cb| cb(self.sedp_ctx.?, &kp.data);
                // Announced to its new unicast locators too. The old ones
                // stay, as they do for a lost participant.
                if (self.writer) |w| {
                    for (kp.data.metatraffic_unicast_locators) |loc| {
                        w.addReaderLocator(.{ .locator = loc }) catch {};
                    }
                }
            }

            // DCPS learns the participant again: an update of its
            // DCPSParticipant data.
            if (user_data_changed) {
                log.spdp.info("spdp: participant {x} announced new USER_DATA", .{guid_prefix.bytes});
                if (self.callbacks) |cbs| cbs.on_participant_discovered(cbs.ctx, &kp.data);
            } else if (locators_changed or builtins_changed) {
                if (self.callbacks) |cbs| {
                    if (cbs.on_participant_routes_changed) |changed| changed(cbs.ctx, &kp.data);
                }
            }

            // Fire callbacks and unicast reply only for genuinely new participants.
            // Re-announcements from known participants refresh expires_ns silently;
            // only new locators (above) reach SEDP, and only new USER_DATA
            // (above) reaches DCPS.
            // Use &kp.data (stack-local) not &gop.value_ptr.data (heap) so the pointer
            // stays valid even if the hashmap rehashes inside a nested callback.
            if (is_new) {
                if (self.callbacks) |cbs| {
                    cbs.on_participant_discovered(cbs.ctx, &kp.data);
                }
                if (self.on_participant_discovered_sedp) |cb| {
                    cb(self.sedp_ctx.?, &kp.data);
                }
                // Register unicast locators for this peer so future sendAll() calls reach
                // it directly, then trigger fast-announce mode instead of calling sendAll()
                // here. An immediate sendAll() per discovery event causes an N² burst when
                // N participants start simultaneously; fast-announce fires once per half-period
                // and reaches everyone via the accumulated locator list.
                if (self.writer) |w| {
                    for (kp.data.metatraffic_unicast_locators) |loc| {
                        w.addReaderLocator(.{ .locator = loc }) catch {};
                    }
                }
                const until_ns = self.clock.nowNs() + 2 * @as(i64, self.announcement_period_ms) * std.time.ns_per_ms;
                self.fast_announce_until_ns.store(until_ns, .release);
                if (self.runtime) |rt| {
                    if (!self.timers_stopping) _ = rt.armTimerNoLater(&self.announce_timer, self.nextAnnounceNs(self.last_announce_ns));
                }
            }
        } // spdp.mu released here by defer

        // Cancel the SEDP probe deadline now that the participant has re-announced.
        // Must happen outside spdp.mu because begin_probe_fn acquires writer.mu
        // (lock order: spdp.mu → writer.mu, never nested).
        if (was_probing) {
            if (self.begin_probe_fn) |f| f(self.begin_probe_ctx.?, guid_prefix, 0);
        }
        if (retransmit_locators.len > 0) {
            defer self.alloc.free(retransmit_locators);
            self.mu.lock();
            const w_opt = self.writer;
            self.mu.unlock();
            if (w_opt) |w| {
                for (retransmit_locators) |loc| w.sendToLocator(loc);
            }
        }
    }

    /// A participant's data locators, owned: its endpoints' fallback.
    pub const DataLocators = struct {
        unicast: []Locator,
        multicast: []Locator,

        pub fn deinit(self: DataLocators, alloc: std.mem.Allocator) void {
            alloc.free(self.unicast);
            alloc.free(self.multicast);
        }
    };

    /// A participant's record from the broker's view, decoded and checked as
    /// its SPDP announcement is, at the record's version; the caller deinits
    /// it. Not made known to SPDP: no lease, and no direct traffic of its
    /// own. Null for a record dropped. Takes SPDP's lock: not under a lock
    /// SPDP's callbacks take.
    pub fn decodeBrokerParticipant(
        self: *Self,
        prefix: GuidPrefix,
        payload: []const u8,
        vendor_id: header_mod.VendorId,
        version: origin.Version,
    ) ?KnownParticipant {
        var kp = decodeSpdpParticipant(self.alloc, prefix, self.domain_id, payload, vendor_id) catch |err| {
            log.spdp.warn("spdp: dropped a broker participant record: {}", .{err});
            return null;
        };
        const same_domain = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            break :blk iface.sameDomain(kp.data.domain_id, kp.data.domain_tag, self.domain_id, self.domain_tag);
        };
        if (!same_domain) {
            kp.deinit();
            return null;
        }
        self.filterKnownParticipantLocators(&kp);
        kp.data.origin = version;
        return kp;
    }

    fn filterKnownParticipantLocators(self: *Self, kp: *KnownParticipant) void {
        const old_meta_uc = kp.data.metatraffic_unicast_locators;
        const old_meta_mc = kp.data.metatraffic_multicast_locators;
        // Capture the raw (not yet discovery-filtered) default locators before
        // either filter pass runs. The data-transport pass needs to see locator
        // kinds discovery itself can't reach (e.g. TCP) — the discovery filter
        // below would otherwise strip them irrecoverably before this pass ever
        // saw them.
        const old_data_uc = kp.data.default_unicast_locators;
        const old_data_mc = kp.data.default_multicast_locators;
        // This function runs on every SPDP re-announcement from an
        // already-known peer, not just the first — these two fields already
        // hold a real heap allocation from the previous call (or the
        // struct's `&.{}` default on the very first call, for which
        // Allocator.free is a guaranteed no-op regardless). Capture before
        // overwriting so both branches below free the prior allocation
        // instead of leaking it on every re-announcement.
        const old_data_uc_for_data = kp.data.default_unicast_locators_for_data;
        const old_data_mc_for_data = kp.data.default_multicast_locators_for_data;

        var allow_meta_loopback = true;
        var allow_data_loopback = true;
        const any_ip_loopback = blk: {
            for (old_meta_uc) |loc| if (iface.isIpLoopback(loc)) break :blk true;
            for (old_data_uc) |loc| if (iface.isIpLoopback(loc)) break :blk true;
            break :blk false;
        };
        if (any_ip_loopback) {
            var local_locs: std.ArrayListUnmanaged(Locator) = .empty;
            defer local_locs.deinit(self.alloc);
            if (self.transport.unicastLocators(&local_locs, self.alloc)) |_| {
                allow_meta_loopback = iface.allowsPeerLoopback(old_meta_uc, local_locs.items);
                // A participant known to be on a remote host from its metatraffic
                // locators cannot be reached over loopback for user data either.
                allow_data_loopback = allow_meta_loopback and iface.allowsPeerLoopback(old_data_uc, local_locs.items);
            } else |_| {}
        }

        kp.data.metatraffic_unicast_locators = iface.filterReachableLocatorsWithLoopback(
            self.alloc,
            old_meta_uc,
            self.transport,
            "metatraffic unicast",
            self,
            allow_meta_loopback,
        );
        self.alloc.free(old_meta_uc);

        kp.data.metatraffic_multicast_locators = self.filterReachableLocators(old_meta_mc, "metatraffic multicast");
        self.alloc.free(old_meta_mc);

        if (self.data_reachable) |dr| {
            kp.data.default_unicast_locators_for_data = iface.filterReachableLocatorsForDataWithLoopback(
                self.alloc,
                old_data_uc,
                dr,
                allow_data_loopback,
            );
            kp.data.default_multicast_locators_for_data = iface.filterReachableLocatorsForData(self.alloc, old_data_mc, dr);
        }

        kp.data.default_unicast_locators = iface.filterReachableLocatorsWithLoopback(
            self.alloc,
            old_data_uc,
            self.transport,
            "default unicast",
            self,
            allow_data_loopback,
        );
        kp.data.default_multicast_locators = self.filterReachableLocators(old_data_mc, "default multicast");

        if (self.data_reachable == null) {
            // No separate data transport configured: the data transport IS the
            // discovery transport, so the discovery-filtered result just
            // computed above is already correct for data purposes too.
            kp.data.default_unicast_locators_for_data = self.alloc.dupe(Locator, kp.data.default_unicast_locators) catch &.{};
            kp.data.default_multicast_locators_for_data = self.alloc.dupe(Locator, kp.data.default_multicast_locators) catch &.{};
        }

        self.alloc.free(old_data_uc);
        self.alloc.free(old_data_mc);
        self.alloc.free(old_data_uc_for_data);
        self.alloc.free(old_data_mc_for_data);
    }

    fn filterReachableLocators(self: *Self, locators: []const Locator, context: []const u8) []Locator {
        return iface.filterReachableLocators(self.alloc, locators, self.transport, context, self);
    }

    pub fn warnUnsupportedLocatorOnce(self: *Self, loc: Locator, context: []const u8) void {
        const kind = loc.wireKind();
        self.unsupported_locator_mu.lock();
        defer self.unsupported_locator_mu.unlock();
        const gop = self.unsupported_locator_kinds.getOrPut(kind) catch return;
        if (!gop.found_existing) {
            log.spdp.warn("spdp: ignoring unsupported {s} locator kind={d}/0x{x}", .{
                context,
                kind,
                @as(u32, @bitCast(kind)),
            });
        }
    }

    // ── Timer thread ──────────────────────────────────────────────────────────

    /// When the next fresh-SN regular announcement after `last_regular_ns` is due:
    /// half a period while announcing fast, else a whole period (floored at 1 ms).
    fn nextRegularAnnounceNs(self: *Self, last_regular_ns: i64) i64 {
        const half_ns = @divTrunc(@as(i64, self.announcement_period_ms), 2) * std.time.ns_per_ms;
        const fast = last_regular_ns + half_ns < self.fast_announce_until_ns.load(.acquire);
        const period_ns = if (fast) half_ns else @as(i64, self.announcement_period_ms) * std.time.ns_per_ms;
        return last_regular_ns + @max(period_ns, std.time.ns_per_ms);
    }

    /// When the announcement after one sent at `last_ns` is due: during the
    /// startup burst, `initial_burst_period_ms` with ±25% jitter clamped to
    /// `[1 ms, announcement_period_ms]` and never later than the next regular
    /// fresh-SN announcement; otherwise the regular schedule.
    /// Caller holds `mu`.
    fn nextAnnounceNs(self: *Self, last_ns: i64) i64 {
        const regular_due = self.nextRegularAnnounceNs(if (self.last_regular_announce_ns != 0) self.last_regular_announce_ns else last_ns);
        if (self.startup_burst_remaining > 0) {
            const cap_ns = if (self.announcement_period_ms > 0)
                @max(@as(i64, self.announcement_period_ms) * std.time.ns_per_ms, std.time.ns_per_ms)
            else
                std.math.maxInt(i64);
            const base_ns = @min(@max(@as(i64, self.initial_burst_period_ms), 1) * std.time.ns_per_ms, cap_ns);
            const permille: i64 = @intCast(750 + (nextRandU64(&self.jitter_state) % 501)); // [750, 1250]
            const jittered_ns = @divTrunc(base_ns * permille, 1000);
            const burst_due = last_ns + @min(@max(jittered_ns, std.time.ns_per_ms), cap_ns);
            return @min(burst_due, regular_due);
        }
        return regular_due;
    }

    fn seedJitter(prefix: [12]u8, now_ns: i64) u64 {
        var h: u64 = 0xcbf29ce484222325 ^ @as(u64, @bitCast(now_ns));
        for (prefix) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
        return if (h == 0) 0x9e3779b97f4a7c15 else h;
    }

    fn nextRandU64(state: *u64) u64 {
        var x = state.*;
        if (x == 0) x = 0x9e3779b97f4a7c15;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        state.* = x;
        return x;
    }

    /// Announces again, and re-arms itself for the next announcement.
    fn onAnnounceTimer(t: *runtime_mod.Timer, turn: *runtime_mod.Turn) void {
        const self: *Self = @fieldParentPtr("announce_timer", t);
        const is_burst = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            const regular_due = self.nextRegularAnnounceNs(self.last_regular_announce_ns);
            if (turn.now_ns >= regular_due) {
                // Regular fresh-SN announcement takes precedence so a long
                // startup burst can never postpone lease/EMA refreshes.
                // Once a full regular period has elapsed, the startup burst
                // is complete so late-joiner unicast replies activate even
                // when announcement_period_ms is very small (e.g. 1 ms).
                self.startup_burst_remaining = 0;
                break :blk false;
            }
            if (self.startup_burst_remaining > 0) {
                self.startup_burst_remaining -= 1;
                break :blk true;
            }
            break :blk false;
        };
        if (is_burst) {
            self.resendCurrentAnnouncement();
        } else {
            self.reannounce();
        }
        self.mu.lock();
        defer self.mu.unlock();
        self.last_announce_ns = turn.now_ns;
        if (!is_burst) self.last_regular_announce_ns = turn.now_ns;
        if (!self.timers_stopping) _ = self.runtime.?.armTimer(&self.announce_timer, self.nextAnnounceNs(turn.now_ns));
    }

    /// Checks leases, and re-arms itself for the next time one is due.
    fn onLeaseTimer(t: *runtime_mod.Timer, _: *runtime_mod.Turn) void {
        const self: *Self = @fieldParentPtr("lease_timer", t);
        const due_ns = self.checkLeases() orelse return;
        self.mu.lock();
        defer self.mu.unlock();
        self.armLeaseLocked(due_ns);
    }

    /// Brings the lease checks forward to `due_ns`, unless they are armed
    /// for then or earlier. Nothing without a runtime. Caller holds `mu`.
    fn armLeaseLocked(self: *Self, due_ns: i64) void {
        const rt = self.runtime orelse return;
        if (!self.timers_stopping) _ = rt.armTimerNoLater(&self.lease_timer, due_ns);
    }

    /// Evicts participants whose lease expired and starts liveness probes
    /// for those silent too long. Returns when the next check is due, if
    /// any participant remains.
    pub fn checkLeases(self: *Self) ?i64 {
        const now_ns = self.clock.nowNs();

        const ProbeEntry = struct { prefix: GuidPrefix, deadline_ns: i64 };
        var to_remove: std.ArrayListUnmanaged(GuidPrefix) = .empty;
        defer to_remove.deinit(self.alloc);
        var to_probe: std.ArrayListUnmanaged(ProbeEntry) = .empty;
        defer to_probe.deinit(self.alloc);
        var evict_guids: std.ArrayListUnmanaged(Guid) = .empty;
        defer evict_guids.deinit(self.alloc);

        self.lifecycle_mu.lock();
        defer self.lifecycle_mu.unlock();
        self.mu.lock();

        // After a failed append, the check is retried when the timer
        // thread's next cycle would run it.
        const retry_ns = now_ns + 100 * std.time.ns_per_ms;
        var next_due_ns: ?i64 = null;
        var it = self.known.iterator();
        while (it.next()) |entry| {
            const kp = entry.value_ptr;
            if (now_ns >= kp.expires_ns) {
                to_remove.append(self.alloc, entry.key_ptr.*) catch {
                    next_due_ns = if (next_due_ns) |n| @min(n, retry_ns) else retry_ns;
                };
                continue;
            }
            if (kp.probeDueNs()) |probe_ns| {
                if (now_ns >= probe_ns) {
                    kp.probe_active = true;
                    kp.probe_deadline_ns = now_ns + PROBE_TIMEOUT_NS;
                    kp.probe_failures = 0;
                    to_probe.append(self.alloc, .{
                        .prefix = entry.key_ptr.*,
                        .deadline_ns = kp.probe_deadline_ns,
                    }) catch {
                        kp.probe_active = false; // undo on OOM so we retry next cycle
                    };
                }
            }
            const check_ns = if (kp.probe_active) kp.expires_ns else kp.checkDueNs();
            // Due already only when its probe failed to start.
            const due_ns = if (check_ns > now_ns) check_ns else retry_ns;
            next_due_ns = if (next_due_ns) |n| @min(n, due_ns) else due_ns;
        }

        for (to_remove.items) |prefix| {
            if (self.known.fetchRemove(prefix)) |kp| {
                var kp2 = kp;
                evict_guids.append(self.alloc, kp2.value.data.guid) catch {};
                kp2.value.deinit();
            }
        }

        self.mu.unlock();

        // Fire eviction callbacks outside `mu` (lifecycle_mu stays held) to avoid
        // spdp.mu → participant.mu → writer.mu → spdp.mu inversion with the probe
        // result path.
        for (evict_guids.items) |guid| self.notifyLostLocked(guid);

        // Start probes outside the lock: beginProbe acquires SEDP writer locks,
        // and the probe result callback acquires spdp.mu — holding it here would
        // create a potential cycle.
        for (to_probe.items) |pe| {
            if (self.begin_probe_fn) |f| f(self.begin_probe_ctx.?, pe.prefix, pe.deadline_ns);
        }
        return next_due_ns;
    }

    // ── Discovery vtable ──────────────────────────────────────────────────────

    const vtable = Discovery.Vtable{
        .start = vtStart,
        .stop = vtStop,
        .prepare_writer = vtPrepareWriter,
        .announce_writer = vtAnnounceWriter,
        .retract_writer = vtRetractWriter,
        .prepare_reader = vtPrepareReader,
        .announce_reader = vtAnnounceReader,
        .retract_reader = vtRetractReader,
        .deinit = vtDeinit,
        // Standalone SpdpEndpoints has no SEDP/WLP siblings (used directly
        // only by narrow tests) -- production wiring goes through
        // combined.zig's SpdpSedpDiscovery instead.
        .wlp_tick = noopWlpTick,
        .update_locators = vtUpdateLocators,
        .update_user_data = vtUpdateUserData,
    };

    fn noopWlpTick(_: *anyopaque, _: i64, _: iface.WlpTickInfo) void {}

    fn vtUpdateUserData(ctx: *anyopaque, user_data: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.updateUserData(user_data);
    }

    fn vtUpdateLocators(ctx: *anyopaque, metatraffic_unicast: []const Locator, default_unicast: []const Locator) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.updateLocators(metatraffic_unicast, default_unicast);
    }

    pub fn toDiscovery(self: *Self) Discovery {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn vtStart(ctx: *anyopaque, local: *const ParticipantAnnouncement, cbs: *const Callbacks) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.start(local, cbs);
    }
    fn vtStop(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.stop();
    }
    fn vtPrepareWriter(_: *anyopaque, _: *const iface.WriterAnnouncement) anyerror!void {}
    fn vtAnnounceWriter(_: *anyopaque, _: Guid) void {}
    fn vtRetractWriter(_: *anyopaque, _: Guid) void {}
    fn vtPrepareReader(_: *anyopaque, _: *const iface.ReaderAnnouncement) anyerror!void {}
    fn vtAnnounceReader(_: *anyopaque, _: Guid) void {}
    fn vtRetractReader(_: *anyopaque, _: Guid) void {}
    fn vtDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deinit();
    }
};

// ── PL-CDR serialization ──────────────────────────────────────────────────────
//
// Goes through the zidl-generated `Disc.SPDPdiscoveredParticipantData` codec
// (`idl/rtps_discovery.idl`, `--zig-pl-cdr`, `@pl_retain_unknown`) instead of a
// hand-rolled parser — see docs/design/discovery-codec.md. `participantGuid`
// and `leaseDuration` are `@optional` in the IDL purely for the decode side
// (a peer may omit them); zzdds's own encoder always fills both.

/// Encode SPDPdiscoveredParticipantData as PL-CDR little-endian.
/// Returns a heap-allocated slice owned by the caller.
/// Whether two announcements of a participant carry the same locators, in
/// the same order.
fn participantLocatorsEql(a: *const ParticipantData, b: *const ParticipantData) bool {
    return locatorsEql(a.metatraffic_unicast_locators, b.metatraffic_unicast_locators) and
        locatorsEql(a.metatraffic_multicast_locators, b.metatraffic_multicast_locators) and
        locatorsEql(a.default_unicast_locators, b.default_unicast_locators) and
        locatorsEql(a.default_multicast_locators, b.default_multicast_locators) and
        locatorsEql(a.default_unicast_locators_for_data, b.default_unicast_locators_for_data) and
        locatorsEql(a.default_multicast_locators_for_data, b.default_multicast_locators_for_data);
}

fn locatorsEql(a: []const Locator, b: []const Locator) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!x.eql(y)) return false;
    }
    return true;
}

/// A copy of what `encodeSpdpParticipant` encodes of `ann`, its name and
/// locators owned (free with `freeLocal`).
fn dupeLocal(alloc: std.mem.Allocator, ann: *const ParticipantAnnouncement) !ParticipantAnnouncement {
    const domain_tag = try alloc.dupe(u8, ann.domain_tag);
    errdefer alloc.free(domain_tag);
    const name = try alloc.dupe(u8, ann.name);
    errdefer alloc.free(name);
    const user_data = try alloc.dupe(u8, ann.user_data);
    errdefer alloc.free(user_data);
    const meta_uc = try alloc.dupe(Locator, ann.metatraffic_unicast_locators);
    errdefer alloc.free(meta_uc);
    const meta_mc = try alloc.dupe(Locator, ann.metatraffic_multicast_locators);
    errdefer alloc.free(meta_mc);
    const def_uc = try alloc.dupe(Locator, ann.default_unicast_locators);
    errdefer alloc.free(def_uc);
    const def_mc = try alloc.dupe(Locator, ann.default_multicast_locators);
    errdefer alloc.free(def_mc);
    const service_parameters = try alloc.dupe(u8, ann.service_parameters);
    return .{
        .guid = ann.guid,
        .domain_id = ann.domain_id,
        .domain_tag = domain_tag,
        .name = name,
        .user_data = user_data,
        .metatraffic_unicast_locators = meta_uc,
        .metatraffic_multicast_locators = meta_mc,
        .default_unicast_locators = def_uc,
        .default_multicast_locators = def_mc,
        .lease_duration_ms = ann.lease_duration_ms,
        .builtin_endpoint_set = ann.builtin_endpoint_set,
        .service_parameters = service_parameters,
        .origin_clock = ann.origin_clock,
    };
}

fn freeLocal(alloc: std.mem.Allocator, ann: *ParticipantAnnouncement) void {
    alloc.free(ann.domain_tag);
    alloc.free(ann.name);
    alloc.free(ann.user_data);
    alloc.free(ann.metatraffic_unicast_locators);
    alloc.free(ann.metatraffic_multicast_locators);
    alloc.free(ann.default_unicast_locators);
    alloc.free(ann.default_multicast_locators);
    alloc.free(ann.service_parameters);
}

pub fn encodeSpdpParticipant(alloc: std.mem.Allocator, ann: *const ParticipantAnnouncement) ![]u8 {
    const lease = time_mod.RtpsDuration.fromDuration(.{
        .sec = @intCast(ann.lease_duration_ms / 1000),
        .nanosec = (ann.lease_duration_ms % 1000) * 1_000_000,
    });

    var out: Disc.SPDPdiscoveredParticipantData = .{
        .domainId = ann.domain_id,
        .protocolVersion = .{ .major = 2, .minor = 5 },
        .vendorId = .{ .vendorId = pid_mod.ZZDDS_VENDOR_ID },
        // RTPS §9.3.1.5: a participant's GUID entity_id is always the
        // well-known "participant" value — not whatever `ann.guid.entity_id`
        // holds (defensively ignored, same as the previous hand encoder).
        .participantGuid = wire_codec.guidBytes(.{ .prefix = ann.guid.prefix, .entity_id = EntityIds.participant }),
        .builtinEndpointSet = ann.builtin_endpoint_set,
        .leaseDuration = .{ .seconds = lease.seconds, .fraction = lease.fraction },
    };
    // An empty tag is the default and stays off the wire, as untagged
    // implementations send it (RTPS 2.5 Table 9.19).
    if (ann.domain_tag.len > 0) out.domainTag = @TypeOf(out.domainTag.?).fromSlice(ann.domain_tag) catch
        return error.DomainTagTooLong;
    if (ann.name.len > 0) out.participantName = ann.name;
    if (ann.user_data.len > 0) out.userData = .{
        ._maximum = @intCast(ann.user_data.len),
        ._length = @intCast(ann.user_data.len),
        ._buffer = @constCast(ann.user_data.ptr),
        ._release = false,
    };

    const meta_uc = try wire_codec.ownedDiscLocatorSeq(alloc, ann.metatraffic_unicast_locators);
    defer alloc.free(meta_uc);
    const meta_mc = try wire_codec.ownedDiscLocatorSeq(alloc, ann.metatraffic_multicast_locators);
    defer alloc.free(meta_mc);
    const def_uc = try wire_codec.ownedDiscLocatorSeq(alloc, ann.default_unicast_locators);
    defer alloc.free(def_uc);
    const def_mc = try wire_codec.ownedDiscLocatorSeq(alloc, ann.default_multicast_locators);
    defer alloc.free(def_mc);

    out.metatrafficUnicastLocatorList = wire_codec.discLocatorSeqField(
        @FieldType(Disc.SPDPdiscoveredParticipantData, "metatrafficUnicastLocatorList"),
        meta_uc,
    );
    out.metatrafficMulticastLocatorList = wire_codec.discLocatorSeqField(
        @FieldType(Disc.SPDPdiscoveredParticipantData, "metatrafficMulticastLocatorList"),
        meta_mc,
    );
    out.defaultUnicastLocatorList = wire_codec.discLocatorSeqField(
        @FieldType(Disc.SPDPdiscoveredParticipantData, "defaultUnicastLocatorList"),
        def_uc,
    );
    out.defaultMulticastLocatorList = wire_codec.discLocatorSeqField(
        @FieldType(Disc.SPDPdiscoveredParticipantData, "defaultMulticastLocatorList"),
        def_mc,
    );

    // Each sample built is a committed change of this participant's content:
    // it takes the next origin version.
    var uparams: [1]zidl_cdr.RawParam = undefined;
    var version: [origin.value_len]u8 = undefined;
    if (ann.origin_clock) |c| {
        version = c.next().value(.little);
        uparams[0] = .{ .pid = origin.pid, .bytes = &version };
        out.unknown_params = uparams[0..1];
    }

    const payload = try wire_codec.emitPlCdr(Disc.SPDPdiscoveredParticipantData, alloc, out);
    if (ann.service_parameters.len == 0) return payload;
    // The service parameters go before the sentinel of the little-endian
    // ParameterList.
    defer alloc.free(payload);
    if (ann.service_parameters.len % 4 != 0) return error.InvalidServiceParameters;
    const sentinel = [_]u8{ 0x01, 0x00, 0x00, 0x00 };
    std.debug.assert(payload[1] == 0x03 and std.mem.endsWith(u8, payload, &sentinel));
    const head = payload[0 .. payload.len - sentinel.len];
    return std.mem.concat(alloc, u8, &.{ head, ann.service_parameters, &sentinel });
}

// ── PL-CDR deserialization ────────────────────────────────────────────────────

/// Decode SPDPdiscoveredParticipantData from a PL-CDR payload (including
/// 4-byte encap header). `.lenient` matches the old hand parser's tolerance
/// for a truncated tail or a missing sentinel. All slices in the returned
/// KnownParticipant are heap-allocated; caller owns them.
pub fn decodeSpdpParticipant(
    alloc: std.mem.Allocator,
    guid_prefix: GuidPrefix,
    domain_id: u32,
    payload: []const u8,
    vendor_id: header_mod.VendorId,
) !KnownParticipant {
    if (payload.len < 4) return error.TooShort;
    var r = try zidl_cdr.CdrReader.init(payload);
    var data: Disc.SPDPdiscoveredParticipantData = .{};
    defer data.deinit(alloc);
    try Disc.SPDPdiscoveredParticipantData.deserializeFromPlCdr(&data, &r, alloc, .lenient);
    // A must-understand parameter this decoder does not know (a future
    // domain-identity PID, say) could change whether the participant is
    // ours to associate with: drop the announcement (RTPS 2.5 Table 9.6).
    if (iface.hasUnknownMustUnderstand(data.unknown_params)) return error.UnknownMustUnderstand;
    // The lenient decode keeps the last of a repeated parameter, so a
    // repeated domain ID or tag would leave the domain to whichever came
    // last. Ambiguous: drop it.
    if (try domainIdentityRepeated(payload)) return error.DuplicateParameter;
    // A zzdds peer's origin version; one that breaks the extension's rules
    // drops the announcement. Another vendor's 0x8003 means something else.
    const endian: std.builtin.Endian = if (payload[1] & 1 != 0) .little else .big;
    const zzdds = vendor_id.eql(header_mod.VENDOR_ID);
    const version: ?origin.Version = if (zzdds) try origin.find(data.unknown_params, endian) else null;

    // `guid_prefix` is the RTPS message header's own source prefix -- transport-verified,
    // in the sense that it's what our own receive path extracted from the datagram that
    // actually carried this announcement. `data.participantGuid` is merely self-asserted
    // by the sender inside the payload, and has no comparable guarantee: an ACKNACK/
    // HEARTBEAT later built from a WriterProxy/ReaderProxy sourced from this value gets
    // its INFO_DST from whatever we decide here, and a receiving writer can only tell
    // an ACKNACK was meant for it by matching INFO_DST against its own prefix -- so a
    // wrong prefix here means that writer either silently drops a legitimate ACKNACK or
    // (if entity IDs and locators happened to collide) misattributes one meant for
    // someone else. Trust the header; use the payload field only as a consistency check.
    const decoded_prefix = guid_prefix;
    if (data.participantGuid) |g| {
        const claimed_prefix = wire_codec.guidFromBytes(&g).prefix;
        if (!claimed_prefix.eql(guid_prefix)) {
            log.spdp.warn("spdp: participantGuid {x} in SPDP payload from {x} does not match the message header's source prefix -- trusting the header", .{ claimed_prefix.bytes, guid_prefix.bytes });
        }
    }

    const lease_ms: u32 = if (data.leaseDuration) |ld| blk: {
        const lease = (time_mod.RtpsDuration{ .seconds = ld.seconds, .fraction = ld.fraction }).toDuration();
        if (lease.isInfinite()) break :blk std.math.maxInt(u32);
        const ns = lease.toNs() orelse break :blk std.math.maxInt(u32);
        if (ns <= 0) break :blk 0;
        break :blk @intCast(@min(@as(i64, std.math.maxInt(u32)), @divTrunc(ns, std.time.ns_per_ms)));
    } else 10_000;

    const domain_tag: []u8 = if (data.domainTag) |t| try alloc.dupe(u8, t.slice()) else &.{};
    errdefer alloc.free(domain_tag);
    const name: []u8 = if (data.participantName) |n| try alloc.dupe(u8, n) else &.{};
    errdefer alloc.free(name);
    const user_data: []u8 = try alloc.dupe(u8, iface.discUserData(&data));
    errdefer alloc.free(user_data);

    const meta_uc = try wire_codec.wireLocatorsOwned(alloc, data.metatrafficUnicastLocatorList, zzdds);
    errdefer alloc.free(meta_uc);
    const meta_mc = try wire_codec.wireLocatorsOwned(alloc, data.metatrafficMulticastLocatorList, zzdds);
    errdefer alloc.free(meta_mc);
    const data_uc = try wire_codec.wireLocatorsOwned(alloc, data.defaultUnicastLocatorList, zzdds);
    errdefer alloc.free(data_uc);
    const data_mc = try wire_codec.wireLocatorsOwned(alloc, data.defaultMulticastLocatorList, zzdds);
    errdefer alloc.free(data_mc);

    log.spdp.debug("spdp: decoded data_uc={d} data_mc={d}", .{ data_uc.len, data_mc.len });
    for (data_uc) |loc| log.spdp.debug("spdp:   data_unicast_locator={any}", .{loc});

    return KnownParticipant{
        .alloc = alloc,
        .expires_ns = 0, // caller sets this
        .last_seen_ns = 0, // caller sets this
        .observed_interval_ns = 0,
        .probe_active = false,
        .last_writer_sn = sn_mod.SEQUENCENUMBER_UNKNOWN, // caller sets this
        .sedp_seen = false, // caller carries forward on re-announcement
        .data = ParticipantData{
            .guid = .{
                .prefix = decoded_prefix,
                .entity_id = EntityIds.participant,
            },
            .domain_id = data.domainId orelse domain_id,
            .domain_tag = domain_tag,
            .name = name,
            .user_data = user_data,
            .metatraffic_unicast_locators = meta_uc,
            .metatraffic_multicast_locators = meta_mc,
            .default_unicast_locators = data_uc,
            .default_multicast_locators = data_mc,
            .lease_duration_ms = lease_ms,
            .builtin_endpoint_set = data.builtinEndpointSet,
            .vendor_id = vendor_id,
            .origin = version,
        },
    };
}

/// Whether `payload` (a PL-CDR parameter list) carries PID_DOMAIN_ID or
/// PID_DOMAIN_TAG more than once.
fn domainIdentityRepeated(payload: []const u8) !bool {
    var r = try zidl_cdr.CdrReader.init(payload);
    var ids: u8 = 0;
    var tags: u8 = 0;
    while (try r.readPlParam(.lenient)) |p| {
        switch (p.pid) {
            pid_mod.PidTable.DOMAIN_ID => ids += 1,
            pid_mod.PidTable.DOMAIN_TAG => tags += 1,
            else => {},
        }
        if (ids > 1 or tags > 1) return true;
        try r.seekTo(p.end_pos);
    }
    return false;
}

/// Parse "a.b.c.d:port" into a UDP4 Locator. Returns null on any parse failure.
fn parseLocatorStr(s: []const u8) ?Locator {
    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return null;
    const port = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch return null;
    var addr: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s[0..colon], '.');
    var i: usize = 0;
    while (it.next()) |part| {
        if (i >= 4) return null;
        addr[i] = std.fmt.parseInt(u8, part, 10) catch return null;
        i += 1;
    }
    if (i != 4) return null;
    return Locator.udp4(addr, port);
}

// ── Tests ─────────────────────────────────────────────────────────────────────

/// A minimal little-endian SPDP payload: the participant GUID and a sentinel.
fn testPayload(prefix: GuidPrefix) [28]u8 {
    var p: [28]u8 = undefined;
    p[0..8].* = .{ 0x00, 0x03, 0x00, 0x00, 0x50, 0x00, 0x10, 0x00 };
    p[8..20].* = prefix.bytes;
    p[20..28].* = .{ 0x00, 0x00, 0x01, 0xc1, 0x01, 0x00, 0x00, 0x00 };
    return p;
}

const TestDiscovered = struct {
    n: u32 = 0,
    fn onDiscovered(ctx: *anyopaque, _: *const ParticipantData) void {
        const self: *TestDiscovered = @ptrCast(@alignCast(ctx));
        self.n += 1;
    }
    fn ignoreGuid(_: *anyopaque, _: Guid) void {}
    fn ignoreWriter(_: *anyopaque, _: *const iface.WriterData) void {}
    fn ignoreReader(_: *anyopaque, _: *const iface.ReaderData) void {}
    fn ignoreWlp(_: *anyopaque, _: GuidPrefix, _: u8) void {}
    fn callbacks(self: *TestDiscovered) Callbacks {
        return .{
            .ctx = self,
            .on_participant_discovered = onDiscovered,
            .on_participant_lost = ignoreGuid,
            .on_writer_discovered = ignoreWriter,
            .on_writer_lost = ignoreGuid,
            .on_reader_discovered = ignoreReader,
            .on_reader_lost = ignoreGuid,
            .on_wlp_alive = ignoreWlp,
        };
    }
};

test "a broker service introduction is not discovered as an ordinary participant" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer self.deinit();
    var seen: TestDiscovered = .{};
    const cbs = seen.callbacks();
    self.callbacks = &cbs;

    const peer: GuidPrefix = .{ .bytes = @splat(0x42) };
    const payload = testPayload(peer);
    var param_buf: [64]u8 = undefined;
    const intro = @import("../broker/introduction.zig");
    const context: @import("../broker/wire.zig").schema.ServiceRequestContext = .{
        .descriptor_version = intro.descriptor_version,
        .service_kind = intro.broker_discovery,
        .admission_attempt = @splat(1),
        .client_nonce = @splat(2),
    };
    const request = try intro.writeParameter(&param_buf, .little, intro.pid_request, context);
    var buf: [256]u8 = undefined;
    SpdpEndpoints.onReceive(self, try bootstrap_rtps.writeDirectedSpdp(&buf, peer, GuidPrefix.unknown, 1, request, &payload), .invalid, .none);
    try std.testing.expectEqual(@as(u32, 0), seen.n);
    // Nor one whose zzdds vendor comes from INFO_SRC after a foreign header.
    var relayed: [300]u8 = undefined;
    SpdpEndpoints.onReceive(self, try bootstrap_rtps.testWithInfoSrc(&relayed, try bootstrap_rtps.writeDirectedSpdp(&buf, peer, GuidPrefix.unknown, 2, request, &payload), peer), .invalid, .none);
    try std.testing.expectEqual(@as(u32, 0), seen.n);
    SpdpEndpoints.onReceive(self, try bootstrap_rtps.writeDirectedSpdp(&buf, peer, GuidPrefix.unknown, 3, &.{}, &payload), .invalid, .none);
    try std.testing.expectEqual(@as(u32, 1), seen.n);
}

test "the announcement carries the broker service capabilities in its canonical sample" {
    const alloc = std.testing.allocator;
    const intro = @import("../broker/introduction.zig");
    const schema = @import("../broker/wire.zig").schema;
    var caps: schema.ServiceCapabilities = .{ .descriptor_version = intro.descriptor_version };
    var broker: schema.ServiceDescriptor = .{
        .service_kind = intro.broker_discovery,
        .roles = schema.ROLE_SERVER,
        .introduction_writer = intro.introduction_writer,
        .introduction_reader = intro.introduction_reader,
    };
    broker.versions.appendAssumeCapacity(.{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 0 });
    broker.encodings.appendAssumeCapacity(1);
    caps.services.appendAssumeCapacity(broker);
    var param_buf: [128]u8 = undefined;
    const param = try intro.writeParameter(&param_buf, .little, intro.pid_capabilities, caps);

    const prefix: GuidPrefix = .{ .bytes = @splat(0x24) };
    var ann: ParticipantAnnouncement = .{
        .guid = .{ .prefix = prefix, .entity_id = EntityIds.participant },
        .domain_id = 7,
        .domain_tag = "prod",
        .name = "broker",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .service_parameters = param,
    };
    const payload = try encodeSpdpParticipant(alloc, &ann);
    defer alloc.free(payload);
    const participant = try intro.parseParticipant(payload, 7, "prod", schema.ROLE_SERVER);
    try std.testing.expectEqualSlices(u8, &prefix.bytes, participant.guid[0..12]);
    try std.testing.expectEqual(schema.ROLE_SERVER, participant.service().roles);
    // Ordinary peers decode it as before.
    var known = try decodeSpdpParticipant(alloc, prefix, 7, payload, header_mod.VENDOR_ID);
    defer known.deinit();
    try std.testing.expectEqualStrings("broker", known.data.name);

    // Without parameters, nothing is added; misaligned ones are refused.
    ann.service_parameters = &.{};
    const plain = try encodeSpdpParticipant(alloc, &ann);
    defer alloc.free(plain);
    try std.testing.expectEqual(payload.len - param.len, plain.len);
    try std.testing.expectEqual(null, try intro.findPayloadParameter(plain, intro.pid_capabilities));
    ann.service_parameters = param[0 .. param.len - 2];
    try std.testing.expectError(error.InvalidServiceParameters, encodeSpdpParticipant(alloc, &ann));
}

test "the local sample is a copy of what the participant announces" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer self.deinit();
    try std.testing.expectEqual(null, try self.copyLocalSample(alloc));
    var seen: TestDiscovered = .{};
    const cbs = seen.callbacks();
    const ann: ParticipantAnnouncement = .{
        .guid = .{ .prefix = .{ .bytes = @splat(0x25) }, .entity_id = EntityIds.participant },
        .domain_id = 0,
        .name = "client",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .service_parameters = &.{ 0x04, 0x80, 0x04, 0x00, 1, 2, 3, 4 },
    };
    try self.start(&ann, &cbs);
    defer self.stop();
    const sample = (try self.copyLocalSample(alloc)).?;
    defer alloc.free(sample);
    const expected = try encodeSpdpParticipant(alloc, &ann);
    defer alloc.free(expected);
    try std.testing.expectEqualSlices(u8, expected, sample);
}

test "each participant sample built takes the next origin version; only a zzdds peer's is read" {
    const alloc = std.testing.allocator;
    const prefix: GuidPrefix = .{ .bytes = @splat(0x25) };
    var clock = origin.Clock.init(@splat(0x3c));
    const ann: ParticipantAnnouncement = .{
        .guid = .{ .prefix = prefix, .entity_id = EntityIds.participant },
        .domain_id = 7,
        .name = "p",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .origin_clock = &clock,
    };
    const first = try encodeSpdpParticipant(alloc, &ann);
    defer alloc.free(first);
    const second = try encodeSpdpParticipant(alloc, &ann);
    defer alloc.free(second);

    var a = try decodeSpdpParticipant(alloc, prefix, 7, first, header_mod.VENDOR_ID);
    defer a.deinit();
    var b = try decodeSpdpParticipant(alloc, prefix, 7, second, header_mod.VENDOR_ID);
    defer b.deinit();
    try std.testing.expectEqual(@as(u64, 1), a.data.origin.?.revision);
    try std.testing.expectEqual(@as(u64, 2), b.data.origin.?.revision);
    try std.testing.expectEqualSlices(u8, &clock.incarnation, &a.data.origin.?.incarnation);
    // The broker reads the same incarnation from it.
    const intro = @import("../broker/introduction.zig");
    try std.testing.expectEqual(@as(?[16]u8, clock.incarnation), (try intro.findPayloadParameter(first, origin.pid)).?.value[0..16].*);

    // Another vendor's 0x8003 is not ours to read.
    var foreign = try decodeSpdpParticipant(alloc, prefix, 7, first, .{ .bytes = .{ 0x01, 0x10 } });
    defer foreign.deinit();
    try std.testing.expectEqual(@as(?origin.Version, null), foreign.data.origin);

    // A zzdds peer's repeated or zero version drops the announcement.
    const v = a.data.origin.?;
    const twice = try std.mem.concat(alloc, u8, &.{ first[0 .. first.len - 4], &v.encode(.little), first[first.len - 4 ..] });
    defer alloc.free(twice);
    try std.testing.expectError(error.InvalidOriginVersion, decodeSpdpParticipant(alloc, prefix, 7, twice, header_mod.VENDOR_ID));
    const zero = try alloc.dupe(u8, first);
    defer alloc.free(zero);
    const at = std.mem.indexOf(u8, zero, &v.encode(.little)).?;
    @memset(zero[at + 20 .. at + 28], 0);
    try std.testing.expectError(error.InvalidOriginVersion, decodeSpdpParticipant(alloc, prefix, 7, zero, header_mod.VENDOR_ID));
}

test "filterKnownParticipantLocators propagates remote metatraffic decision to loopback-only default data locators" {
    const ReachTcp = struct {
        fn canReach(_: *anyopaque, loc: *const Locator) bool {
            return loc.* == .tcp_v4;
        }
    };

    const alloc = std.testing.allocator;
    const local_lan = Locator.udp4(.{ 192, 168, 8, 181 }, 53410);
    const remote_lan = Locator.udp4(.{ 192, 168, 8, 101 }, 53410);
    const lo_udp = Locator.udp4(.{ 127, 0, 0, 1 }, 53410);
    const lo_tcp = Locator.tcp4(.{ 127, 0, 0, 1 }, 40000);

    var stub: iface.TestUnicastTransport = .{ .local_locs = &.{ local_lan, lo_udp }, .allow_v6 = false };
    var dummy: u8 = 0;
    const spdp = try SpdpEndpoints.init(alloc, stub.asTransport(), 0, 3_000);
    defer spdp.deinit();
    spdp.data_reachable = .{ .ctx = &dummy, .can_reach = ReachTcp.canReach };

    // Remote metatraffic locators prove the peer is on another host, so even a
    // loopback-only default data list must have loopback stripped (both for
    // discovery transport and for data_reachable).
    var remote_kp: KnownParticipant = .{
        .alloc = alloc,
        .data = .{
            .guid = .{ .prefix = .{ .bytes = @splat(0x31) }, .entity_id = EntityIds.participant },
            .domain_id = 0,
            .name = "",
            .vendor_id = header_mod.VENDOR_ID,
            .metatraffic_unicast_locators = try alloc.dupe(Locator, &.{ remote_lan, lo_udp }),
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = try alloc.dupe(Locator, &.{ lo_udp, lo_tcp }),
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
        },
        .expires_ns = 0,
        .last_seen_ns = 0,
        .observed_interval_ns = 0,
        .probe_active = false,
        .last_writer_sn = 0,
        .sedp_seen = false,
    };
    defer remote_kp.deinit();
    spdp.filterKnownParticipantLocators(&remote_kp);
    try std.testing.expectEqualSlices(Locator, &.{remote_lan}, remote_kp.data.metatraffic_unicast_locators);
    try std.testing.expectEqual(@as(usize, 0), remote_kp.data.default_unicast_locators.len);
    try std.testing.expectEqual(@as(usize, 0), remote_kp.data.default_unicast_locators_for_data.len);

    // Same-host metatraffic locators keep loopback in both metatraffic and data_reachable lists.
    var local_kp: KnownParticipant = .{
        .alloc = alloc,
        .data = .{
            .guid = .{ .prefix = .{ .bytes = @splat(0x32) }, .entity_id = EntityIds.participant },
            .domain_id = 0,
            .name = "",
            .vendor_id = header_mod.VENDOR_ID,
            .metatraffic_unicast_locators = try alloc.dupe(Locator, &.{ local_lan, lo_udp }),
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = try alloc.dupe(Locator, &.{ lo_udp, lo_tcp }),
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
        },
        .expires_ns = 0,
        .last_seen_ns = 0,
        .observed_interval_ns = 0,
        .probe_active = false,
        .last_writer_sn = 0,
        .sedp_seen = false,
    };
    defer local_kp.deinit();
    spdp.filterKnownParticipantLocators(&local_kp);
    try std.testing.expectEqualSlices(Locator, &.{ local_lan, lo_udp }, local_kp.data.metatraffic_unicast_locators);
    try std.testing.expectEqualSlices(Locator, &.{lo_udp}, local_kp.data.default_unicast_locators);
    try std.testing.expectEqualSlices(Locator, &.{lo_tcp}, local_kp.data.default_unicast_locators_for_data);
}

test "a participant's locators of zzdds's vendor-specific kinds are its transports only from zzdds" {
    const alloc = std.testing.allocator;
    const prefix: GuidPrefix = .{ .bytes = @splat(0x26) };
    const locs = [_]Locator{
        Locator.tcp4(.{ 10, 0, 0, 1 }, 7410),
        .{ .shmem = .{ .host = 0x1122_3344_5566_7788, .key = 9, .version = 2 } },
    };
    const ann: ParticipantAnnouncement = .{
        .guid = .{ .prefix = prefix, .entity_id = EntityIds.participant },
        .domain_id = 7,
        .name = "p",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &locs,
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    const bytes = try encodeSpdpParticipant(alloc, &ann);
    defer alloc.free(bytes);

    var ours = try decodeSpdpParticipant(alloc, prefix, 7, bytes, header_mod.VENDOR_ID);
    defer ours.deinit();
    try std.testing.expect(ours.data.default_unicast_locators[0] == .tcp_v4);
    try std.testing.expect(ours.data.default_unicast_locators[1] == .shmem);

    // Another vendor's are its own transports, whatever their kind.
    var foreign = try decodeSpdpParticipant(alloc, prefix, 7, bytes, header_mod.VENDOR_ID_ECLIPSE_CYCLONE);
    defer foreign.deinit();
    for (foreign.data.default_unicast_locators, locs) |got, sent| {
        try std.testing.expect(got == .custom);
        try std.testing.expectEqual(sent.toRtpsWire(), got.toRtpsWire());
    }
}

test "SPDP startup burst schedules jittered intervals, resends same SN, and disables at count=0" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    // 1. Default burst (count=2, period=100ms) schedules ±25% jittered intervals
    //    in [75ms, 125ms], then falls back to announcement_period_ms (3000ms).
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3_000);
    defer spdp.deinit();
    try std.testing.expectEqual(@as(u32, 2), spdp.initial_burst_extra_count);
    try std.testing.expectEqual(@as(u32, 100), spdp.initial_burst_period_ms);

    spdp.mu.lock();
    spdp.startup_burst_remaining = spdp.initial_burst_extra_count;
    spdp.jitter_state = SpdpEndpoints.seedJitter(@splat(0x42), 1_000_000);
    const t0: i64 = 10 * std.time.ns_per_s;
    const t1 = spdp.nextAnnounceNs(t0);
    try std.testing.expect(t1 - t0 >= 75 * std.time.ns_per_ms);
    try std.testing.expect(t1 - t0 <= 125 * std.time.ns_per_ms);

    spdp.startup_burst_remaining = 1;
    const t2 = spdp.nextAnnounceNs(t1);
    try std.testing.expect(t2 - t1 >= 75 * std.time.ns_per_ms);
    try std.testing.expect(t2 - t1 <= 125 * std.time.ns_per_ms);

    spdp.startup_burst_remaining = 0;
    const t3 = spdp.nextAnnounceNs(t2);
    try std.testing.expectEqual(3_000 * std.time.ns_per_ms, t3 - t2);
    spdp.mu.unlock();

    // 2. count=0 disables the startup burst completely.
    spdp.setInitialBurst(0, 100);
    spdp.mu.lock();
    spdp.startup_burst_remaining = spdp.initial_burst_extra_count;
    const t_disabled = spdp.nextAnnounceNs(t0);
    spdp.mu.unlock();
    try std.testing.expectEqual(3_000 * std.time.ns_per_ms, t_disabled - t0);

    // 3. Burst period is clamped to announcement_period_ms even after +25% jitter.
    const spdp_short = try SpdpEndpoints.init(alloc, mt.transport(), 0, 40);
    defer spdp_short.deinit();
    spdp_short.setInitialBurst(1, 200);
    spdp_short.mu.lock();
    spdp_short.last_regular_announce_ns = t0;
    spdp_short.startup_burst_remaining = 1;
    spdp_short.jitter_state = SpdpEndpoints.seedJitter(@splat(0x77), 0);
    const dt_capped = spdp_short.nextAnnounceNs(t0) - t0;
    spdp_short.mu.unlock();
    try std.testing.expect(dt_capped >= 30 * std.time.ns_per_ms);
    try std.testing.expect(dt_capped <= 40 * std.time.ns_per_ms);

    // 4. Long burst cannot postpone the next regular fresh-SN announcement.
    spdp.setInitialBurst(10, 1_000);
    spdp.mu.lock();
    spdp.last_regular_announce_ns = t0;
    spdp.startup_burst_remaining = 10;
    const near_regular = t0 + 2_700 * std.time.ns_per_ms;
    const due = spdp.nextAnnounceNs(near_regular);
    spdp.mu.unlock();
    try std.testing.expectEqual(t0 + 3_000 * std.time.ns_per_ms, due);
}

test "SPDP incumbent replies immediately via unicast before SEDP; cold-start burst suppresses reply" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();

    const loc_inc = Locator.udp4(.{ 127, 0, 0, 1 }, 7410);
    const loc_join = Locator.udp4(.{ 127, 0, 0, 1 }, 7412);
    const mt_inc = try mock.MockTransport.init(alloc, net, &.{loc_inc});
    defer mt_inc.deinit();
    const mt_join = try mock.MockTransport.init(alloc, net, &.{loc_join});
    defer mt_join.deinit();

    const inc = try SpdpEndpoints.init(alloc, mt_inc.transport(), 0, 3_000);
    defer inc.deinit();
    const joiner = try SpdpEndpoints.init(alloc, mt_join.transport(), 0, 3_000);
    defer joiner.deinit();

    const Ctx = struct {
        reply_queued_before_sedp: bool = false,
        sedp_called: bool = false,
        joiner_discovered: bool = false,
        mt_join: *mock.MockTransport = undefined,

        fn onIncSedp(ctx: *anyopaque, _: *const ParticipantData) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.sedp_called = true;
            c.reply_queued_before_sedp = c.mt_join.queueLen() > 0;
        }
        fn onJoinDisc(ctx: *anyopaque, _: *const ParticipantData) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.joiner_discovered = true;
        }
        fn noopLost(_: *anyopaque, _: GuidPrefix) void {}
        fn noopLostDcps(_: *anyopaque, _: Guid) void {}
    };

    const inc_guid = Guid{ .prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 1 } }, .entity_id = EntityIds.participant };
    const join_guid = Guid{ .prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 2 } }, .entity_id = EntityIds.participant };

    var test_ctx = Ctx{ .mt_join = mt_join };
    inc.setSedp(&test_ctx, Ctx.onIncSedp, Ctx.noopLost);

    const noop_wlp = struct {
        fn f(_: *anyopaque, _: GuidPrefix, _: u8) void {}
    }.f;
    const noop_cbs = Callbacks{
        .ctx = &test_ctx,
        .on_participant_discovered = struct {
            fn f(_: *anyopaque, _: *const ParticipantData) void {}
        }.f,
        .on_participant_lost = Ctx.noopLostDcps,
        .on_writer_discovered = struct {
            fn f(_: *anyopaque, _: *const iface.WriterData) void {}
        }.f,
        .on_writer_lost = Ctx.noopLostDcps,
        .on_reader_discovered = struct {
            fn f(_: *anyopaque, _: *const iface.ReaderData) void {}
        }.f,
        .on_reader_lost = Ctx.noopLostDcps,
        .on_wlp_alive = noop_wlp,
    };
    const join_cbs = Callbacks{
        .ctx = &test_ctx,
        .on_participant_discovered = Ctx.onJoinDisc,
        .on_participant_lost = Ctx.noopLostDcps,
        .on_writer_discovered = noop_cbs.on_writer_discovered,
        .on_writer_lost = Ctx.noopLostDcps,
        .on_reader_discovered = noop_cbs.on_reader_discovered,
        .on_reader_lost = Ctx.noopLostDcps,
        .on_wlp_alive = noop_wlp,
    };

    const inc_ann = ParticipantAnnouncement{
        .guid = inc_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_inc},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_inc},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try inc.start(&inc_ann, &noop_cbs);
    defer inc.stop();
    net.deliverAll();
    inc.mu.lock();
    inc.startup_burst_remaining = 0;
    inc.mu.unlock();

    // Feed a late joiner's SPDP payload directly into the incumbent:
    // incumbent must queue a unicast SPDP reply to `loc_join` BEFORE `onIncSedp`.
    const join_ann = ParticipantAnnouncement{
        .guid = join_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_join},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_join},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try joiner.start(&join_ann, &join_cbs);
    defer joiner.stop();
    const join_payload = (try joiner.copyLocalSample(alloc)).?;
    defer alloc.free(join_payload);
    mt_join.deliver();
    inc.processSpdpPayload(join_guid.prefix, 1, join_payload, .{ .bytes = .{ 0x00, 0x00 } });

    try std.testing.expect(test_ctx.sedp_called);
    try std.testing.expect(test_ctx.reply_queued_before_sedp);
    try std.testing.expectEqual(@as(usize, 1), mt_join.queueLen());

    // Cold-start case: when startup_burst_remaining > 0, no immediate unicast
    // reply is sent when a new peer arrives (multicast burst handles it).
    const loc_cold = Locator.udp4(.{ 127, 0, 0, 1 }, 7414);
    const mt_cold = try mock.MockTransport.init(alloc, net, &.{loc_cold});
    defer mt_cold.deinit();
    const cold = try SpdpEndpoints.init(alloc, mt_cold.transport(), 0, 3_000);
    defer cold.deinit();
    const cold_guid = Guid{ .prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 3 } }, .entity_id = EntityIds.participant };

    inc.mu.lock();
    inc.startup_burst_remaining = 2;
    inc.mu.unlock();

    const cold_ann = ParticipantAnnouncement{
        .guid = cold_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_cold},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_cold},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try cold.start(&cold_ann, &noop_cbs);
    defer cold.stop();
    const cold_payload = (try cold.copyLocalSample(alloc)).?;
    defer alloc.free(cold_payload);
    mt_cold.deliver();
    inc.processSpdpPayload(cold_guid.prefix, 1, cold_payload, .{ .bytes = .{ 0x00, 0x00 } });

    try std.testing.expectEqual(@as(usize, 0), mt_cold.queueLen());

    // Opt-out case: when unicast_reply_on_discovery is false, no immediate
    // unicast reply is sent even when startup_burst_remaining == 0.
    const loc_optout = Locator.udp4(.{ 127, 0, 0, 1 }, 7416);
    const mt_optout = try mock.MockTransport.init(alloc, net, &.{loc_optout});
    defer mt_optout.deinit();
    const optout = try SpdpEndpoints.init(alloc, mt_optout.transport(), 0, 3_000);
    defer optout.deinit();
    const optout_guid = Guid{ .prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 4 } }, .entity_id = EntityIds.participant };

    inc.mu.lock();
    inc.startup_burst_remaining = 0;
    inc.mu.unlock();
    inc.setUnicastReplyOnDiscovery(false);

    const optout_ann = ParticipantAnnouncement{
        .guid = optout_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_optout},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_optout},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try optout.start(&optout_ann, &noop_cbs);
    defer optout.stop();
    const optout_payload = (try optout.copyLocalSample(alloc)).?;
    defer alloc.free(optout_payload);
    mt_optout.deliver();
    inc.processSpdpPayload(optout_guid.prefix, 1, optout_payload, .{ .bytes = .{ 0x00, 0x00 } });

    try std.testing.expectEqual(@as(usize, 0), mt_optout.queueLen());
}

test "SPDP regular announcement clears startup burst and enables immediate unicast reply" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const backend_mod = @import("../runtime/backend.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();

    const loc_inc = Locator.udp4(.{ 127, 0, 0, 1 }, 7420);
    const loc_cold = Locator.udp4(.{ 127, 0, 0, 1 }, 7422);
    const loc_late = Locator.udp4(.{ 127, 0, 0, 1 }, 7424);
    const mt_inc = try mock.MockTransport.init(alloc, net, &.{loc_inc});
    defer mt_inc.deinit();
    const mt_cold = try mock.MockTransport.init(alloc, net, &.{loc_cold});
    defer mt_cold.deinit();
    const mt_late = try mock.MockTransport.init(alloc, net, &.{loc_late});
    defer mt_late.deinit();

    var sb = backend_mod.ScriptedBackend.init(1_000);
    var rt = runtime_mod.Runtime.init(sb.clock(), sb.backend(), .{ .mode = .manual });
    defer {
        rt.releaseOwner();
        var turns: usize = 0;
        while (rt.getState() != .backend_stopped and turns < 1000) : (turns += 1) {
            _ = rt.drive(64, 0) catch break;
        }
        rt.deinit();
    }
    var ingress = runtime_mod.Context.init(&rt, 16);
    var timers = runtime_mod.Context.init(&rt, 0);
    var budget = QueuedReceive.budgetFor(&ingress);

    // announcement_period_ms = 1 with default burst (count=2, period=100ms):
    // every timer tick takes the regular-announcement branch.
    const inc = try SpdpEndpoints.init(alloc, mt_inc.transport(), 0, 1);
    defer inc.deinit();
    inc.attachRuntime(&rt, &ingress, &budget, &timers);

    const noop_wlp = struct {
        fn f(_: *anyopaque, _: GuidPrefix, _: u8) void {}
    }.f;
    var dummy_ctx: u8 = 0;
    const noop_cbs = Callbacks{
        .ctx = &dummy_ctx,
        .on_participant_discovered = struct {
            fn f(_: *anyopaque, _: *const ParticipantData) void {}
        }.f,
        .on_participant_lost = struct {
            fn f(_: *anyopaque, _: Guid) void {}
        }.f,
        .on_writer_discovered = struct {
            fn f(_: *anyopaque, _: *const iface.WriterData) void {}
        }.f,
        .on_writer_lost = struct {
            fn f(_: *anyopaque, _: Guid) void {}
        }.f,
        .on_reader_discovered = struct {
            fn f(_: *anyopaque, _: *const iface.ReaderData) void {}
        }.f,
        .on_reader_lost = struct {
            fn f(_: *anyopaque, _: Guid) void {}
        }.f,
        .on_wlp_alive = noop_wlp,
    };

    const inc_guid = Guid{ .prefix = .{ .bytes = .{ 2, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 1 } }, .entity_id = EntityIds.participant };
    const cold_guid = Guid{ .prefix = .{ .bytes = .{ 2, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 2 } }, .entity_id = EntityIds.participant };
    const late_guid = Guid{ .prefix = .{ .bytes = .{ 2, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 3 } }, .entity_id = EntityIds.participant };

    const inc_ann = ParticipantAnnouncement{
        .guid = inc_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_inc},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_inc},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try inc.start(&inc_ann, &noop_cbs);
    defer {
        inc.stop();
        ingress.close();
        timers.close();
        while (true) {
            const res = rt.drive(64, 0) catch break;
            if (res.turns == 0) break;
        }
    }

    // Before the first timer fires, startup_burst_remaining > 0 suppresses unicast reply.
    const cold = try SpdpEndpoints.init(alloc, mt_cold.transport(), 0, 3_000);
    defer cold.deinit();
    const cold_ann = ParticipantAnnouncement{
        .guid = cold_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_cold},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_cold},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try cold.start(&cold_ann, &noop_cbs);
    defer cold.stop();
    const cold_payload = (try cold.copyLocalSample(alloc)).?;
    defer alloc.free(cold_payload);
    mt_cold.deliver();
    inc.processSpdpPayload(cold_guid.prefix, 1, cold_payload, .{ .bytes = .{ 0x00, 0x00 } });
    try std.testing.expectEqual(@as(usize, 0), mt_cold.queueLen());

    // Advance virtual time past 1 ms so the regular-announcement timer fires.
    _ = try rt.drive(64, 2 * std.time.ns_per_ms);

    // Now startup_burst_remaining must be 0 and a late joiner gets an immediate unicast reply.
    const late = try SpdpEndpoints.init(alloc, mt_late.transport(), 0, 3_000);
    defer late.deinit();
    const late_ann = ParticipantAnnouncement{
        .guid = late_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{loc_late},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{loc_late},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try late.start(&late_ann, &noop_cbs);
    defer late.stop();
    const late_payload = (try late.copyLocalSample(alloc)).?;
    defer alloc.free(late_payload);
    mt_late.deliver();
    inc.processSpdpPayload(late_guid.prefix, 1, late_payload, .{ .bytes = .{ 0x00, 0x00 } });
    try std.testing.expectEqual(@as(usize, 1), mt_late.queueLen());
}

test "SPDP multicast port relays non-SPDP metatraffic (SEDP DATA and HEARTBEAT) to callback" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const builder_mod = @import("../rtps/message/builder.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3_000);
    defer spdp.deinit();

    const Ctx = struct {
        relayed: usize = 0,
        fn onRelay(ctx: *anyopaque, _: []const u8, _: Locator, _: tr_iface.Channel) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.relayed += 1;
        }
    };
    var relay_ctx = Ctx{};
    spdp.setMulticastMetatrafficFn(&relay_ctx, Ctx.onRelay);

    const peer_prefix = GuidPrefix{ .bytes = .{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2 } };
    const dummy_loc = Locator.udp4(.{ 127, 0, 0, 1 }, 7400);
    const dummy_ch = tr_iface.Channel{ .token = 0, .generation = 0 };
    const flatten = struct {
        fn f(b: *const builder_mod.MessageBuilder, out: []u8) []const u8 {
            var pos: usize = 0;
            for (b.iovecs()) |v| {
                @memcpy(out[pos..][0..v.len], v.base[0..v.len]);
                pos += v.len;
            }
            return out[0..pos];
        }
    }.f;

    // 1. SPDP-only DATA must NOT invoke the metatraffic relay.
    {
        var buf: [256]u8 = undefined;
        var flat: [256]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&buf, peer_prefix);
        b.addData(.{
            .reader_entity_id = EntityIds.spdp_builtin_participant_reader,
            .writer_entity_id = EntityIds.spdp_builtin_participant_writer,
            .writer_sn = 1,
        }, &.{ 0x00, 0x03, 0x00, 0x00 });
        SpdpEndpoints.onReceive(spdp, flatten(&b, &flat), dummy_loc, dummy_ch);
        try std.testing.expectEqual(@as(usize, 0), relay_ctx.relayed);
    }

    // 2. SEDP subscription DATA arriving on the multicast port MUST be relayed.
    {
        var buf: [256]u8 = undefined;
        var flat: [256]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&buf, peer_prefix);
        b.addData(.{
            .reader_entity_id = EntityIds.sedp_builtin_subscriptions_reader,
            .writer_entity_id = EntityIds.sedp_builtin_subscriptions_writer,
            .writer_sn = 1,
        }, &.{ 0x00, 0x03, 0x00, 0x00 });
        SpdpEndpoints.onReceive(spdp, flatten(&b, &flat), dummy_loc, dummy_ch);
        try std.testing.expectEqual(@as(usize, 1), relay_ctx.relayed);
    }

    // 3. SEDP HEARTBEAT arriving on the multicast port MUST be relayed.
    {
        var buf: [256]u8 = undefined;
        var flat: [256]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&buf, peer_prefix);
        b.addHeartbeat(
            EntityIds.sedp_builtin_subscriptions_reader,
            EntityIds.sedp_builtin_subscriptions_writer,
            1,
            1,
            1,
            false,
            false,
        );
        SpdpEndpoints.onReceive(spdp, flatten(&b, &flat), dummy_loc, dummy_ch);
        try std.testing.expectEqual(@as(usize, 2), relay_ctx.relayed);
    }
}
