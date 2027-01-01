//! DomainParticipantFactoryImpl — DCPS DomainParticipantFactory implementation.
//!
//! Not a singleton. Each DomainParticipantFactoryImpl holds a transport, discovery
//! plugin, and security plugins. Multiple factory instances may coexist in a process.
//!
//! Usage:
//!   var factory = try DomainParticipantFactoryImpl.init(alloc, transport, discovery, security, .spec_random, .{});
//!   defer factory.deinit();
//!   const dp = factory.toDDSFactory().create_participant(0, .{}, nil_dp_listener, 0);
//!   defer dp.deinit();

const std = @import("std");
const builtin = @import("builtin");
const DDS = @import("zzdds_generated").DDS;
const nil = @import("nil.zig");
const participant_mod = @import("participant.zig");
const Mutex = @import("../util/mutex.zig").Mutex;
const DefaultQos = @import("default_qos.zig").DefaultQos;
const guid_gen = @import("../util/guid_gen.zig");
const config_mod = @import("../config/schema.zig");
const generated_config_mod = @import("../config/generated.zig");
const trace_mod = @import("../trace.zig");
const c_abi_handle = @import("../util/c_abi_handle.zig");
const runtime_mod = @import("../runtime/core.zig");
const default_registry = @import("../runtime/default_registry.zig");
const broker_client = @import("../broker/participant_client.zig");
const log_mod = @import("../log.zig");
const listener_box_mod = @import("../util/listener_box.zig");

pub const Transport = participant_mod.Transport;
pub const Discovery = participant_mod.Discovery;
pub const SecurityPlugins = participant_mod.SecurityPlugins;
pub const GuidStrategy = config_mod.GuidStrategy;

pub const DomainParticipantFactoryImpl = struct {
    alloc: std.mem.Allocator,
    transport: Transport,
    discovery: Discovery,
    security: SecurityPlugins,
    config: config_mod.Config,
    guid_strategy: GuidStrategy,
    /// Replaced by `set_qos` and read under `qos_mu`.
    factory_qos: DDS.DomainParticipantFactoryQos,
    /// A leaf, guarding `factory_qos`.
    qos_mu: Mutex = .{},
    default_dp_qos: DefaultQos(DDS.DomainParticipantQos),
    /// See `setTraceSink`.
    trace_sink: ?trace_mod.Sink = null,

    /// Active participants owned by this factory; guarded by `mu`.
    participants: std.ArrayListUnmanaged(*participant_mod.DomainParticipantImpl),

    mu: Mutex,

    /// The runtime new participants use, with the factory's own owner
    /// reference; guarded by `mu`. Null: each
    /// creation resolves the default runtime
    /// (docs/design/concurrency/runtime.md#selected-selection-hierarchy).
    runtime: ?*runtime_mod.Runtime = null,
    /// The runtime the transport and discovery run on, and how many
    /// participants, made or being made and not yet freed, run on it;
    /// guarded by `mu`. Both plugins serve every participant of the
    /// factory, so they share one runtime: another replaces it only once
    /// they are all freed.
    attached_runtime: ?*runtime_mod.Runtime = null,
    attached_users: u32 = 0,

    fac_c_abi: c_abi_handle.CachedCAbiHandle = .{},
    // Owner, each runtime user, and in-flight participant create/delete calls.
    lifetime: @import("../util/entity_quiesce.zig").EntityQuiesce = .{},
    /// Runs after the final participant and this factory have been reclaimed.
    /// The participant's runtime reference still protects plugin cleanup.
    on_destroy: ?runtime_mod.Hook = null,

    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        transport: Transport,
        discovery: Discovery,
        security: SecurityPlugins,
        guid_strategy: GuidStrategy,
        config: config_mod.Config,
    ) !*Self {
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .discovery = discovery,
            .security = security,
            .config = config,
            .guid_strategy = guid_strategy,
            .factory_qos = .{},
            .default_dp_qos = .{ .value = .{} },
            .participants = .empty,
            .mu = .{},
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.lifetime.close();
        self.fac_c_abi.retire();
        self.mu.lock();
        var participants = self.participants;
        self.participants = .empty;
        self.mu.unlock();
        for (participants.items) |p| p.deinit();
        participants.deinit(self.alloc);
        self.lifetime.beginTeardown(self, destroy);
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const hook = self.on_destroy;
        const rt = self.runtime;
        self.fac_c_abi.free(self.alloc);
        self.default_dp_qos.deinit(self.alloc);
        self.alloc.destroy(self);
        if (hook) |h| h.run(h.ctx);
        if (rt) |r| r.releaseOwner();
    }

    /// Sends the wire trace of participants created from now on to `sink`
    /// instead of the sink their config names; their config's scope and
    /// filter still apply (trace.zig's `tracersFor`). For a Zig application
    /// that wants a sink of its own, such as an in-memory one in a test or
    /// an `AsyncRingSink`. Null restores the configured sinks. `sink` must
    /// outlive those participants. Does nothing without `-Dwire-trace`.
    pub fn setTraceSink(self: *Self, sink: ?trace_mod.Sink) void {
        self.trace_sink = sink;
    }

    /// Selects the runtime for participants created from now on, taking an
    /// owner reference to it and releasing the previous selection's.
    /// Existing participants keep theirs, and until they are all freed,
    /// creation on another runtime fails. Fails if `rt` is already retiring.
    pub fn selectRuntime(self: *Self, rt: ?*runtime_mod.Runtime) error{Retiring}!void {
        if (rt) |r| if (!r.tryRetainOwner()) return error.Retiring;
        self.mu.lock();
        const old = self.runtime;
        self.runtime = rt;
        self.mu.unlock();
        if (old) |o| o.releaseOwner();
    }

    /// Takes an owner reference to the selected runtime, or else the default
    /// one, for a new participant, and attaches the transport and discovery
    /// to it; null (with a diagnostic) when creation must fail.
    fn acquireRuntimeFor(self: *Self, discovery_ingress_limit: u32) ?*runtime_mod.Runtime {
        if (!self.lifetime.acquire()) return null;
        var transferred = false;
        defer if (!transferred) self.lifetime.release(self, destroy);
        self.mu.lock();
        const selected = self.runtime;
        const retained = if (selected) |rt| rt.tryRetainOwner() else false;
        self.mu.unlock();
        const rt = selected orelse if (comptime builtin.os.tag == .freestanding) {
            log_mod.dcps.warn("create_participant: freestanding requires an explicit runtime", .{});
            return null;
        } else default_registry.global.acquire() catch |err| {
            log_mod.dcps.warn("create_participant: no default runtime ({s})", .{@errorName(err)});
            return null;
        };
        if (selected != null and !retained) {
            log_mod.dcps.warn("create_participant: the selected runtime is retiring", .{});
            return null;
        }
        self.mu.lock();
        self.attachPlugins(rt, discovery_ingress_limit) catch {
            self.mu.unlock();
            rt.releaseOwner();
            return null;
        };
        self.attached_runtime = rt;
        self.attached_users += 1;
        self.mu.unlock();
        transferred = true;
        return rt;
    }

    /// Puts the transport and discovery on `rt`. With `mu` held.
    fn attachPlugins(self: *Self, rt: *runtime_mod.Runtime, discovery_ingress_limit: u32) !void {
        if (self.attached_users > 0 and self.attached_runtime != rt) {
            log_mod.dcps.warn("create_participant: the factory's participants run on another runtime", .{});
            return error.AttachedElsewhere;
        }
        self.transport.attachBackend(rt.backend) catch |err| {
            log_mod.dcps.warn("create_participant: the transport cannot run on this runtime ({s})", .{@errorName(err)});
            return err;
        };
        self.transport.attachRuntime(rt);
        self.discovery.setIngressPendingLimit(discovery_ingress_limit);
        self.discovery.attachRuntime(rt) catch |err| {
            log_mod.dcps.warn("create_participant: the discovery plugin cannot run on this runtime ({s})", .{@errorName(err)});
            return err;
        };
    }

    /// A participant from `acquireRuntimeFor` is freed.
    fn releaseRuntimeUse(self: *Self) void {
        self.mu.lock();
        self.attached_users -= 1;
        if (self.attached_users == 0) self.attached_runtime = null;
        self.mu.unlock();
        self.lifetime.release(self, destroy);
    }

    fn participantDestroyed(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.releaseRuntimeUse();
    }

    /// Frees `p`, made by this factory, and its use of the runtime.
    fn freeParticipant(_: *Self, p: *participant_mod.DomainParticipantImpl) void {
        p.deinit();
    }

    pub fn toDDSFactory(self: *Self) DDS.DomainParticipantFactory {
        return .{ .ptr = self, .vtable = &vtable };
    }

    // ── Vtable ────────────────────────────────────────────────────────────────

    const vtable = DDS.DomainParticipantFactory.Vtable{
        .create_participant = vtCreateParticipant,
        .delete_participant = vtDeleteParticipant,
        .lookup_participant = vtLookupParticipant,
        .set_default_participant_qos = vtSetDefaultDpQos,
        .get_default_participant_qos = vtGetDefaultDpQos,
        .set_qos = vtSetQos,
        .get_qos = vtGetQos,
        .delete_contained_entities = vtDeleteContained,
        .deinit = vtDeinit,
        .get_c_abi_handle = vtGetCAbiHandleFactory,
        .get_allocator = vtGetAllocatorFactory,
    };

    /// The application's factory (extensions.zig's `FactoryOwner`) holds one
    /// of these per participant and implements the operation itself.
    fn vtDeleteContained(_: *anyopaque) DDS.ReturnCode_t {
        return DDS.RETCODE_UNSUPPORTED;
    }

    fn vtGetCAbiHandleFactory(ctx: *anyopaque) *anyopaque {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.fac_c_abi.get(self.alloc, ctx, &vtable);
    }

    fn vtGetAllocatorFactory(ctx: *anyopaque) std.mem.Allocator {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.alloc;
    }

    fn vtCreateParticipant(
        ctx: *anyopaque,
        domain_id: DDS.DomainId_t,
        qos: *const DDS.DomainParticipantQos,
        a_listener: ?*const DDS.DomainParticipantListener,
        mask: DDS.StatusMask,
    ) DDS.DomainParticipant {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.createParticipantWithConfig(domain_id, qos, a_listener, mask, self.config);
    }

    pub fn createParticipantWithConfig(
        self: *Self,
        domain_id: DDS.DomainId_t,
        qos: *const DDS.DomainParticipantQos,
        a_listener: ?*const DDS.DomainParticipantListener,
        mask: DDS.StatusMask,
        config: config_mod.Config,
    ) DDS.DomainParticipant {
        const p = self.createParticipantWithConfigOwned(domain_id, qos, a_listener, mask, config, null) orelse
            return nil.nil_participant;
        return p.toDDSParticipant();
    }

    /// A participant runs SPDP peer discovery (with or without multicast), a
    /// broker client (participant_client.zig `unsupported`), or both. Static
    /// discovery, and none at all, still fail creation rather than silently
    /// running something else.
    fn discoverySupported(config: *const config_mod.Config) bool {
        const plan = config.resolveDiscovery() catch {
            log_mod.dcps.warn("create_participant: the discovery configuration is invalid", .{});
            return false;
        };
        if (plan.static or !(plan.peer_discovery or plan.broker)) {
            log_mod.dcps.warn(
                "create_participant: unsupported discovery (peer discovery {}, multicast {}, broker {}, static {}): only SPDP peer discovery and the broker are implemented",
                .{ plan.peer_discovery, plan.multicast, plan.broker, plan.static },
            );
            return false;
        }
        if (plan.broker) if (broker_client.unsupported(&config.discovery.broker)) |reason| {
            log_mod.dcps.warn("create_participant: unsupported broker configuration: {s}", .{reason});
            return false;
        };
        return true;
    }

    /// The finite startup wait (api.md "Startup default") when the broker
    /// runs with BROKER_REQUIRE_READY; null otherwise.
    fn startupWaitMs(config: *const config_mod.Config) ?u32 {
        const plan = config.resolveDiscovery() catch return null;
        if (!plan.broker or config.discovery.broker.startup != .require_ready) return null;
        const limits = config.discovery.broker.bootstrap.resolve() catch return null;
        return limits.startup_timeout_ms;
    }

    /// Whether `config`'s startup policy can run for a participant created
    /// enabled (`autoenable`) or not, logging why not: BROKER_REQUIRE_READY
    /// waits during creation, when no caller could enable the participant.
    /// The public factory asks before building a participant's stack.
    pub fn startupPolicyAllowed(config: *const config_mod.Config, autoenable: bool) bool {
        if (autoenable or startupWaitMs(config) == null) return true;
        log_mod.dcps.warn("create_participant: BROKER_REQUIRE_READY needs a participant the factory enables (ENTITY_FACTORY autoenable_created_entities); use BROKER_ALLOW_DEGRADED, enable it, then wait_discovery_ready", .{});
        return false;
    }

    pub fn createParticipantWithConfigOwned(
        self: *Self,
        domain_id: DDS.DomainId_t,
        qos: *const DDS.DomainParticipantQos,
        a_listener: ?*const DDS.DomainParticipantListener,
        mask: DDS.StatusMask,
        config: config_mod.Config,
        config_deinit_allocator: ?std.mem.Allocator,
    ) ?*participant_mod.DomainParticipantImpl {
        // `a_listener` is this operation's, installed or not: released on a
        // failure before `DomainParticipantImpl.init` takes it over.
        var listener_given = true;
        defer if (listener_given) listener_box_mod.releaseGivenPtr(a_listener);
        if (!self.lifetime.acquire()) return null;
        defer self.lifetime.release(self, destroy);
        if (!discoverySupported(&config)) return null;
        _ = config.xtypes.typeLookup() catch {
            log_mod.dcps.warn("create_participant: xtypes.type_lookup_enabled asks for the TypeLookup service, which this library is built without (-Dtype-lookup=false)", .{});
            return null;
        };
        _ = config.xtypes.dynamicData() catch {
            log_mod.dcps.warn("create_participant: xtypes.dynamic_data_filtering asks for dynamic data, which this library is built without (-Ddynamic-types=false)", .{});
            return null;
        };
        // Read once, so the participant is started exactly when it is enabled.
        const autoenable = self.autoenableCreated();
        if (!startupPolicyAllowed(&config, autoenable)) return null;
        const startup_wait_ms = startupWaitMs(&config);

        // Generate a GUID prefix (fails on freestanding if random strategy lacks entropy).
        const prefix = guid_gen.tryGenerate(self.guid_strategy) catch {
            log_mod.dcps.warn("create_participant: freestanding random GUID strategy requires configured hardware entropy", .{});
            return null;
        };
        const guid = participant_mod.Guid{
            .prefix = prefix,
            .entity_id = participant_mod.EntityIds.participant,
        };

        const rt = self.acquireRuntimeFor(config.discovery.ingress_pending_limit) orelse return null;

        listener_given = false;
        const p = participant_mod.DomainParticipantImpl.init(
            self.alloc,
            domain_id,
            guid,
            self.transport,
            self.discovery,
            self.security,
            config,
            qos.*,
            if (a_listener) |l| l.* else DDS.noop_DomainParticipantListener,
            mask,
            self.trace_sink,
            // Timed QoS runs on the runtime's clock.
            rt.clock,
        ) catch {
            self.releaseRuntimeUse();
            rt.releaseOwner();
            return null;
        };
        // Only actual reclamation releases this factory's participant pin.
        p.on_destroy = .{ .ctx = self, .run = participantDestroyed };
        p.attachRuntime(rt);
        p.registerBuiltinTypes() catch |err| {
            log_mod.dcps.warn("create_participant: registering the built-in types failed: {s}", .{@errorName(err)});
            p.deinit();
            return null;
        };
        // The participant's own TCP and shared-memory transports run on the
        // runtime too (hosted targets only).
        if (comptime builtin.os.tag != .freestanding) {
            if (p.owned_tcp_transport) |t| t.transport().attachBackend(rt.backend) catch |err| {
                log_mod.dcps.warn("create_participant: the TCP transport cannot run on this runtime ({s})", .{@errorName(err)});
                p.deinit();
                return null;
            };
            // So does its shared-memory transport, and its sweep. Without the
            // backend its inbox isn't read, and the participant runs without it.
            if (p.owned_shmem_transport) |s| {
                if (s.transport().attachBackend(rt.backend)) |_| {
                    s.transport().attachRuntime(rt);
                } else |err| {
                    log_mod.dcps.warn("create_participant: shared memory cannot run on this runtime ({s}); running without it", .{@errorName(err)});
                }
            }
        }
        // config_deinit_allocator is set AFTER participants.append so that p.deinit()
        // on any failure path below doesn't free config — the caller retains ownership
        // and handles cleanup on error.

        p.enabled.store(autoenable, .release);

        // Start discovery; if it fails we still own the participant and must clean up.
        // Deferred entirely when created disabled (ENTITY_FACTORY QoS) -- enable()
        // calls p.start() itself once the app is ready to go live (participant.zig's
        // vtEnable). Per spec, a participant's own enabled state comes from the
        // FACTORY's entity_factory QoS (self.factory_qos, set via
        // set_qos()/DomainParticipantFactory_get_instance()) -- mirroring how a
        // Publisher's enabled state comes from its owning participant's
        // entity_factory, not its own -- NOT from `qos.entity_factory`, which is
        // the QoS being applied to the new participant itself and has no
        // factory-level meaning here.
        if (autoenable) {
            p.start() catch {
                self.freeParticipant(p);
                return null;
            };
        }

        // BROKER_REQUIRE_READY: READY within the startup deadline, before
        // anyone can look the participant up, or no participant.
        if (startup_wait_ms) |ms| {
            const wait: DDS.Duration_t = .{ .sec = @intCast(ms / 1000), .nanosec = (ms % 1000) * std.time.ns_per_ms };
            const rc = p.waitDiscoveryReady(wait);
            if (rc != DDS.RETCODE_OK) {
                const status = p.discoveryStatus();
                log_mod.dcps.warn("create_participant: BROKER_REQUIRE_READY: the participant is not READY (phase {s}, failure {s}, wait returned {d}; startup deadline {d} ms)", .{
                    @tagName(status.phase), @tagName(status.failure), rc, ms,
                });
                self.freeParticipant(p);
                return null;
            }
        }

        self.mu.lock();
        if (self.lifetime.tearingDown()) {
            self.mu.unlock();
            p.deinit();
            return null;
        }
        self.participants.append(self.alloc, p) catch {
            self.mu.unlock();
            self.freeParticipant(p);
            return null;
        };
        self.mu.unlock();

        p.config_deinit_allocator = config_deinit_allocator;
        return p;
    }

    fn vtDeleteParticipant(ctx: *anyopaque, a_participant: DDS.DomainParticipant) DDS.ReturnCode_t {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.lifetime.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.lifetime.release(self, destroy);
        self.mu.lock();
        var found_idx: ?usize = null;
        var found_p: ?*participant_mod.DomainParticipantImpl = null;
        for (self.participants.items, 0..) |p, i| {
            if (p.toDDSParticipant().ptr == a_participant.ptr) {
                found_idx = i;
                found_p = p;
                break;
            }
        }
        self.mu.unlock();
        const p = found_p orelse return DDS.RETCODE_BAD_PARAMETER;
        // Spec §2.2.2.2.1.10: return PRECONDITION_NOT_MET if any entities remain.
        p.mu.lock();
        const has_children = p.publishers.items.len > 0 or
            p.subscribers.items.len > 0 or
            p.topics.items.len > 0 or
            p.cft_topics.items.len > 0;
        p.mu.unlock();
        if (has_children) return DDS.RETCODE_PRECONDITION_NOT_MET;
        self.mu.lock();
        _ = self.participants.swapRemove(found_idx.?);
        self.mu.unlock();
        self.freeParticipant(p);
        return DDS.RETCODE_OK;
    }

    fn vtLookupParticipant(ctx: *anyopaque, domain_id: DDS.DomainId_t) DDS.DomainParticipant {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        for (self.participants.items) |p| {
            if (p.domain_id == domain_id) return p.toDDSParticipant();
        }
        return nil.nil_participant;
    }

    fn vtSetDefaultDpQos(ctx: *anyopaque, qos: *const DDS.DomainParticipantQos) DDS.ReturnCode_t {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.default_dp_qos.set(self.alloc, qos) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtGetDefaultDpQos(ctx: *anyopaque, qos: *DDS.DomainParticipantQos) DDS.ReturnCode_t {
        const self: *Self = @ptrCast(@alignCast(ctx));
        qos.* = self.default_dp_qos.get(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtSetQos(ctx: *anyopaque, qos: *const DDS.DomainParticipantFactoryQos) DDS.ReturnCode_t {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        self.factory_qos = qos.*;
        return DDS.RETCODE_OK;
    }

    fn vtGetQos(ctx: *anyopaque, qos: *DDS.DomainParticipantFactoryQos) DDS.ReturnCode_t {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        qos.* = self.factory_qos;
        return DDS.RETCODE_OK;
    }

    /// Whether a participant created now starts enabled: the factory's
    /// ENTITY_FACTORY, read under `qos_mu`.
    fn autoenableCreated(self: *Self) bool {
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        return self.factory_qos.entity_factory.autoenable_created_entities;
    }

    fn vtDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deinit();
    }
};
