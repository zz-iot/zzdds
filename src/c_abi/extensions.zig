//! C ABI exports for generated zzdds extension interfaces.

const std = @import("std");
const builtin = @import("builtin");
const nil_allocator = if (builtin.os.tag == .freestanding) std.mem.Allocator.failing else std.heap.c_allocator;
const build_options = @import("build_options");

const DDS = @import("zzdds_generated").DDS;
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const execution_runtime_mod = @import("../dcps/execution_runtime.zig");
const ExecutionRuntimeImpl = execution_runtime_mod.ExecutionRuntimeImpl;
const core_runtime = @import("../runtime/core.zig");
const zidl_bindings = @import("zidl_bindings");
const c_abi_handle = @import("../util/c_abi_handle.zig");

const config_generated = @import("../config/generated.zig");
const config_mod = @import("../config/schema.zig");

// The handle-retire hook the generated C++ and Java bindings use
// (`--handle-retire-hook zzdds_handle_retire`, see zidl's
// docs/design/handle-lifetime.md): zzdds_handle_retire_observe/_unobserve.
// CachedCAbiHandle reports logical deletion before deferred native cleanup,
// retaining the box until native references drain. Bindings retire wrappers
// before delete returns, including cascading deletes (util/c_abi_handle.zig).
comptime {
    if (builtin.os.tag != .freestanding) {
        zidl_bindings.exportHandleRetireHook("zzdds_handle_retire");
        for (.{
            "zzdds_waitset_attach_condition_with_release",
            "zzdds_listener_invocation_failed",
            "zzdds_waitset_wait_leased",
            "zzdds_waitset_get_conditions_leased",
            "zzdds_waitset_result_length",
            "zzdds_waitset_result_release_ctx",
            "zzdds_waitset_result_condition",
            "zzdds_waitset_result_free",
            "zzdds_process_configure",
            "zzdds_process_configure_from_file",
            "DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory",
            "DDS_DomainParticipant_as_zzdds_DomainParticipant",
            "DDS_Topic_as_zzdds_Topic",
            "DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic",
            "DDS_DataWriter_as_zzdds_DataWriter",
            "DDS_DataReader_as_zzdds_DataReader",
            "DDS_Publisher_as_zzdds_Publisher",
            "DDS_Subscriber_as_zzdds_Subscriber",
            "DDS_Condition_as_DDS_GuardCondition",
            "DDS_Condition_as_DDS_StatusCondition",
            "DDS_Condition_as_DDS_ReadCondition",
            "DDS_ReadCondition_as_DDS_QueryCondition",
            "DDS_Entity_as_DDS_DomainParticipant",
            "DDS_Entity_as_DDS_Topic",
            "DDS_Entity_as_DDS_Publisher",
            "DDS_Entity_as_DDS_Subscriber",
            "DDS_Entity_as_DDS_DataWriter",
            "DDS_Entity_as_DDS_DataReader",
            "DDS_TopicDescription_as_DDS_Topic",
            "DDS_TopicDescription_as_DDS_ContentFilteredTopic",
            "DDS_TopicDescription_as_DDS_MultiTopic",
            "zzdds_cft_match_sample",
        }) |name| @export(&@field(@This(), name), .{ .name = name });
    }
}
const process_config = @import("../config/process.zig");
const log_mod = @import("../log.zig");
const listener_box_mod = @import("../util/listener_box.zig");
const DomainParticipantFactoryImpl = @import("../dcps/factory.zig").DomainParticipantFactoryImpl;
const participant_mod = @import("../dcps/participant.zig");
const discovery_status = @import("../broker/discovery_status.zig");
const DomainParticipantImpl = participant_mod.DomainParticipantImpl;
const PublisherImpl = @import("../dcps/publisher.zig").PublisherImpl;
const SubscriberImpl = @import("../dcps/subscriber.zig").SubscriberImpl;
const DataWriterImpl = @import("../dcps/writer.zig").DataWriterImpl;
const writer_mod = @import("../dcps/writer.zig");
const reader_mod = @import("../dcps/reader.zig");
const DataReaderImpl = reader_mod.DataReaderImpl;
const topic_mod = @import("../dcps/topic.zig");
const TopicImpl = topic_mod.TopicImpl;
const ContentFilteredTopicImpl = topic_mod.ContentFilteredTopicImpl;
const filter_mod = @import("../dcps/filter.zig");
const waitset_mod = @import("../dcps/waitset.zig");
const WaitSetImpl = waitset_mod.WaitSetImpl;
const GuardConditionImpl = waitset_mod.GuardConditionImpl;
const StatusConditionImpl = waitset_mod.StatusConditionImpl;
const ReadConditionImpl = waitset_mod.ReadConditionImpl;
const QueryConditionImpl = waitset_mod.QueryConditionImpl;
const Mutex = @import("../util/mutex.zig").Mutex;
const UdpTransport = @import("../transport/udp.zig").UdpTransport;
const SpdpSedpDiscovery = @import("../discovery/combined.zig").SpdpSedpDiscovery;
const noop_security = @import("../security/noop.zig").noop_security_plugins;
const history_mod = @import("../rtps/history.zig");
const time_mod = @import("../util/time.zig");
const nil = @import("../dcps/nil.zig");
const listener_lane = @import("../dcps/listener_lane.zig");
const debug_gpa = @import("../util/debug_gpa.zig");
const proto = @import("../protocol/interface.zig");

const FactoryOwner = struct {
    alloc: std.mem.Allocator,
    // The public owner, each independent stack, and in-flight factory calls.
    lifetime: @import("../util/entity_quiesce.zig").EntityQuiesce = .{},
    mu: Mutex = .{},
    stacks: std.ArrayListUnmanaged(*ParticipantStack) = .empty,
    default_dp_qos: DDS.DomainParticipantQos = .{},
    factory_qos: DDS.DomainParticipantFactoryQos = .{},
    /// What plain create_participant() uses; seeded from the process-wide
    /// config at construction (see createFactory), independently overridable
    /// per-factory via set_default_participant_config from there on.
    default_config: ZZDDS.DomainParticipantConfig = .{},
    // Zig treats error logs as test failures. Capture expected configuration
    // failures only for the factory under test.
    test_config_error: if (builtin.is_test) ?*?anyerror else void = if (builtin.is_test) null else {},

    /// One box for the whole object, shared across both interface views
    /// (ZZDDS.DomainParticipantFactory via `factory_vtable`,
    /// DDS.DomainParticipantFactory via `dds_factory_vtable`) — see `views`
    /// below and zidl/docs/design/binding-c-abi-identity.md.
    /// NOT the same object as `DomainParticipantFactoryImpl` (factory.zig) —
    /// see that struct's own doc comment; `FactoryOwner` is the real,
    /// app-visible factory identity, `DomainParticipantFactoryImpl` is an
    /// internal per-`ParticipantStack` delegate with its own, independent,
    /// single-view box.
    fac_c_abi: c_abi_handle.CachedCAbiHandle = .{},
    /// Allocates from `debug_gpa` and holds its leak check.
    on_debug_gpa: bool = false,
    /// The process-wide factory (`get_instance`). Only `delete_instance`
    /// deletes it: `destroy` refuses, and `release` and `deinit` do nothing.
    is_instance: bool = false,
    /// Participants `deleteContainedEntities` has taken out of `stacks` to
    /// check or delete them. Under `mu`. They still exist, so the strict
    /// `closeIfEmpty` counts them.
    stacks_taken: usize = 0,
    /// The runtime new participants run on (`set_default_runtime`), with
    /// the factory's owner reference to it; null follows the process
    /// default. Under `mu`.
    selected_runtime: ?*ExecutionRuntimeImpl = null,

    /// Closes the factory to new participants if it has none. The check and
    /// the close are one step under `mu`, so a `create_participant` on
    /// another thread either appended its participant first (and this
    /// refuses) or sees the factory closed and fails.
    fn closeIfEmpty(self: *@This()) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.stacks.items.len != 0 or self.stacks_taken != 0) return false;
        self.lifetime.close();
        return true;
    }

    /// The factory's `delete_contained_entities`: every participant and
    /// everything in it, or nothing while any of them has an outstanding
    /// loan. The participants are taken out while they are checked, so a
    /// concurrent `delete_participant` cannot free one mid-check, and put
    /// back if any refuses. `stacks_taken` keeps them counted for a
    /// concurrent strict `destroy`/`delete_instance` meanwhile.
    fn deleteContainedEntities(self: *@This()) DDS.ReturnCode_t {
        if (!self.lifetime.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.lifetime.release(self, destroy);
        self.mu.lock();
        var taken = self.stacks;
        self.stacks = .empty;
        self.stacks_taken += taken.items.len;
        self.mu.unlock();
        const rc = check: {
            for (taken.items) |stack| {
                const p: *DomainParticipantImpl = @ptrCast(@alignCast(stack.participant.ptr));
                const rc = p.checkDeleteContainedPrecondition();
                if (rc != DDS.RETCODE_OK) break :check rc;
            }
            break :check DDS.RETCODE_OK;
        };
        if (rc != DDS.RETCODE_OK) restore: {
            self.mu.lock();
            defer self.mu.unlock();
            // A `release` that began meanwhile deleted every participant it
            // found; these are deleted below, as it would have.
            if (self.lifetime.tearingDown()) break :restore;
            self.stacks_taken -= taken.items.len;
            taken.appendSlice(self.alloc, self.stacks.items) catch @panic("zzdds: out of memory restoring the factory's participants");
            self.stacks.deinit(self.alloc);
            self.stacks = taken;
            return rc;
        }
        for (taken.items) |stack| stack.deinit();
        self.mu.lock();
        self.stacks_taken -= taken.items.len;
        self.mu.unlock();
        taken.deinit(self.alloc);
        return rc;
    }

    fn deinit(self: *@This()) void {
        self.lifetime.close();
        self.fac_c_abi.retire();
        self.mu.lock();
        var stacks = self.stacks;
        self.stacks = .empty;
        self.mu.unlock();
        for (stacks.items) |stack| stack.deinit();
        stacks.deinit(self.alloc);
        self.mu.lock();
        const selected = self.selected_runtime;
        self.selected_runtime = null;
        self.mu.unlock();
        if (selected) |r| r.runtime().releaseOwner();
        self.lifetime.beginTeardown(self, destroy);
    }

    /// `set_default_runtime`: takes an owner reference to `rt` before
    /// publishing it, and releases the previous selection's after.
    fn selectRuntime(self: *@This(), rt: ?*ExecutionRuntimeImpl) DDS.ReturnCode_t {
        if (!self.lifetime.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.lifetime.release(self, destroy);
        return self.storeSelection(rt);
    }

    /// With the caller's `lifetime` reference. A factory whose deletion
    /// began meanwhile has already let go of its selection, so it takes no
    /// new one: `deinit` closes `lifetime` before clearing the selection
    /// under `mu`, where this checks.
    fn storeSelection(self: *@This(), rt: ?*ExecutionRuntimeImpl) DDS.ReturnCode_t {
        if (rt) |r| if (!r.runtime().tryRetainOwner()) return DDS.RETCODE_ALREADY_DELETED;
        self.mu.lock();
        if (self.lifetime.tearingDown()) {
            self.mu.unlock();
            if (rt) |r| r.runtime().releaseOwner();
            return DDS.RETCODE_ALREADY_DELETED;
        }
        const old = self.selected_runtime;
        self.selected_runtime = rt;
        self.mu.unlock();
        if (old) |o| o.runtime().releaseOwner();
        return DDS.RETCODE_OK;
    }

    /// A reference to the selected runtime for one creation: a concurrent
    /// `set_default_runtime` may drop the factory's own meanwhile. The
    /// factory's reference keeps it running until this one is taken.
    fn leaseSelectedRuntime(self: *@This()) ?*core_runtime.Runtime {
        self.mu.lock();
        defer self.mu.unlock();
        const r = self.selected_runtime orelse return null;
        r.runtime().retainOwner();
        return r.runtime();
    }

    fn configFailure(self: *FactoryOwner, comptime message: []const u8, err: anyerror) DDS.DomainParticipant {
        if (builtin.is_test) if (self.test_config_error) |out| {
            out.* = err;
            return nil.nil_participant;
        };
        std.log.err(message ++ ": {}", .{err});
        return nil.nil_participant;
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.fac_c_abi.free(self.alloc);
        self.default_dp_qos.deinit(self.alloc);
        self.default_config.deinit(self.alloc);
        const on_debug_gpa = self.on_debug_gpa;
        self.alloc.destroy(self);
        if (build_options.debug_allocator and on_debug_gpa) debug_gpa.release();
    }

    fn createParticipant(
        self: *@This(),
        domain_id: DDS.DomainId_t,
        qos: *const DDS.DomainParticipantQos,
        a_listener: ?*const DDS.DomainParticipantListener,
        mask: DDS.StatusMask,
        config: config_mod.Config,
        config_deinit_allocator: ?std.mem.Allocator,
    ) !DDS.DomainParticipant {
        // `a_listener` is this operation's, installed or not: released on a
        // failure before `createParticipantWithConfigOwned` takes it over.
        var listener_given = true;
        defer if (listener_given) listener_box_mod.releaseGivenPtr(a_listener);
        if (!self.lifetime.acquire()) return error.FactoryDeleted;
        defer self.lifetime.release(self, destroy);
        const lease = self.leaseSelectedRuntime();
        defer if (lease) |rt| rt.releaseOwner();

        // Clone QoS under the lock so the snapshot owns its heap memory and
        // is safe to use after the lock is released. Taken before the stack,
        // so a startup policy the factory QoS rules out builds nothing.
        self.mu.lock();
        var dp_qos_snap = self.default_dp_qos.clone(self.alloc) catch |e| {
            self.mu.unlock();
            return e;
        };
        const fac_qos_snap = self.factory_qos;
        self.mu.unlock();
        defer dp_qos_snap.deinit(self.alloc);
        if (!DomainParticipantFactoryImpl.startupPolicyAllowed(&config, fac_qos_snap.entity_factory.autoenable_created_entities))
            return error.ParticipantFailed;

        const stack = try ParticipantStack.init(self.alloc, domain_id, config);
        if (!self.lifetime.acquire()) {
            stack.deinit();
            return error.FactoryDeleted;
        }
        stack.owner = self;
        errdefer stack.deinit();
        // Held by the stack's factory from here, for its participant.
        if (lease) |rt| stack.factory.selectRuntime(rt) catch unreachable;

        if (stack.factory_handle.vtable.set_default_participant_qos(stack.factory_handle.ptr, &dp_qos_snap) != DDS.RETCODE_OK)
            std.log.warn("createParticipant: failed to propagate default_dp_qos to inner factory; PARTICIPANT_QOS_DEFAULT will use defaults", .{});
        if (stack.factory_handle.vtable.set_qos(stack.factory_handle.ptr, &fac_qos_snap) != DDS.RETCODE_OK)
            std.log.warn("createParticipant: failed to propagate factory_qos to inner factory", .{});

        // Always use createParticipantWithConfigOwned so the `config` param is
        // honoured regardless of whether ownership is being transferred.  Pass
        // null for the allocator here; ownership is assigned after stacks.append
        // so that p.deinit() on any failure path doesn't free the config (the
        // caller's catch block in factoryCreateParticipantEx is the sole cleanup
        // site).
        listener_given = false;
        const p = stack.factory.createParticipantWithConfigOwned(domain_id, qos, a_listener, mask, config, null) orelse
            return error.ParticipantFailed;

        self.mu.lock();
        defer self.mu.unlock();
        stack.domain_id = domain_id;
        stack.participant = p.toDDSParticipant();
        if (self.lifetime.tearingDown()) return error.FactoryDeleted;
        try self.stacks.append(self.alloc, stack);
        // config_deinit_allocator is written here under FactoryOwner.mu.
        // DomainParticipantImpl.deinit reads it without holding FactoryOwner.mu,
        // so this field must never be mutated outside a FactoryOwner.mu critical section.
        if (config_deinit_allocator) |cfg_alloc| p.config_deinit_allocator = cfg_alloc;
        return stack.participant;
    }

    fn deleteParticipant(self: *@This(), participant: DDS.DomainParticipant) DDS.ReturnCode_t {
        if (!self.lifetime.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.lifetime.release(self, destroy);
        if (nil.isNil(participant)) return DDS.RETCODE_BAD_PARAMETER;
        // Find the stack without removing it yet. Calling the inner factory
        // vtable inside FactoryOwner.mu would invert lock order (FactoryOwner.mu
        // → inner factory mu), risking deadlock if a listener re-enters here.
        self.mu.lock();
        var found: ?*ParticipantStack = null;
        for (self.stacks.items) |stack| {
            if (stack.participant.ptr == participant.ptr) {
                found = stack;
                break;
            }
        }
        self.mu.unlock();
        const stack = found orelse return DDS.RETCODE_BAD_PARAMETER;
        // Call into the inner factory outside any lock. PRECONDITION_NOT_MET
        // means the participant still has live entities — do NOT destroy the stack.
        const rc = stack.factory_handle.vtable.delete_participant(stack.factory_handle.ptr, participant);
        if (rc != DDS.RETCODE_OK) return rc;
        // A handle-retirement callback may have destroyed the outer factory
        // during the inner deletion. Its detached list then owns cleanup.
        self.mu.lock();
        const removed = removed: {
            for (self.stacks.items, 0..) |s, i| {
                if (s == stack) {
                    _ = self.stacks.swapRemove(i);
                    break :removed true;
                }
            }
            break :removed false;
        };
        self.mu.unlock();
        if (removed) stack.deinit();
        return DDS.RETCODE_OK;
    }

    fn lookupParticipant(self: *@This(), domain_id: DDS.DomainId_t) DDS.DomainParticipant {
        // Use the stored domain_id and participant handle to avoid calling the
        // inner factory vtable under self.mu (which would invert lock order).
        self.mu.lock();
        defer self.mu.unlock();
        for (self.stacks.items) |stack| {
            if (stack.domain_id == domain_id) return stack.participant;
        }
        return nil.nil_participant;
    }
};

const ParticipantStack = struct {
    alloc: std.mem.Allocator,
    owner: ?*FactoryOwner = null,
    factory: *DomainParticipantFactoryImpl,
    discovery: *SpdpSedpDiscovery,
    udp: *UdpTransport,
    factory_handle: DDS.DomainParticipantFactory,
    // The single participant created through this stack, and its domain id.
    // Stored so deleteParticipant and lookupParticipant can identify the stack
    // without calling the inner factory vtable while holding FactoryOwner.mu
    // (which would invert lock order: FactoryOwner.mu → inner factory mu).
    domain_id: DDS.DomainId_t = 0,
    participant: DDS.DomainParticipant = nil.nil_participant,

    fn deinit(self: *@This()) void {
        // Completion may follow a listener, ingress turn or announcement.
        // The factory's final hook owns this stack from here on.
        self.factory.deinit();
    }

    fn destroy(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const owner = self.owner;
        self.discovery.deinit();
        self.udp.deinit();
        self.alloc.destroy(self);
        if (owner) |o| o.lifetime.release(o, FactoryOwner.destroy);
    }

    fn init(alloc: std.mem.Allocator, domain_id: DDS.DomainId_t, config: config_mod.Config) !*@This() {
        const stack = try alloc.create(@This());
        errdefer alloc.destroy(stack);

        const udp = try UdpTransport.init(alloc, config.transport.udp, domain_id, null);
        errdefer udp.deinit();

        const discovery = try SpdpSedpDiscovery.init(
            alloc,
            udp.transport(),
            domain_id,
            config.participant.announcement_period_ms,
        );
        errdefer discovery.deinit();
        discovery.setInitialBurst(
            config.participant.initial_burst_extra_count,
            config.participant.initial_burst_period_ms,
        );
        discovery.setUnicastReplyOnDiscovery(config.participant.unicast_reply_on_discovery);

        const factory = try DomainParticipantFactoryImpl.init(
            alloc,
            udp.transport(),
            discovery.toDiscovery(),
            noop_security,
            config.participant.guid_strategy,
            .{},
        );
        errdefer factory.deinit();

        stack.* = .{
            .alloc = alloc,
            .factory = factory,
            .discovery = discovery,
            .udp = udp,
            .factory_handle = factory.toDDSFactory(),
        };
        factory.on_destroy = .{ .ctx = stack, .run = destroy };
        return stack;
    }
};

pub const factory_vtable = ZZDDS.DomainParticipantFactory.Vtable{
    .destroy = factoryDestroy,
    .release = factoryRelease,
    .create_participant_ex = factoryCreateParticipantEx,
    .set_default_participant_config = factorySetDefaultParticipantConfig,
    .get_default_participant_config = factoryGetDefaultParticipantConfig,
    .set_default_runtime = factorySetDefaultRuntime,
    .get_default_runtime = factoryGetDefaultRuntime,
    .deinit = factoryDeinit,
    .get_c_abi_handle = factoryGetCAbiHandleZzdds,
    .get_allocator = factoryGetAllocator,
    .as_DomainParticipantFactory = factoryAsDdsFactory,
};

fn factorySetDefaultRuntime(ctx: *anyopaque, rt: ZZDDS.ExecutionRuntime) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    if (rt.ptr == nil.NIL_PTR) return owner.selectRuntime(null);
    if (rt.vtable != &ExecutionRuntimeImpl.vtable) return DDS.RETCODE_BAD_PARAMETER;
    return owner.selectRuntime(@ptrCast(@alignCast(rt.ptr)));
}

/// Borrowed: valid while the factory selects it.
fn factoryGetDefaultRuntime(ctx: *anyopaque) ZZDDS.ExecutionRuntime {
    if (ctx == nil.NIL_PTR) return execution_runtime_mod.nil_execution_runtime;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    owner.mu.lock();
    defer owner.mu.unlock();
    const r = owner.selected_runtime orelse return execution_runtime_mod.nil_execution_runtime;
    return r.toExecutionRuntime();
}

fn factoryGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    return owner.alloc;
}

fn factoryAsDdsFactory(ctx: *anyopaque) DDS.DomainParticipantFactory {
    return .{ .ptr = ctx, .vtable = &dds_factory_vtable };
}

/// One `CAbiViews` value for the whole `FactoryOwner` object, covering both
/// interface views it presents (DomainParticipantFactory, ZZDDS.
/// DomainParticipantFactory) — see `GuardConditionImpl.views`'s
/// identical-shape doc comment.
pub const factory_views = ZZDDS.DomainParticipantFactory.CAbiViews{
    .base = .{ .flat_vtable = &dds_factory_vtable },
    .flat_vtable = &factory_vtable,
};

// Nil ZZDDS.* views (ptr == nil.NIL_PTR, but still the real vtable — see
// DDS_..._as_zzdds_... below) need their own dedicated cache, same reasoning
// as nil.zig's own nil-entity singletons: there's no real impl object to hang
// a cache field off of, and std.heap.c_allocator is the fixed default.
var nil_zzdds_fac_c_abi: c_abi_handle.CachedCAbiHandle = .{};

fn factoryGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_fac_c_abi.get(nil_allocator, ctx, &factory_vtable);
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    return owner.fac_c_abi.get(owner.alloc, ctx, &factory_views);
}

const dds_factory_vtable = DDS.DomainParticipantFactory.Vtable{
    .create_participant = factoryCreateParticipant,
    .delete_participant = factoryDeleteParticipant,
    .lookup_participant = factoryLookupParticipant,
    .set_default_participant_qos = factorySetDefaultParticipantQos,
    .get_default_participant_qos = factoryGetDefaultParticipantQos,
    .set_qos = factorySetQos,
    .get_qos = factoryGetQos,
    .delete_contained_entities = factoryDeleteContained,
    .deinit = factoryDeinit,
    .get_c_abi_handle = factoryGetCAbiHandleDds,
    .get_allocator = factoryGetAllocator,
};

// Same reasoning as nil_zzdds_fac_c_abi above, for the DDS.* view.
var nil_dds_fac_c_abi: c_abi_handle.CachedCAbiHandle = .{};

fn factoryGetCAbiHandleDds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_dds_fac_c_abi.get(nil_allocator, ctx, &dds_factory_vtable);
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    return owner.fac_c_abi.get(owner.alloc, ctx, &factory_views);
}

pub const participant_vtable = ZZDDS.DomainParticipant.Vtable{
    .register_type_support = participantRegisterTypeSupport,
    .get_rtps_guid = participantGetRtpsGuid,
    .wait_discovery_ready = participantWaitDiscoveryReady,
    .get_discovery_status = participantGetDiscoveryStatus,
    .set_discovery_listener = participantSetDiscoveryListener,
    .get_discovery_listener = participantGetDiscoveryListener,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = participantGetCAbiHandleZzdds,
    .get_allocator = participantGetAllocator,
    .as_DomainParticipant = participantAsDds,
};

fn participantGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn writeGuid(out: *ZZDDS.RtpsGuid, guid: proto.Guid) void {
    @memcpy(&out.value, std.mem.asBytes(&guid));
}

fn participantGetRtpsGuid(ctx: *anyopaque, out: *ZZDDS.RtpsGuid) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    writeGuid(out, impl.guid);
    return DDS.RETCODE_OK;
}

fn participantWaitDiscoveryReady(ctx: *anyopaque, max_wait: *const DDS.Duration_t) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    return impl.waitDiscoveryReady(max_wait.*);
}

fn participantGetDiscoveryStatus(ctx: *anyopaque, out: *ZZDDS.DiscoveryStatus) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    out.* = discovery_status.toIdl(impl.discoveryStatus());
    return DDS.RETCODE_OK;
}

fn participantSetDiscoveryListener(ctx: *anyopaque, a_listener: ?*const ZZDDS.DiscoveryStatusListener) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    return impl.setDiscoveryListener(if (a_listener) |l| l.* else ZZDDS.noop_DiscoveryStatusListener);
}

fn participantGetDiscoveryListener(ctx: *anyopaque) ZZDDS.DiscoveryStatusListener {
    if (ctx == nil.NIL_PTR) return ZZDDS.noop_DiscoveryStatusListener;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    return impl.discoveryListener();
}

fn participantAsDds(ctx: *anyopaque) DDS.DomainParticipant {
    if (ctx == nil.NIL_PTR) return nil.nil_participant;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSParticipant();
}

var nil_zzdds_participant_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_participant_views = ZZDDS.DomainParticipant.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_entity.vtable },
        .flat_vtable = nil.nil_participant.vtable,
    },
    .flat_vtable = &participant_vtable,
};

fn participantGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_participant_c_abi.get(nil_allocator, ctx, &nil_zzdds_participant_views);
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &DomainParticipantImpl.views);
}

pub const topic_vtable = ZZDDS.Topic.Vtable{
    .as_topic_description = topicAsTopicDescription,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = topicGetCAbiHandleZzdds,
    .get_allocator = topicGetAllocator,
    .as_Topic = topicAsDds,
};

fn topicGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *TopicImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn topicAsDds(ctx: *anyopaque) DDS.Topic {
    if (ctx == nil.NIL_PTR) return nil.nil_topic;
    const impl: *TopicImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSTopic();
}

var nil_zzdds_topic_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_topic_views = ZZDDS.Topic.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_entity.vtable },
        .flat_vtable = nil.nil_topic.vtable,
    },
    .flat_vtable = &topic_vtable,
};

fn topicGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_topic_c_abi.get(nil_allocator, ctx, &nil_zzdds_topic_views);
    const impl: *TopicImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &TopicImpl.views);
}

pub const writer_vtable = ZZDDS.DataWriter.Vtable{
    .set_listener_ex = writerSetListenerEx,
    .get_rtps_guid = writerGetRtpsGuid,
    .get_matched_subscription_rtps_guid = writerGetMatchedSubscriptionRtpsGuid,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = writerGetCAbiHandleZzdds,
    .get_allocator = writerGetAllocator,
    .as_DataWriter = writerAsDds,
};

fn writerGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *DataWriterImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn writerGetRtpsGuid(ctx: *anyopaque, out: *ZZDDS.RtpsGuid) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const writer: *DataWriterImpl = @ptrCast(@alignCast(ctx));
    if (writer.deleted()) return DDS.RETCODE_ALREADY_DELETED;
    writeGuid(out, writer.guid);
    return DDS.RETCODE_OK;
}

fn writerGetMatchedSubscriptionRtpsGuid(
    ctx: *anyopaque,
    subscription_handle: DDS.InstanceHandle_t,
    out: *ZZDDS.RtpsGuid,
) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR or subscription_handle == DDS.HANDLE_NIL)
        return DDS.RETCODE_BAD_PARAMETER;
    const writer: *DataWriterImpl = @ptrCast(@alignCast(ctx));
    if (writer.deleted()) return DDS.RETCODE_ALREADY_DELETED;
    const guid = writer.matchedSubscriptionGuid(subscription_handle) orelse return DDS.RETCODE_NO_DATA;
    writeGuid(out, guid);
    return DDS.RETCODE_OK;
}

fn writerAsDds(ctx: *anyopaque) DDS.DataWriter {
    if (ctx == nil.NIL_PTR) return nil.nil_datawriter;
    const impl: *DataWriterImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSDataWriter();
}

var nil_zzdds_dw_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_dw_views = ZZDDS.DataWriter.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_entity.vtable },
        .flat_vtable = nil.nil_datawriter.vtable,
    },
    .flat_vtable = &writer_vtable,
};

fn writerGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_dw_c_abi.get(nil_allocator, ctx, &nil_zzdds_dw_views);
    const impl: *DataWriterImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &DataWriterImpl.views);
}

pub const publisher_vtable = ZZDDS.Publisher.Vtable{
    .create_datawriter_ex = publisherCreateDataWriterEx,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = publisherGetCAbiHandleZzdds,
    .get_allocator = publisherGetAllocator,
    .as_Publisher = publisherAsDds,
};

fn publisherCreateDataWriterEx(
    ctx: *anyopaque,
    a_topic: DDS.Topic,
    qos: *const DDS.DataWriterQos,
    a_listener: ?*const ZZDDS.DataWriterListenerEx,
    mask: DDS.StatusMask,
) DDS.DataWriter {
    if (ctx == nil.NIL_PTR) {
        listener_box_mod.releaseGivenPtr(a_listener);
        return nil.nil_datawriter;
    }
    const impl: *PublisherImpl = @ptrCast(@alignCast(ctx));
    return impl.createDataWriter(a_topic, qos, if (a_listener) |l| l.* else ZZDDS.noop_DataWriterListenerEx, mask);
}

fn publisherGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *PublisherImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn publisherAsDds(ctx: *anyopaque) DDS.Publisher {
    if (ctx == nil.NIL_PTR) return nil.nil_publisher;
    const impl: *PublisherImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSPublisher();
}

var nil_zzdds_pub_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_pub_views = ZZDDS.Publisher.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_entity.vtable },
        .flat_vtable = nil.nil_publisher.vtable,
    },
    .flat_vtable = &publisher_vtable,
};

fn publisherGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_pub_c_abi.get(nil_allocator, ctx, &nil_zzdds_pub_views);
    const impl: *PublisherImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &PublisherImpl.views);
}

pub const cft_vtable = ZZDDS.ContentFilteredTopic.Vtable{
    .set_filter_expression = cftSetFilterExpression,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = cftGetCAbiHandleZzdds,
    .get_allocator = cftGetAllocator,
    .as_ContentFilteredTopic = cftAsDds,
};

fn cftSetFilterExpression(
    ctx: *anyopaque,
    filter_expression: [*:0]const u8,
    expression_parameters: ?*const DDS.StringSeq,
) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(ctx));
    return impl.setFilterExpression(std.mem.span(filter_expression), expression_parameters);
}

fn cftGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn cftAsDds(ctx: *anyopaque) DDS.ContentFilteredTopic {
    if (ctx == nil.NIL_PTR) return nil.nil_cft;
    const impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSContentFilteredTopic();
}

var nil_zzdds_cft_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_cft_views = ZZDDS.ContentFilteredTopic.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_topic_description.vtable },
        .flat_vtable = nil.nil_cft.vtable,
    },
    .flat_vtable = &cft_vtable,
};

fn cftGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_cft_c_abi.get(nil_allocator, ctx, &nil_zzdds_cft_views);
    const impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &ContentFilteredTopicImpl.views);
}

pub const subscriber_vtable = ZZDDS.Subscriber.Vtable{
    .create_datareader_ex = subscriberCreateDataReaderEx,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = subscriberGetCAbiHandleZzdds,
    .get_allocator = subscriberGetAllocator,
    .as_Subscriber = subscriberAsDds,
};

fn subscriberCreateDataReaderEx(
    ctx: *anyopaque,
    a_topic: DDS.TopicDescription,
    qos: *const DDS.DataReaderQos,
    a_listener: ?*const ZZDDS.DataReaderListenerEx,
    mask: DDS.StatusMask,
) DDS.DataReader {
    if (ctx == nil.NIL_PTR) {
        listener_box_mod.releaseGivenPtr(a_listener);
        return nil.nil_datareader;
    }
    const impl: *SubscriberImpl = @ptrCast(@alignCast(ctx));
    return impl.createDataReader(a_topic, qos, if (a_listener) |l| l.* else ZZDDS.noop_DataReaderListenerEx, mask);
}

fn subscriberGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *SubscriberImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn subscriberAsDds(ctx: *anyopaque) DDS.Subscriber {
    if (ctx == nil.NIL_PTR) return nil.nil_subscriber;
    const impl: *SubscriberImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSSubscriber();
}

var nil_zzdds_sub_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_sub_views = ZZDDS.Subscriber.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_entity.vtable },
        .flat_vtable = nil.nil_subscriber.vtable,
    },
    .flat_vtable = &subscriber_vtable,
};

fn subscriberGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_sub_c_abi.get(nil_allocator, ctx, &nil_zzdds_sub_views);
    const impl: *SubscriberImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &SubscriberImpl.views);
}

pub const reader_vtable = ZZDDS.DataReader.Vtable{
    .set_listener_ex = readerSetListenerEx,
    .get_rtps_guid = readerGetRtpsGuid,
    .get_matched_publication_rtps_guid = readerGetMatchedPublicationRtpsGuid,
    .take_serialized = readerTakeSerialized,
    .take_next_instance_serialized = readerTakeNextInstanceSerialized,
    .deinit = borrowedDeinit,
    .get_c_abi_handle = readerGetCAbiHandleZzdds,
    .get_allocator = readerGetAllocator,
    .as_DataReader = readerAsDds,
};

fn readerGetAllocator(ctx: *anyopaque) std.mem.Allocator {
    if (ctx == nil.NIL_PTR) return nil_allocator;
    const impl: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    return impl.alloc;
}

fn readerGetRtpsGuid(ctx: *anyopaque, out: *ZZDDS.RtpsGuid) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const reader: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    if (reader.deleted()) return DDS.RETCODE_ALREADY_DELETED;
    writeGuid(out, reader.guid);
    return DDS.RETCODE_OK;
}

fn readerGetMatchedPublicationRtpsGuid(
    ctx: *anyopaque,
    publication_handle: DDS.InstanceHandle_t,
    out: *ZZDDS.RtpsGuid,
) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR or publication_handle == DDS.HANDLE_NIL)
        return DDS.RETCODE_BAD_PARAMETER;
    const reader: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    if (reader.deleted()) return DDS.RETCODE_ALREADY_DELETED;
    const guid = reader.resolvePublicationGuid(publication_handle) orelse return DDS.RETCODE_NO_DATA;
    writeGuid(out, guid);
    return DDS.RETCODE_OK;
}

fn readerAsDds(ctx: *anyopaque) DDS.DataReader {
    if (ctx == nil.NIL_PTR) return nil.nil_datareader;
    const impl: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    return impl.toDDSDataReader();
}

var nil_zzdds_dr_c_abi: c_abi_handle.CachedCAbiHandle = .{};
const nil_zzdds_dr_views = ZZDDS.DataReader.CAbiViews{
    .base = .{
        .base = .{ .flat_vtable = nil.nil_entity.vtable },
        .flat_vtable = nil.nil_datareader.vtable,
    },
    .flat_vtable = &reader_vtable,
};

fn readerGetCAbiHandleZzdds(ctx: *anyopaque) *anyopaque {
    if (ctx == nil.NIL_PTR) return nil_zzdds_dr_c_abi.get(nil_allocator, ctx, &nil_zzdds_dr_views);
    const impl: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    return impl.c_abi.get(impl.alloc, ctx, &DataReaderImpl.views);
}

// The generated C API of dcps.idl and zzdds.idl: zidl writes the functions,
// and each module's exportCAbi exports them with what only zzdds knows. Only
// a build generating the C ABI has them.
comptime {
    if (@hasDecl(DDS, "exportCAbi")) {
        DDS.exportCAbi(CAbiProvider);
        ZZDDS.exportCAbi(CAbiProvider);
        // zzdds_c.h's external-loop calls, which take generated C types.
        @export(&zzdds_ExecutionRuntime_attach_external_loop, .{ .name = "zzdds_ExecutionRuntime_attach_external_loop" });
        @export(&zzdds_ExecutionRuntime_service, .{ .name = "zzdds_ExecutionRuntime_service" });
        @export(&zzdds_ExecutionRuntime_prepare_wait, .{ .name = "zzdds_ExecutionRuntime_prepare_wait" });
        @export(&zzdds_ExecutionRuntime_now, .{ .name = "zzdds_ExecutionRuntime_now" });
        @export(&zzdds_ExecutionRuntime_clock_changed, .{ .name = "zzdds_ExecutionRuntime_clock_changed" });
    }
}

/// The nil module, as `nil` is the provider's function in CAbiProvider.
const nils = nil;

pub const CAbiProvider = struct {
    /// What a NULL handle stands for at the C ABI, and what goes out as
    /// NULL: each interface's nil, whose `.ptr` is `NIL_PTR`. The zzdds
    /// extension interfaces' own vtables answer for `NIL_PTR` themselves.
    pub fn nil(comptime I: type) I {
        return switch (I) {
            DDS.Entity => nils.nil_entity,
            DDS.DomainParticipantFactory => nils.nil_factory,
            DDS.DomainParticipant => nils.nil_participant,
            DDS.TopicDescription => nils.nil_topic_description,
            DDS.Topic => nils.nil_topic,
            DDS.ContentFilteredTopic => nils.nil_cft,
            DDS.MultiTopic => nils.nil_multitopic,
            DDS.Publisher => nils.nil_publisher,
            DDS.Subscriber => nils.nil_subscriber,
            DDS.DataWriter => nils.nil_datawriter,
            DDS.DataReader => nils.nil_datareader,
            DDS.Condition => nils.nil_condition,
            DDS.WaitSet => nils.nil_waitset,
            DDS.GuardCondition => nils.nil_guardcondition,
            DDS.StatusCondition => nils.nil_status_condition,
            DDS.ReadCondition => nils.nil_readcondition,
            DDS.QueryCondition => nils.nil_querycondition,
            ZZDDS.DomainParticipantFactory => .{ .ptr = nils.NIL_PTR, .vtable = &factory_vtable },
            ZZDDS.DomainParticipant => .{ .ptr = nils.NIL_PTR, .vtable = &participant_vtable },
            ZZDDS.Topic => .{ .ptr = nils.NIL_PTR, .vtable = &topic_vtable },
            ZZDDS.ContentFilteredTopic => .{ .ptr = nils.NIL_PTR, .vtable = &cft_vtable },
            ZZDDS.Publisher => .{ .ptr = nils.NIL_PTR, .vtable = &publisher_vtable },
            ZZDDS.Subscriber => .{ .ptr = nils.NIL_PTR, .vtable = &subscriber_vtable },
            ZZDDS.DataWriter => .{ .ptr = nils.NIL_PTR, .vtable = &writer_vtable },
            ZZDDS.DataReader => .{ .ptr = nils.NIL_PTR, .vtable = &reader_vtable },
            ZZDDS.ExecutionRuntime => execution_runtime_mod.nil_execution_runtime,
            else => @compileError("zzdds has no nil " ++ @typeName(I)),
        };
    }

    /// dcps.idl's @constructor operations: zidl generates DDS_WaitSet_create,
    /// DDS_GuardCondition_create and their _with_allocator forms around
    /// these, and every binding's constructor calls them.
    pub fn constructors(comptime I: type) type {
        return switch (I) {
            DDS.WaitSet => struct {
                pub fn create(alloc: std.mem.Allocator) !DDS.WaitSet {
                    return waitSetCtor(alloc);
                }
            },
            DDS.GuardCondition => struct {
                pub fn create(alloc: std.mem.Allocator) !DDS.GuardCondition {
                    return guardConditionCtor(alloc);
                }
            },
            ZZDDS.DomainParticipantFactory => struct {
                /// The generated function passes libc's allocator when the
                /// caller gave none; that is zzdds's default, so the factory
                /// gets zzdds's own (see `createFactoryWith`).
                pub fn create(alloc: std.mem.Allocator) !ZZDDS.DomainParticipantFactory {
                    const default = alloc.vtable == std.heap.c_allocator.vtable;
                    return createFactoryWith(if (default) null else alloc);
                }
            },
            ZZDDS.ExecutionRuntime => struct {
                /// Nil (error.BadParameter) for an invalid config.
                pub fn create(alloc: std.mem.Allocator, config: *const ZZDDS.RuntimeConfig) !ZZDDS.ExecutionRuntime {
                    const rt = try ExecutionRuntimeImpl.create(alloc, config);
                    return rt.toExecutionRuntime();
                }
            },
            else => @compileError("zzdds has no constructors for " ++ @typeName(I)),
        };
    }

    /// dcps.idl's @static operations.
    pub fn statics(comptime I: type) type {
        return switch (I) {
            DDS.DomainParticipantFactory => struct {
                pub fn get_instance() DDS.DomainParticipantFactory {
                    return getInstance();
                }
                pub fn delete_instance() DDS.ReturnCode_t {
                    return deleteInstance();
                }
            },
            else => @compileError("zzdds has no statics for " ++ @typeName(I)),
        };
    }
};

// ── The process-wide factory ─────────────────────────────────────────────────

var instance: ?*FactoryOwner = null;
var instance_mu: Mutex = .{};

/// `DomainParticipantFactory::get_instance()`: the process-wide factory,
/// created on first use with zzdds's default allocator and the process
/// configuration (so `zzdds_process_configure` must come first), and the
/// same one for every caller until `delete_instance()`. Its DDS view; nil
/// when it cannot be created.
fn getInstance() DDS.DomainParticipantFactory {
    instance_mu.lock();
    defer instance_mu.unlock();
    const owner = instance orelse blk: {
        const f = createFactoryWith(null) catch |err| {
            std.log.err("DDS_DomainParticipantFactory_get_instance: {}", .{err});
            return nil.nil_factory;
        };
        const owner: *FactoryOwner = @ptrCast(@alignCast(f.ptr));
        owner.is_instance = true;
        instance = owner;
        break :blk owner;
    };
    return .{ .ptr = owner, .vtable = &dds_factory_vtable };
}

/// `DomainParticipantFactory::delete_instance()`: deletes the process-wide
/// factory, or returns PRECONDITION_NOT_MET while it has participants; OK
/// when there is none. Deleting it retires its handle, so the bindings'
/// references to it return ALREADY_DELETED, and the next `get_instance()`
/// creates a new one.
fn deleteInstance() DDS.ReturnCode_t {
    instance_mu.lock();
    defer instance_mu.unlock();
    const owner = instance orelse return DDS.RETCODE_OK;
    if (!owner.closeIfEmpty()) return DDS.RETCODE_PRECONDITION_NOT_MET;
    instance = null;
    owner.deinit();
    return DDS.RETCODE_OK;
}

fn waitSetCtor(alloc: std.mem.Allocator) !DDS.WaitSet {
    const ws = try WaitSetImpl.init(alloc);
    return ws.toDDSWaitSet();
}

fn guardConditionCtor(alloc: std.mem.Allocator) !DDS.GuardCondition {
    const gc = try GuardConditionImpl.init(alloc);
    return gc.toDDSGuardCondition();
}

/// Same as the generated `attach_condition`, except `release_fn` (if
/// non-null) fires exactly once when this specific attachment ends —
/// however it ends: an explicit `detach_condition()`, `waitset` being
/// destroyed while `condition` is still attached, or `condition` being
/// destroyed while still attached to `waitset`. No IDL op exists for this
/// (same reason `WaitSet`/`GuardCondition` needed hand-written
/// create/destroy bootstrap above) — the equivalent of `release_listener_data`
/// for a condition attachment, which no C-ABI-visible hook existed for
/// before this: a binding wrapping an attached condition in something with
/// its own lifetime tracking (e.g. a `std::shared_ptr`) previously had no
/// way to learn "this condition just got detached/destroyed" — see
/// zidl/docs/design/binding-c-abi-identity.md.
///
/// `release_ctx`/`release_fn` are ignored (as if this were a plain
/// `attach_condition()` call) if `condition` is already attached to
/// `waitset` — see `WaitSetImpl.attachConditionWithRelease`'s own doc
/// comment for why a second registration is never silently swapped in.
///
/// `out_accepted`, if non-null, is set to whether this call's own
/// `release_ctx`/`release_fn` was actually stored (`true`) or discarded as a
/// duplicate (`false`) — see `WaitSetImpl.attachConditionWithRelease`'s own
/// doc comment for why a caller with its own side bookkeeping (a JNI global
/// ref, a C++ `shared_ptr` keepalive, ...) needs this instead of maintaining
/// a separate, inherently racy "is this already attached" cache of its own.
pub fn zzdds_waitset_attach_condition_with_release(
    waitset: ?*anyopaque,
    condition: ?*anyopaque,
    release_ctx: ?*anyopaque,
    release_fn: ?*const fn (?*anyopaque) callconv(.c) void,
    out_accepted: ?*bool,
) callconv(.c) DDS.ReturnCode_t {
    // NULL is nil, as for the generated DDS_WaitSet_attach_condition.
    const w = if (waitset) |h| zidl_bindings.unboxAs(DDS.WaitSet, h) else nil.nil_waitset;
    if (w.ptr == nil.NIL_PTR) return DDS.RETCODE_ERROR;
    const c = if (condition) |h| zidl_bindings.unboxAsView(DDS.Condition, h) else nil.nil_condition;
    const impl: *WaitSetImpl = @ptrCast(@alignCast(w.ptr));
    return impl.attachConditionWithRelease(c, release_ctx, release_fn, out_accepted);
}

/// For a binding's generated listener bridge: the listener call running on
/// this thread failed (1: it threw; 2: its arguments could not be built).
/// See zzdds_c.h.
pub fn zzdds_listener_invocation_failed(reason: c_int) callconv(.c) bool {
    const why: listener_box_mod.Failure = switch (reason) {
        1 => .exception,
        2 => .arguments,
        else => return false,
    };
    return listener_box_mod.reportFailure(why);
}

// ── External loop (zzdds_c.h; docs/design/concurrency/runtime.md#external-loop-adapter)

/// The zzdds runtime behind a C `zzdds_ExecutionRuntime` handle.
fn externalRuntimeOf(handle: ?*anyopaque) ?*ExecutionRuntimeImpl {
    return ExecutionRuntimeImpl.of(zidl_bindings.unboxAs(ZZDDS.ExecutionRuntime, handle orelse return null));
}

fn zzdds_ExecutionRuntime_attach_external_loop(runtime: ?*anyopaque, loop: ?*const execution_runtime_mod.ExternalLoop) callconv(.c) DDS.ReturnCode_t {
    const rt = externalRuntimeOf(runtime) orelse return DDS.RETCODE_BAD_PARAMETER;
    return rt.attachExternalLoop((loop orelse return DDS.RETCODE_BAD_PARAMETER).*);
}

fn zzdds_ExecutionRuntime_service(runtime: ?*anyopaque, max_turns: u32, result: ?*ZZDDS.DriveResult) callconv(.c) DDS.ReturnCode_t {
    const rt = externalRuntimeOf(runtime) orelse return DDS.RETCODE_BAD_PARAMETER;
    const out = result orelse return DDS.RETCODE_BAD_PARAMETER;
    var r: ZZDDS.DriveResult = .{};
    const rc = rt.service(max_turns, &r);
    if (rc == DDS.RETCODE_OK) out.* = r;
    return rc;
}

fn zzdds_ExecutionRuntime_prepare_wait(runtime: ?*anyopaque, wait: ?*execution_runtime_mod.ExternalWait) callconv(.c) DDS.ReturnCode_t {
    const rt = externalRuntimeOf(runtime) orelse return DDS.RETCODE_BAD_PARAMETER;
    return rt.prepareWait(wait orelse return DDS.RETCODE_BAD_PARAMETER);
}

/// 0 for an invalid handle.
fn zzdds_ExecutionRuntime_now(runtime: ?*anyopaque) callconv(.c) i64 {
    const rt = externalRuntimeOf(runtime) orelse return 0;
    return rt.now();
}

fn zzdds_ExecutionRuntime_clock_changed(runtime: ?*anyopaque) callconv(.c) void {
    const rt = externalRuntimeOf(runtime) orelse return;
    rt.clockChanged();
}

/// A leased WaitSet result (see `zzdds_waitset_wait_leased`): each
/// condition's attachment release context, held, plus a handle for a
/// condition attached without one.
pub const WaitSetResult = struct {
    alloc: std.mem.Allocator,
    items: []waitset_mod.LeasedCondition,
    handles: []?*anyopaque,

    fn create(alloc: std.mem.Allocator, found: *std.ArrayListUnmanaged(waitset_mod.LeasedCondition)) ?*WaitSetResult {
        const r = alloc.create(WaitSetResult) catch return null;
        const handles = alloc.alloc(?*anyopaque, found.items.len) catch {
            alloc.destroy(r);
            return null;
        };
        const items = found.toOwnedSlice(alloc) catch {
            alloc.free(handles);
            alloc.destroy(r);
            return null;
        };
        // A leased condition's binding builds its result from the context:
        // the condition itself may be gone once the WaitSet's lock is
        // released. Only an unleased one is handed back as a handle, as the
        // plain wait does.
        for (items, handles) |item, *h| {
            h.* = if (item.lease == null) item.cond.vtable.get_c_abi_handle(item.cond.ptr) else null;
        }
        r.* = .{ .alloc = alloc, .items = items, .handles = handles };
        return r;
    }
};

fn leasedWaitSet(waitset: ?*anyopaque) ?*WaitSetImpl {
    const w = if (waitset) |h| zidl_bindings.unboxAs(DDS.WaitSet, h) else nil.nil_waitset;
    if (w.ptr == nil.NIL_PTR) return null;
    return @ptrCast(@alignCast(w.ptr));
}

/// `alloc` is the WaitSet's, read before the call: a destroy during a wait
/// can free the WaitSet as the wait returns.
fn finishLeased(
    alloc: std.mem.Allocator,
    found: *std.ArrayListUnmanaged(waitset_mod.LeasedCondition),
    rc: DDS.ReturnCode_t,
    out: *?*WaitSetResult,
) DDS.ReturnCode_t {
    if (rc != DDS.RETCODE_OK) {
        found.deinit(alloc);
        return rc;
    }
    out.* = WaitSetResult.create(alloc, found) orelse {
        waitset_mod.releaseLeased(found.items);
        found.deinit(alloc);
        return DDS.RETCODE_OUT_OF_RESOURCES;
    };
    return DDS.RETCODE_OK;
}

/// DDS_WaitSet_wait for a binding that attached with
/// zzdds_waitset_attach_condition_with_release: see zzdds_c.h.
pub fn zzdds_waitset_wait_leased(
    waitset: ?*anyopaque,
    timeout: ?*const DDS.Duration_t,
    out: ?*?*WaitSetResult,
) callconv(.c) DDS.ReturnCode_t {
    const o = out orelse return DDS.RETCODE_BAD_PARAMETER;
    o.* = null;
    const t = timeout orelse return DDS.RETCODE_BAD_PARAMETER;
    const impl = leasedWaitSet(waitset) orelse return DDS.RETCODE_BAD_PARAMETER;
    var found: std.ArrayListUnmanaged(waitset_mod.LeasedCondition) = .empty;
    const alloc = impl.alloc;
    return finishLeased(alloc, &found, impl.waitLeased(&found, t), o);
}

/// DDS_WaitSet_get_conditions, leased: see zzdds_c.h.
pub fn zzdds_waitset_get_conditions_leased(waitset: ?*anyopaque, out: ?*?*WaitSetResult) callconv(.c) DDS.ReturnCode_t {
    const o = out orelse return DDS.RETCODE_BAD_PARAMETER;
    o.* = null;
    const impl = leasedWaitSet(waitset) orelse return DDS.RETCODE_BAD_PARAMETER;
    var found: std.ArrayListUnmanaged(waitset_mod.LeasedCondition) = .empty;
    return finishLeased(impl.alloc, &found, impl.getConditionsLeased(&found), o);
}

pub fn zzdds_waitset_result_length(result: ?*const WaitSetResult) callconv(.c) u32 {
    const r = result orelse return 0;
    return @intCast(r.items.len);
}

pub fn zzdds_waitset_result_release_ctx(result: ?*const WaitSetResult, index: u32) callconv(.c) ?*anyopaque {
    const r = result orelse return null;
    if (index >= r.items.len) return null;
    const l = r.items[index].lease orelse return null;
    return l.ctx;
}

pub fn zzdds_waitset_result_condition(result: ?*const WaitSetResult, index: u32) callconv(.c) ?*anyopaque {
    const r = result orelse return null;
    if (index >= r.items.len) return null;
    return r.handles[index];
}

/// Releases the result's leases, which may run release hooks, and frees it.
pub fn zzdds_waitset_result_free(result: ?*WaitSetResult) callconv(.c) void {
    const r = result orelse return;
    waitset_mod.releaseLeased(r.items);
    r.alloc.free(r.items);
    r.alloc.free(r.handles);
    r.alloc.destroy(r);
}

/// Explicitly install the process-wide configuration. Must be called before
/// any factory has been created in this process (creating one
/// resolves+commits the ambient default lazily on first use if this was never
/// called) — returns RETCODE_PRECONDITION_NOT_MET if a process-wide config is
/// already installed either way. See config/process.zig.
///
/// NOTE: not currently a safely-callable C entry point — `config`'s pointee
/// (`ZZDDS.ProcessConfig`, the `--zig-generate-toml-config` type used
/// internally) is a plain Zig struct with `[]const u8` string fields, not an
/// `extern struct`; there is no C-ABI-compatible way to actually construct
/// one from outside Zig, and it is (deliberately) not declared in
/// `zzdds_c.h`. Exported for Zig-native callers and internal tests only.
/// Always clones via `std.heap.c_allocator` internally, regardless of the
/// caller — a real gap for a Zig-native caller wanting to avoid libc
/// `malloc` here too, but out of scope for the embedded C/C++ showcase this
/// was written for (see `zzdds_process_configure_from_file` below, which is
/// the actual supported entry point for that).
pub fn zzdds_process_configure(config: *const ZZDDS.ProcessConfig) callconv(.c) DDS.ReturnCode_t {
    const cloned = config.clone(std.heap.c_allocator) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    process_config.configure(std.heap.c_allocator, cloned) catch |err| return switch (err) {
        error.ManualDefaultRuntime, error.NoHostedWorkers => DDS.RETCODE_BAD_PARAMETER,
        error.OutOfMemory => DDS.RETCODE_OUT_OF_RESOURCES,
        else => DDS.RETCODE_PRECONDITION_NOT_MET,
    };
    return DDS.RETCODE_OK;
}

/// Resolve `path` as a zzdds TOML config file and install the result as the
/// process-wide configuration, in one step — entirely through `allocator`
/// (NULL for the default, `std.heap.c_allocator`). This is the actual,
/// C/C++-usable way to avoid `zzdds_DomainParticipantFactory_create_with_allocator`'s ambient
/// lazy-default path (`config/process.zig`'s `getForNewFactory`), which
/// always resolves through `std.heap.c_allocator` regardless of the
/// allocator passed to it: call this first, with the SAME allocator you'll
/// later pass to `zzdds_DomainParticipantFactory_create_with_allocator`, and the process-wide
/// singleton's own persistent storage will live in that allocator for the
/// rest of the process's lifetime instead.
///
/// Must be called before any factory has been created in this process —
/// returns RETCODE_PRECONDITION_NOT_MET if a process-wide config is already
/// installed (whether from an earlier call to this function, to
/// zzdds_process_configure, or from a factory already having resolved the
/// ambient default), RETCODE_BAD_PARAMETER if its `[default_runtime]` table
/// asks for a manual default runtime or no hosted workers, RETCODE_ERROR if
/// `path` doesn't exist or fails to parse (a missing/malformed file is treated
/// as a real error here, not silently ignored — a caller who named a specific
/// path almost certainly wants to know if it didn't work).
pub fn zzdds_process_configure_from_file(
    path: [*:0]const u8,
    allocator: ?*const zidl_bindings.ZidlAllocator,
) callconv(.c) DDS.ReturnCode_t {
    const alloc = if (allocator) |a| zidl_bindings.toAllocator(a) else std.heap.c_allocator;
    process_config.configureFromFile(alloc, std.mem.span(path)) catch |err| {
        // The return code reports the failure; this says which.
        log_mod.dcps.warn("zzdds_process_configure_from_file: {s}", .{@errorName(err)});
        return switch (err) {
            error.AlreadyConfigured => DDS.RETCODE_PRECONDITION_NOT_MET,
            error.ManualDefaultRuntime, error.NoHostedWorkers => DDS.RETCODE_BAD_PARAMETER,
            else => DDS.RETCODE_ERROR,
        };
    };
    return DDS.RETCODE_OK;
}

// Every ZZDDS.* → DDS.* upcast (zzdds_X_as_DDS_X) and every DDS-internal
// upcast (DDS_X_as_DDS_Y, where Y is a declared base of X) is now generated
// by zidl directly from the IDL-declared inheritance (`interface Topic :
// DDS::Topic` in zzdds.idl; `interface Topic : Entity, TopicDescription` in
// dcps.idl) via the `as_{Base}` vtable slot / export mechanism — see the
// `.as_*` fields wired into each concrete impl's vtable literal and
// `zidl/docs/design/binding-c-abi-identity.md`. Only genuine *downcasts* (DDS_X_as_zzdds_X, going from
// a base handle down to a specific derived type) remain hand-written below —
// IDL inheritance can't express "which concrete derived type is this," so
// these still need a runtime vtable-identity check.
//
// `participant_vtable`/`topic_vtable`/`writer_vtable`/`reader_vtable`/
// `publisher_vtable`/`subscriber_vtable` are `pub` so `raw_ops.zig`'s pure-Zig
// `asZzdds{Topic,DataWriter,DataReader,DomainParticipant,Publisher,Subscriber}` (the same runtime check, minus the C-ABI handle-boxing
// step) can reference the same canonical vtable instances rather than a
// second, address-distinct copy.

/// Only valid for participants created through a FactoryOwner factory (i.e., via
/// zzdds_DomainParticipantFactory_create → create_participant_ex). Returns NULL for NULL, or for any
/// handle not issued by this implementation.
pub fn DDS_DomainParticipantFactory_as_zzdds_DomainParticipantFactory(factory: ?*anyopaque) callconv(.c) ?*anyopaque {
    // factory_vtable methods cast ctx to *FactoryOwner, so this conversion is
    // only valid for handles that were originally issued by a FactoryOwner
    // (which sets vtable = &dds_factory_vtable via the generated as_DomainParticipantFactory export).
    const f = zidl_bindings.unboxAsView(DDS.DomainParticipantFactory, factory orelse return null);
    if (f.vtable != &dds_factory_vtable) return null;
    const r: ZZDDS.DomainParticipantFactory = .{ .ptr = f.ptr, .vtable = &factory_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for participants created through a FactoryOwner factory (i.e., via
/// zzdds_DomainParticipantFactory_create → create_participant_ex). Returns NULL for NULL, or for any
/// handle not issued by this implementation.
pub fn DDS_DomainParticipant_as_zzdds_DomainParticipant(participant: ?*anyopaque) callconv(.c) ?*anyopaque {
    const p = zidl_bindings.unboxAsView(DDS.DomainParticipant, participant orelse return null);
    if (p.vtable != &DomainParticipantImpl.vtable) return null;
    const r: ZZDDS.DomainParticipant = .{ .ptr = p.ptr, .vtable = &participant_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for topics created through a FactoryOwner-owned participant.
/// Returns NULL for NULL, or for any handle not issued by this implementation.
pub fn DDS_Topic_as_zzdds_Topic(topic: ?*anyopaque) callconv(.c) ?*anyopaque {
    const t = zidl_bindings.unboxAsView(DDS.Topic, topic orelse return null);
    if (t.vtable != &TopicImpl.topic_vtable) return null;
    const r: ZZDDS.Topic = .{ .ptr = t.ptr, .vtable = &topic_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for content-filtered topics created through a FactoryOwner-owned
/// participant. Returns NULL for NULL, or for any handle not issued by
/// this implementation.
pub fn DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic(cft: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c = zidl_bindings.unboxAsView(DDS.ContentFilteredTopic, cft orelse return null);
    if (c.vtable != &ContentFilteredTopicImpl.cft_vtable) return null;
    const r: ZZDDS.ContentFilteredTopic = .{ .ptr = c.ptr, .vtable = &cft_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for writers created through a FactoryOwner-owned participant.
/// Returns NULL for NULL, or for any handle not issued by this implementation.
pub fn DDS_DataWriter_as_zzdds_DataWriter(writer: ?*anyopaque) callconv(.c) ?*anyopaque {
    const w = zidl_bindings.unboxAsView(DDS.DataWriter, writer orelse return null);
    if (w.vtable != &DataWriterImpl.vtable) return null;
    const r: ZZDDS.DataWriter = .{ .ptr = w.ptr, .vtable = &writer_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for readers created through a FactoryOwner-owned participant.
/// Returns NULL for NULL, or for any handle not issued by this implementation.
pub fn DDS_DataReader_as_zzdds_DataReader(reader: ?*anyopaque) callconv(.c) ?*anyopaque {
    const rd = zidl_bindings.unboxAsView(DDS.DataReader, reader orelse return null);
    if (rd.vtable != &DataReaderImpl.vtable) return null;
    const r: ZZDDS.DataReader = .{ .ptr = rd.ptr, .vtable = &reader_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for publishers owned by a FactoryOwner-owned participant.
/// Returns NULL for NULL, or for any handle not issued by this implementation.
pub fn DDS_Publisher_as_zzdds_Publisher(publisher: ?*anyopaque) callconv(.c) ?*anyopaque {
    const p = zidl_bindings.unboxAsView(DDS.Publisher, publisher orelse return null);
    if (p.vtable != &PublisherImpl.vtable) return null;
    const r: ZZDDS.Publisher = .{ .ptr = p.ptr, .vtable = &publisher_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Only valid for subscribers owned by a FactoryOwner-owned participant.
/// Returns NULL for NULL, or for any handle not issued by this implementation.
pub fn DDS_Subscriber_as_zzdds_Subscriber(subscriber: ?*anyopaque) callconv(.c) ?*anyopaque {
    const s = zidl_bindings.unboxAsView(DDS.Subscriber, subscriber orelse return null);
    if (s.vtable != &SubscriberImpl.vtable) return null;
    const r: ZZDDS.Subscriber = .{ .ptr = s.ptr, .vtable = &subscriber_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

// ── Condition hierarchy checked downcasts ─────────────────────────────────────
//
// zidl's C backend declares a checked downcast (`<Base>_as_<Derived>`) for
// every direct interface-inheritance edge in dcps.h, documented as
// "returns a null handle when the base object is NULL or not an instance
// of <Derived>" -- a literal NULL, as the DDS_X_as_zzdds_X conversions above
// return too. But zig.zig's native C-API generator only auto-emits
// the always-safe upcast direction (via each concrete impl's own
// `as_{Base}` vtable slot; see emitCApiAsBase) -- it has no visibility into
// which hand-written zzdds-core struct backs a given vtable, so it can't
// generically answer "is this handle actually a GuardCondition". These
// four are hand-written for exactly that reason, mirroring the vtable-
// identity checks waitset.zig's own vtAttach/vtDetach already use
// internally. Condition is the only interface in zzdds with multiple
// concrete sibling implementors, so it's the only hierarchy that needs this.
pub fn DDS_Condition_as_DDS_GuardCondition(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c = zidl_bindings.unboxAsView(DDS.Condition, base orelse return null);
    if (c.vtable != &GuardConditionImpl.cond_vtable) return null;
    const r: DDS.GuardCondition = .{ .ptr = c.ptr, .vtable = &GuardConditionImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Condition_as_DDS_StatusCondition(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c = zidl_bindings.unboxAsView(DDS.Condition, base orelse return null);
    if (c.vtable != &StatusConditionImpl.cond_vtable) return null;
    const r: DDS.StatusCondition = .{ .ptr = c.ptr, .vtable = &StatusConditionImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Condition_as_DDS_ReadCondition(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c = zidl_bindings.unboxAsView(DDS.Condition, base orelse return null);
    // Python resolves a QueryCondition through Condition -> ReadCondition
    // first. All three views share the same QueryCondition box.
    if (c.vtable == &QueryConditionImpl.cond_thunk_vtable) return base;
    if (c.vtable != &ReadConditionImpl.cond_vtable) return null;
    const r: DDS.ReadCondition = .{ .ptr = c.ptr, .vtable = &ReadConditionImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

/// Implemented (2026-08-12, binding-design-review Phase 2 follow-up) using the
/// real distinguishing signal the Phase 1 `owner_qc` redirect created: a
/// QueryCondition's ReadCondition-view box unboxes (via `zidl_bindings.unboxAsView`)
/// to `&QueryConditionImpl.rc_thunk_vtable`, never `&ReadConditionImpl.vtable`
/// — the two are genuinely distinguishable at the C-ABI level even though
/// QueryConditionImpl embeds (rather than separately allocates) its
/// ReadConditionImpl field and native `toCondition()`/`as_ReadCondition()`
/// calls still return that embedded field's own vtable/ptr directly (see the
/// comment on `QueryConditionImpl` in `waitset.zig` — that sharing is what
/// lets `WaitSetImpl.vtAttach`/`vtDetach` treat a QueryCondition exactly like
/// a ReadCondition, and is untouched by this function). No pointer-arithmetic
/// reversal needed either: per that same `owner_qc` redirect, this box's
/// `.ptr` is already the outer `*QueryConditionImpl`, not `&owner_qc.rc` —
/// unlike a naive expectation, and unlike this function's three siblings
/// above (which all return the input `.ptr` unchanged, since none of them
/// have an embedding wrinkle to correct for).
pub fn DDS_ReadCondition_as_DDS_QueryCondition(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c = zidl_bindings.unboxAsView(DDS.ReadCondition, base orelse return null);
    if (c.vtable != &QueryConditionImpl.rc_thunk_vtable) return null;
    const r: DDS.QueryCondition = .{ .ptr = c.ptr, .vtable = &QueryConditionImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

// ── Entity hierarchy checked downcasts ────────────────────────────────────────
//
// Same reasoning as the Condition hierarchy downcasts above: zidl's C backend
// declares `DDS_Entity_as_DDS_<Derived>` in dcps.h for every direct
// Entity-derived interface (Entity is `@shared_c_abi_box`), but generates no
// body -- it has no way to know which concrete zzdds struct backs a given
// `DDS.Entity` view. Left undefined until now because nothing called them: the
// only existing runtime-type-check caller of a `_box_as_most_derived`-style
// dispatcher was the Java backend's sequence-only mechanism (WaitSet's
// `ConditionSeq`, Condition family only). Generalizing that mechanism to
// single-value entity returns/attributes (`StatusCondition::get_entity()`,
// zidl PR #39 Greptile fix) made the Java JNI bridge's own generated
// `Entity_box_as_most_derived` dispatcher call these for the first time --
// caught as an `UnsatisfiedLinkError: undefined symbol` at JNI library load,
// not a compile-time error, since the C-ABI declaration alone was enough to
// satisfy the generated caller's own compilation.
pub fn DDS_Entity_as_DDS_DomainParticipant(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const e = zidl_bindings.unboxAsView(DDS.Entity, base orelse return null);
    if (e.vtable != &DomainParticipantImpl.entity_vtable) return null;
    const r: DDS.DomainParticipant = .{ .ptr = e.ptr, .vtable = &DomainParticipantImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Entity_as_DDS_Topic(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const e = zidl_bindings.unboxAsView(DDS.Entity, base orelse return null);
    if (e.vtable != &TopicImpl.entity_vtable) return null;
    const r: DDS.Topic = .{ .ptr = e.ptr, .vtable = &TopicImpl.topic_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Entity_as_DDS_Publisher(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const e = zidl_bindings.unboxAsView(DDS.Entity, base orelse return null);
    if (e.vtable != &PublisherImpl.entity_vtable) return null;
    const r: DDS.Publisher = .{ .ptr = e.ptr, .vtable = &PublisherImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Entity_as_DDS_Subscriber(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const e = zidl_bindings.unboxAsView(DDS.Entity, base orelse return null);
    if (e.vtable != &SubscriberImpl.entity_vtable) return null;
    const r: DDS.Subscriber = .{ .ptr = e.ptr, .vtable = &SubscriberImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Entity_as_DDS_DataWriter(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const e = zidl_bindings.unboxAsView(DDS.Entity, base orelse return null);
    if (e.vtable != &DataWriterImpl.entity_vtable) return null;
    const r: DDS.DataWriter = .{ .ptr = e.ptr, .vtable = &DataWriterImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_Entity_as_DDS_DataReader(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const e = zidl_bindings.unboxAsView(DDS.Entity, base orelse return null);
    if (e.vtable != &DataReaderImpl.entity_vtable) return null;
    const r: DDS.DataReader = .{ .ptr = e.ptr, .vtable = &DataReaderImpl.vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

// ── TopicDescription hierarchy checked downcasts ──────────────────────────────
//
// Same reasoning as the Entity/Condition downcasts above. `MultiTopic` is
// permanently a nil-only stub in zzdds (`participant.zig`'s `vtCreateMultiTopic`
// never returns a real handle -- no `MultiTopicImpl` exists at all), so no real
// `DDS.TopicDescription` view can ever actually be one; the checked downcast
// always returns null rather than comparing against a vtable nothing real ever
// installs.
pub fn DDS_TopicDescription_as_DDS_Topic(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const td = zidl_bindings.unboxAsView(DDS.TopicDescription, base orelse return null);
    if (td.vtable != &TopicImpl.td_vtable) return null;
    const r: DDS.Topic = .{ .ptr = td.ptr, .vtable = &TopicImpl.topic_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_TopicDescription_as_DDS_ContentFilteredTopic(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    const td = zidl_bindings.unboxAsView(DDS.TopicDescription, base orelse return null);
    if (td.vtable != &ContentFilteredTopicImpl.td_vtable) return null;
    const r: DDS.ContentFilteredTopic = .{ .ptr = td.ptr, .vtable = &ContentFilteredTopicImpl.cft_vtable };
    return r.vtable.get_c_abi_handle(r.ptr);
}

pub fn DDS_TopicDescription_as_DDS_MultiTopic(base: ?*anyopaque) callconv(.c) ?*anyopaque {
    _ = base;
    return null;
}

// ── ContentFilteredTopic matching for C/C++/Java app-side post-filtering ──────
//
// zzdds's own internal CFT filtering (reader.zig's cft_filter) activates
// automatically once TypeSupport.get_field is wired up -- every
// zzdds_register_type_support_checked variant takes a get_field_fn parameter
// (see zzdds_c.h), and every generated
// binding (Zig/C/C++/Java) now populates it, so a DataReader created against
// a ContentFilteredTopic filters on its own with no app-side re-checking.
// This export remains as a documented fallback/lower-level tool: for a type
// with no get_field (e.g. a hand-written TypeSupport predating that
// contract), or to test an already-deserialized sample against a filter
// outside the context of a live DataReader (tooling/tests). Exports
// ContentFilteredTopicImpl's own, single, canonical matchSample directly:
// callers supply a field accessor via ctx+get, same shape as filter.zig's own
// FieldAccessor, translated to a C-callable extern struct/fn pointer pair.

/// Discriminated value returned by a caller-supplied `ZzddsFieldGetFn`.
/// kind: 0 = string (UTF-8), 1 = i64, 2 = u64, 3 = f32, 4 = f64, 5 = f128 (BE bytes).
/// A plain extern struct with one field per variant (rather than a real
/// tagged union) sidesteps any C-ABI union-layout ambiguity across
/// C/C++/JNI callers.
pub const ZzddsFilterValue = extern struct {
    kind: c_int = 0,
    i: i64 = 0,
    u: u64 = 0,
    f: f64 = 0,
    f128_bytes: [16]u8 = @splat(0),
    s_ptr: ?[*]const u8 = null,
    s_len: usize = 0,

    pub fn toZig(self: ZzddsFilterValue) ?filter_mod.FilterValue {
        return switch (self.kind) {
            0 => .{ .string = if (self.s_len == 0) "" else (self.s_ptr orelse return null)[0..self.s_len] },
            1 => .{ .int = self.i },
            2 => .{ .uint = self.u },
            3 => .{ .float32 = @floatCast(self.f) },
            4 => .{ .float = self.f },
            5 => .{ .float128 = @bitCast(std.mem.readInt(u128, &self.f128_bytes, .big)) },
            else => null,
        };
    }
};

/// Resolves a named ShapeType-style field (e.g. "color", "x") to a
/// ZzddsFilterValue. Returns false if the field is unknown -- matches
/// filter.zig's FieldAccessor.get returning `null`.
pub const ZzddsFieldGetFn = *const fn (
    ctx: ?*anyopaque,
    field: [*]const u8,
    field_len: usize,
    out: *ZzddsFilterValue,
) callconv(.c) bool;

/// Evaluate `cft`'s filter expression against one sample, via `get` for field
/// lookups. Returns true if the sample passes the filter (should be
/// delivered) -- also true for a NULL/nil `cft` handle or a handle that isn't
/// actually a ContentFilteredTopic, matching filter.zig's own "no filter ==
/// everything passes" convention rather than silently dropping samples on a
/// caller error.
pub fn zzdds_cft_match_sample(
    cft: ?*anyopaque,
    ctx: ?*anyopaque,
    get: ZzddsFieldGetFn,
) callconv(.c) bool {
    const c = zidl_bindings.unboxAsView(DDS.ContentFilteredTopic, cft orelse return true);
    if (nil.isNil(c)) return true;
    if (c.vtable != &ContentFilteredTopicImpl.cft_vtable) return true;
    const impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(c.ptr));

    const Wrap = struct {
        ctx: ?*anyopaque,
        get: ZzddsFieldGetFn,

        fn getField(wctx: *anyopaque, field: []const u8) ?filter_mod.FilterValue {
            const self: *@This() = @ptrCast(@alignCast(wctx));
            var out: ZzddsFilterValue = .{};
            if (!self.get(self.ctx, field.ptr, field.len, &out)) return null;
            return out.toZig();
        }
    };
    var wrap = Wrap{ .ctx = ctx, .get = get };
    const accessor = filter_mod.FieldAccessor{ .ctx = &wrap, .get = Wrap.getField };
    return impl.matchSample(accessor);
}

/// A new factory of one's own, as `zzdds_DomainParticipantFactory_create[_with_allocator]`
/// makes; `null` is zzdds's default allocator.
pub fn createFactory(allocator: ?*const zidl_bindings.ZidlAllocator) !ZZDDS.DomainParticipantFactory {
    return createFactoryWith(if (allocator) |a| zidl_bindings.toAllocator(a) else null);
}

/// `null` is zzdds's default allocator: the DebugAllocator under
/// `-Ddebug-allocator`, which checks for leaks when the last factory on it
/// goes (see `util/debug_gpa.zig`), else libc's.
fn createFactoryWith(allocator: ?std.mem.Allocator) !ZZDDS.DomainParticipantFactory {
    const on_debug_gpa = build_options.debug_allocator and allocator == null;
    const alloc = if (allocator) |a|
        a
    else if (on_debug_gpa)
        debug_gpa.allocator()
    else
        std.heap.c_allocator;
    if (build_options.debug_allocator and on_debug_gpa) {
        debug_gpa.retain();
        debug_gpa.registerForCAbi();
    }
    errdefer if (build_options.debug_allocator and on_debug_gpa) debug_gpa.release();
    const owner = try alloc.create(FactoryOwner);
    errdefer alloc.destroy(owner);
    // Lazily resolves+commits the process-wide config on the very first factory
    // in the process, if the app never called zzdds_process_configure itself.
    // Its default_runtime settings went to the default registry when it was
    // installed. Taking it by value here and never separately deinit-ing
    // proc_cfg is a full, non-leaking ownership transfer into
    // owner.default_config: the other fields (default_runtime and its policy)
    // own no memory. A field added that does must be freed here.
    const proc_cfg = try process_config.getForNewFactory(alloc);
    owner.* = .{ .alloc = alloc, .default_config = proc_cfg.default_participant_config, .on_debug_gpa = on_debug_gpa };
    return .{ .ptr = owner, .vtable = &factory_vtable };
}

/// Each create_participant call allocates an independent ParticipantStack with its
/// own UdpTransport.  UdpTransport.init auto-assigns a participant_id that maps to
/// a unique RTPS port (PB + DG*domain + PG*participant_id + offset), so multiple
/// participants within the same domain on the same host do not collide on port binding.
fn factoryCreateParticipant(
    ctx: *anyopaque,
    domain_id: DDS.DomainId_t,
    qos: *const DDS.DomainParticipantQos,
    a_listener: ?*const DDS.DomainParticipantListener,
    mask: DDS.StatusMask,
) DDS.DomainParticipant {
    // `a_listener` is this operation's, installed or not: released on a
    // failure before `FactoryOwner.createParticipant` takes it over.
    var listener_given = true;
    defer if (listener_given) listener_box_mod.releaseGivenPtr(a_listener);
    if (ctx == nil.NIL_PTR) return nil.nil_participant;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    if (!owner.lifetime.acquire()) return nil.nil_participant;
    defer owner.lifetime.release(owner, FactoryOwner.destroy);

    owner.mu.lock();
    var cfg_snap = owner.default_config.clone(owner.alloc) catch |err| {
        owner.mu.unlock();
        return owner.configFailure("create_participant: default_config clone failed", err);
    };
    owner.mu.unlock();
    // toRuntimeConfig dupes whatever it needs into its own runtime_config; this
    // snapshot's own memory is never kept past this call either way.
    defer cfg_snap.deinit(owner.alloc);

    const runtime_config = config_generated.toRuntimeConfig(owner.alloc, &cfg_snap) catch |err| {
        return owner.configFailure("create_participant: config conversion failed", err);
    };
    listener_given = false;
    return owner.createParticipant(domain_id, qos, a_listener, mask, runtime_config, owner.alloc) catch |err| {
        var cfg = runtime_config;
        config_generated.deinitRuntimeConfig(owner.alloc, &cfg);
        std.log.err("create_participant: {}", .{err});
        return nil.nil_participant;
    };
}

fn factoryCreateParticipantEx(
    ctx: *anyopaque,
    domain_id: DDS.DomainId_t,
    qos: *const DDS.DomainParticipantQos,
    a_listener: ?*const DDS.DomainParticipantListener,
    mask: DDS.StatusMask,
    config: *const ZZDDS.DomainParticipantConfig,
) DDS.DomainParticipant {
    // As for `factoryCreateParticipant`.
    var listener_given = true;
    defer if (listener_given) listener_box_mod.releaseGivenPtr(a_listener);
    if (ctx == nil.NIL_PTR) return nil.nil_participant;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    if (!owner.lifetime.acquire()) return nil.nil_participant;
    defer owner.lifetime.release(owner, FactoryOwner.destroy);

    const runtime_config = config_generated.toRuntimeConfig(owner.alloc, config) catch |err| {
        return owner.configFailure("create_participant_ex: config conversion failed", err);
    };
    listener_given = false;
    return owner.createParticipant(domain_id, qos, a_listener, mask, runtime_config, owner.alloc) catch |err| {
        var cfg = runtime_config;
        config_generated.deinitRuntimeConfig(owner.alloc, &cfg);
        std.log.err("create_participant_ex: {}", .{err});
        return nil.nil_participant;
    };
}

fn factoryDeleteParticipant(ctx: *anyopaque, participant: DDS.DomainParticipant) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    return owner.deleteParticipant(participant);
}

fn factoryLookupParticipant(ctx: *anyopaque, domain_id: DDS.DomainId_t) DDS.DomainParticipant {
    if (ctx == nil.NIL_PTR) return nil.nil_participant;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    return owner.lookupParticipant(domain_id);
}

fn factorySetDefaultParticipantConfig(ctx: *anyopaque, config: *const ZZDDS.DomainParticipantConfig) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    const new_config = config.clone(owner.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    owner.mu.lock();
    defer owner.mu.unlock();
    owner.default_config.deinit(owner.alloc);
    owner.default_config = new_config;
    // Only affects participants created after this call, same as
    // set_default_participant_qos — no propagation to existing inner factories.
    return DDS.RETCODE_OK;
}

/// Caller contract: any heap-allocated fields in *config must have been
/// allocated with c_allocator (or *config must be zero-initialised) — same
/// contract as get_default_participant_qos. The returned config is always
/// c_allocator-owned too, regardless of which allocator this factory itself
/// was created with (owner.alloc) — decoupling the caller-facing contract
/// from the factory's own internal allocator is what makes repeated calls
/// safe on a factory created with a custom allocator:
/// freeing/filling *config with owner.alloc would free caller-supplied,
/// c_allocator-owned memory through the wrong allocator (or vice versa on a
/// second call), an invalid free / memory corruption either way.
fn factoryGetDefaultParticipantConfig(ctx: *anyopaque, config: *ZZDDS.DomainParticipantConfig) DDS.ReturnCode_t {
    if (comptime builtin.os.tag == .freestanding) return DDS.RETCODE_UNSUPPORTED;
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    owner.mu.lock();
    defer owner.mu.unlock();
    const cloned = owner.default_config.clone(std.heap.c_allocator) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    config.deinit(std.heap.c_allocator);
    config.* = cloned;
    return DDS.RETCODE_OK;
}

fn factorySetDefaultParticipantQos(ctx: *anyopaque, qos: *const DDS.DomainParticipantQos) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    const new_qos = qos.clone(owner.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    owner.mu.lock();
    defer owner.mu.unlock();
    owner.default_dp_qos.deinit(owner.alloc);
    owner.default_dp_qos = new_qos;
    // Do NOT propagate to existing inner factories here: calling inner vtables
    // while holding owner.mu inverts the lock order (FactoryOwner.mu → inner
    // factory mu).  Each ParticipantStack's inner factory already received the
    // default QoS snapshot at createParticipant time; newly created participants
    // always snapshot the then-current default, so no propagation is needed.
    return DDS.RETCODE_OK;
}

/// Caller contract: any heap-allocated fields in *qos must have been allocated
/// with c_allocator (or *qos must be zero-initialised). The function frees
/// existing content with c_allocator before writing the cloned default —
/// this used to say that but actually free/fill with owner.alloc instead, an
/// allocator mismatch on a factory created via
/// a custom allocator (same class of bug as
/// factoryGetDefaultParticipantConfig above; found while fixing that one).
fn factoryGetDefaultParticipantQos(ctx: *anyopaque, qos: *DDS.DomainParticipantQos) DDS.ReturnCode_t {
    if (comptime builtin.os.tag == .freestanding) return DDS.RETCODE_UNSUPPORTED;
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    owner.mu.lock();
    defer owner.mu.unlock();
    // Clone first so caller's existing QoS is untouched if OOM occurs.
    const cloned = owner.default_dp_qos.clone(std.heap.c_allocator) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    qos.deinit(std.heap.c_allocator);
    qos.* = cloned;
    return DDS.RETCODE_OK;
}

fn factorySetQos(ctx: *anyopaque, qos: *const DDS.DomainParticipantFactoryQos) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    owner.mu.lock();
    defer owner.mu.unlock();
    owner.factory_qos = qos.*;
    // Do NOT propagate to existing inner factories: calling inner vtables under
    // owner.mu inverts the lock order (FactoryOwner.mu → inner factory mu).
    // New participants snapshot factory_qos at createParticipant time, so no
    // propagation is needed for correctness.
    return DDS.RETCODE_OK;
}

fn factoryGetQos(ctx: *anyopaque, qos: *DDS.DomainParticipantFactoryQos) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    owner.mu.lock();
    defer owner.mu.unlock();
    qos.* = owner.factory_qos;
    return DDS.RETCODE_OK;
}

fn factoryDeinit(ctx: *anyopaque) void {
    if (ctx == nil.NIL_PTR) return;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    if (owner.is_instance) return; // only delete_instance deletes it
    owner.deinit();
}

/// The `@destructor`: deletes the factory, or returns PRECONDITION_NOT_MET
/// while it has participants, as every DDS `delete_*` refuses while
/// something is contained.
fn factoryDestroy(ctx: *anyopaque) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    if (owner.is_instance) return DDS.RETCODE_PRECONDITION_NOT_MET;
    if (!owner.closeIfEmpty()) return DDS.RETCODE_PRECONDITION_NOT_MET;
    owner.deinit();
    return DDS.RETCODE_OK;
}

/// The `@finalizer`: deletes every participant and everything in it, then
/// the factory.
fn factoryRelease(ctx: *anyopaque) void {
    factoryDeinit(ctx);
}

fn factoryDeleteContained(ctx: *anyopaque) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const owner: *FactoryOwner = @ptrCast(@alignCast(ctx));
    return owner.deleteContainedEntities();
}

fn participantRegisterTypeSupport(ctx: *anyopaque, type_name: [*:0]const u8) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(ctx));
    const name = std.mem.span(type_name);
    // A keyless type zzdds does not decode: a sample needs only its
    // encapsulation header. Repeating the registration changes nothing.
    if (!impl.registerTypeSupport(name, .{
        .ctx = &keyless_type_support_ctx,
        .process = keylessProcess,
    })) return DDS.RETCODE_OUT_OF_RESOURCES;
    return DDS.RETCODE_OK;
}

var keyless_type_support_ctx: u8 = 0;

fn keylessProcess(_: *anyopaque, payload: []const u8, _: bool) anyerror![16]u8 {
    if (payload.len < 4) return error.InvalidSample;
    return @splat(0);
}

fn topicAsTopicDescription(ctx: *anyopaque) DDS.TopicDescription {
    if (ctx == nil.NIL_PTR) return nil.nil_topic_description;
    const impl: *TopicImpl = @ptrCast(@alignCast(ctx));
    return impl.toTopicDescription();
}

fn writerSetListenerEx(
    ctx: *anyopaque,
    a_listener: ?*const ZZDDS.DataWriterListenerEx,
    mask: DDS.StatusMask,
) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DataWriterImpl = @ptrCast(@alignCast(ctx));
    return impl.setListenerEx(if (a_listener) |l| l.* else ZZDDS.noop_DataWriterListenerEx, mask);
}

fn readerSetListenerEx(
    ctx: *anyopaque,
    a_listener: ?*const ZZDDS.DataReaderListenerEx,
    mask: DDS.StatusMask,
) DDS.ReturnCode_t {
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    return impl.setListenerEx(if (a_listener) |l| l.* else ZZDDS.noop_DataReaderListenerEx, mask);
}

/// NOTE: concurrent readers on the same DataReader must be externally
/// synchronized. Between readRaw (peek) and takeRaw, a concurrent consumer
/// could remove the front sample; takeRaw would then return a different,
/// potentially larger sample silently truncated to peek_len bytes.
///
/// `sample.cdr._buffer` is deliberately allocated via std.heap.c_allocator,
/// not impl.alloc, despite the reader's own data possibly having come from a
/// custom-allocator factory: unlike zzdds_take_n_raw/zzdds_return_raw_samples
/// (which pair through a dedicated free export) or LoanedRawSample (which
/// carries its own `.alloc` field), SerializedSample is a bare OMG-IDL-style
/// bounded sequence {_buffer, _length, _maximum, _release} with no owner
/// handle and no free export of its own -- callers across the C ABI free
/// `_buffer` directly (see bootstrap_test.zig's
/// "take_serialized via ZZDDS DataReader vtable" test, which does exactly
/// that with a hardcoded std.heap.c_allocator.free). Switching this to
/// impl.alloc would silently break every such caller for any reader created
/// through a non-default allocator, with no way for them to discover which
/// allocator to free with. Fixing this for real needs a dedicated owning-free
/// export (mirroring zzdds_return_raw_samples) added to the C ABI first --
/// tracked as follow-up work, not done here.
fn readerTakeSerialized(ctx: *anyopaque, sample: *ZZDDS.SerializedSample) DDS.ReturnCode_t {
    if (comptime builtin.os.tag == .freestanding) return DDS.RETCODE_UNSUPPORTED;
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    if (impl.deleted()) return DDS.RETCODE_ALREADY_DELETED;
    // Peek the first sample non-destructively to pre-allocate the c_allocator
    // buffer before taking.  Without this, an OOM after takeRaw would permanently
    // discard the sample with no recovery path.
    var peek: std.ArrayListUnmanaged(reader_mod.TakenSample) = .empty;
    defer {
        for (peek.items) |s| impl.alloc.free(s.data);
        peek.deinit(impl.alloc);
    }
    impl.readRaw(&peek, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, 1, null, null) catch return DDS.RETCODE_ERROR;
    if (peek.items.len == 0) return DDS.RETCODE_NO_DATA;
    const peek_len = peek.items[0].data.len;
    if (peek_len > std.math.maxInt(u32)) return DDS.RETCODE_OUT_OF_RESOURCES;
    const copy = std.heap.c_allocator.alloc(u8, peek_len) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    const taken = impl.takeRaw() orelse {
        std.heap.c_allocator.free(copy);
        return DDS.RETCODE_NO_DATA;
    };
    defer impl.alloc.free(taken.data);
    // A KEEP_LAST-1 writer may have replaced the queued sample between peek and
    // take, making taken.data larger than copy.  Reallocate to avoid truncated CDR.
    // If realloc fails the sample is already consumed — log so the loss is visible.
    var buf = copy;
    if (taken.data.len > copy.len) {
        std.heap.c_allocator.free(copy);
        if (taken.data.len > std.math.maxInt(u32)) {
            std.log.err("readerTakeSerialized: sample permanently lost — payload {d} bytes exceeds u32", .{taken.data.len});
            return DDS.RETCODE_OUT_OF_RESOURCES;
        }
        buf = std.heap.c_allocator.alloc(u8, taken.data.len) catch {
            std.log.err("readerTakeSerialized: sample permanently lost — OOM reallocating {d}-byte buffer after KEEP_LAST-1 replacement", .{taken.data.len});
            return DDS.RETCODE_OUT_OF_RESOURCES;
        };
    }
    @memcpy(buf[0..taken.data.len], taken.data);
    if (taken.data.len < buf.len) {
        // Sample shrank between peek and take; resize down so _maximum == _length.
        buf = std.heap.c_allocator.realloc(buf, taken.data.len) catch buf;
    }
    sample.* = .{
        .cdr = .{ ._maximum = @intCast(buf.len), ._length = @intCast(taken.data.len), ._buffer = buf.ptr, ._release = true },
        .instance_handle = taken.info.instance_handle,
        .valid_data = taken.info.valid_data,
        .instance_state = taken.info.instance_state,
    };
    return DDS.RETCODE_OK;
}

/// NOTE: concurrent readers on the same DataReader must be externally
/// synchronized. If two threads call this concurrently, the peek and take may
/// see different instances; the smaller peek buffer is used for the copy,
/// silently truncating if the taken sample is larger.
fn readerTakeNextInstanceSerialized(
    ctx: *anyopaque,
    previous_instance: DDS.InstanceHandle_t,
    sample: *ZZDDS.SerializedSample,
) DDS.ReturnCode_t {
    if (comptime builtin.os.tag == .freestanding) return DDS.RETCODE_UNSUPPORTED;
    if (ctx == nil.NIL_PTR) return DDS.RETCODE_BAD_PARAMETER;
    const impl: *DataReaderImpl = @ptrCast(@alignCast(ctx));
    if (impl.deleted()) return DDS.RETCODE_ALREADY_DELETED;
    // Peek (non-destructive) to pre-allocate the copy buffer before removing
    // the sample — same guarantee as readerTakeSerialized.
    const peeked = impl.readNextInstanceRaw(previous_instance) orelse return DDS.RETCODE_NO_DATA;
    defer impl.alloc.free(peeked.data);
    const peek_len = peeked.data.len;
    if (peek_len > std.math.maxInt(u32)) return DDS.RETCODE_OUT_OF_RESOURCES;
    const copy = std.heap.c_allocator.alloc(u8, peek_len) catch return DDS.RETCODE_OUT_OF_RESOURCES;
    const taken = impl.takeNextInstanceRaw(previous_instance) orelse {
        std.heap.c_allocator.free(copy);
        return DDS.RETCODE_NO_DATA;
    };
    defer impl.alloc.free(taken.data);
    // Same KEEP_LAST-1 realloc guard as readerTakeSerialized.
    // If realloc fails the sample is already consumed — log so the loss is visible.
    var buf = copy;
    if (taken.data.len > copy.len) {
        std.heap.c_allocator.free(copy);
        if (taken.data.len > std.math.maxInt(u32)) {
            std.log.err("readerTakeNextInstanceSerialized: sample permanently lost — payload {d} bytes exceeds u32", .{taken.data.len});
            return DDS.RETCODE_OUT_OF_RESOURCES;
        }
        buf = std.heap.c_allocator.alloc(u8, taken.data.len) catch {
            std.log.err("readerTakeNextInstanceSerialized: sample permanently lost — OOM reallocating {d}-byte buffer after KEEP_LAST-1 replacement", .{taken.data.len});
            return DDS.RETCODE_OUT_OF_RESOURCES;
        };
    }
    @memcpy(buf[0..taken.data.len], taken.data);
    if (taken.data.len < buf.len) {
        buf = std.heap.c_allocator.realloc(buf, taken.data.len) catch buf;
    }
    sample.* = .{
        .cdr = .{ ._maximum = @intCast(buf.len), ._length = @intCast(taken.data.len), ._buffer = buf.ptr, ._release = true },
        .instance_handle = taken.info.instance_handle,
        .valid_data = taken.info.valid_data,
        .instance_state = taken.info.instance_state,
    };
    return DDS.RETCODE_OK;
}

const borrowedDeinit = nil.nilDeinit;

fn octets(seq: ?*const ZZDDS.OctetSeq) ?[]const u8 {
    const s = seq orelse return null;
    const buf = s._buffer orelse return if (s._length == 0) &.{} else null;
    return buf[0..s._length];
}

test "zzdds extension factory creates participant with generated default config" {
    const factory = try createFactory(null);
    defer factory.vtable.deinit(factory.ptr);

    const qos = DDS.DomainParticipantQos{};
    const cfg = ZZDDS.DomainParticipantConfig.default();
    const dp = factory.create_participant_ex(203, qos, null, 0, cfg);
    try std.testing.expect(!nil.isNil(dp));

    const ext_dp = zidl_bindings.unboxAsView(ZZDDS.DomainParticipant, DDS_DomainParticipant_as_zzdds_DomainParticipant(dp.vtable.get_c_abi_handle(dp.ptr)).?);
    try std.testing.expectEqual(DDS.RETCODE_OK, ext_dp.register_type_support("KeylessSmoke"));
    try std.testing.expectEqual(DDS.RETCODE_OK, ext_dp.register_type_support("KeylessSmoke"));
    var hash: [16]u8 = undefined;
    try std.testing.expectError(error.InvalidSample, keylessProcess(undefined, &.{ 0, 1, 0 }, false));
    hash = try keylessProcess(undefined, &.{ 0, 1, 0, 0 }, false);
    try std.testing.expectEqual(@as([16]u8, @splat(0)), hash);

    const dds_factory = factory.vtable.as_DomainParticipantFactory(factory.ptr);
    try std.testing.expectEqual(DDS.RETCODE_OK, dds_factory.delete_participant(dp));
}

test "participant config allocation failures release the listener and leave the factory intact" {
    const testing = std.testing;
    const Release = struct {
        fn count(data: ?*anyopaque) callconv(.c) void {
            const n: *usize = @ptrCast(@alignCast(data.?));
            n.* += 1;
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const factory = try createFactoryWith(failing.allocator());
    defer factory.vtable.deinit(factory.ptr);
    const owner: *FactoryOwner = @ptrCast(@alignCast(factory.ptr));
    const dds = factory.vtable.as_DomainParticipantFactory(factory.ptr);
    var cfg = ZZDDS.DomainParticipantConfig.default();
    cfg.domain.tag = "oom";
    cfg.participant.name = "participant";
    try testing.expectEqual(DDS.RETCODE_OK, factory.vtable.set_default_participant_config(factory.ptr, &cfg));

    // Measure the two stages so we fail every allocation up to, but never
    // inside, participant stack construction. Only the DDS path clones.
    const before = failing.alloc_index;
    var snapshot = try owner.default_config.clone(owner.alloc);
    const clones = failing.alloc_index - before;
    snapshot.deinit(owner.alloc);
    var runtime = try config_generated.toRuntimeConfig(owner.alloc, &cfg);
    const conversions = failing.alloc_index - before - clones;
    config_generated.deinitRuntimeConfig(owner.alloc, &runtime);
    try testing.expect(clones > 0 and conversions > 0);

    var config_error: ?anyerror = null;
    owner.test_config_error = &config_error;
    defer owner.test_config_error = null;
    for ([_]bool{ false, true }) |explicit| {
        const count = if (explicit) conversions else clones + conversions;
        for (0..count) |i| {
            var releases: usize = 0;
            const listener = DDS.DomainParticipantListener{ .listener_data = &releases, .release_listener_data = Release.count };
            const live = failing.allocated_bytes - failing.freed_bytes;
            config_error = null;
            failing.fail_index = failing.alloc_index + i;
            failing.has_induced_failure = false;
            const dp = if (explicit)
                factory.vtable.create_participant_ex(factory.ptr, 203, &.{}, &listener, 0, &cfg)
            else
                dds.vtable.create_participant(dds.ptr, 203, &.{}, &listener, 0);
            failing.fail_index = std.math.maxInt(usize);
            try testing.expect(failing.has_induced_failure);
            try testing.expectEqual(error.OutOfMemory, config_error.?);
            try testing.expect(nil.isNil(dp));
            try testing.expectEqual(@as(usize, 1), releases);
            try testing.expectEqual(@as(usize, 0), owner.stacks.items.len);
            try testing.expectEqual(live, failing.allocated_bytes - failing.freed_bytes);
        }
    }
}

test "the public factory refuses BROKER_REQUIRE_READY for a participant it would create disabled before building its stack" {
    const testing = std.testing;
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    const factory = try createFactoryWith(counting.allocator());
    defer factory.vtable.deinit(factory.ptr);
    var factory_qos = DDS.DomainParticipantFactoryQos{};
    factory_qos.entity_factory.autoenable_created_entities = false;
    try testing.expectEqual(DDS.RETCODE_OK, factory.vtable.as_DomainParticipantFactory(factory.ptr).set_qos(factory_qos));

    const addresses = [_]config_mod.BrokerAddress{try config_mod.BrokerAddress.parse("udp://192.0.2.1:7400")};
    var config = config_mod.Config{};
    config.discovery.broker.enabled = true;
    config.discovery.broker.addresses = &addresses;
    config.discovery.broker.startup = .require_ready;
    const owner: *FactoryOwner = @ptrCast(@alignCast(factory.ptr));
    const allocations = counting.allocations;
    try testing.expectError(error.ParticipantFailed, owner.createParticipant(213, &.{}, null, 0, config, null));
    // No participant stack (transports, discovery, inner factory) was built.
    try testing.expectEqual(allocations, counting.allocations);
    try testing.expectEqual(@as(usize, 0), owner.stacks.items.len);
}

test "zzdds_cft_match_sample: real filter evaluation through the C ABI" {
    const factory = try createFactory(null);
    defer factory.vtable.deinit(factory.ptr);
    const dds_factory = factory.vtable.as_DomainParticipantFactory(factory.ptr);

    const dp = dds_factory.create_participant(204, .{}, null, 0);
    try std.testing.expect(!nil.isNil(dp));
    defer _ = dds_factory.delete_participant(dp);

    const topic = dp.create_topic("CftMatchSampleT", "CftMatchSampleT", .{}, null, 0);
    const cft = dp.create_contentfilteredtopic("CftMatchSampleT_cft", topic, "x = 5", null);
    try std.testing.expect(!nil.isNil(cft));
    defer _ = dp.delete_contentfilteredtopic(cft);
    const cft_handle = cft.vtable.get_c_abi_handle(cft.ptr);

    // A minimal FieldAccessor-shaped C struct resolving only "x", mirroring
    // what a real app (c/shape's ShapeAccessor) supplies for its own fields.
    const Sample = struct {
        x: i64,

        fn get(ctx: ?*anyopaque, field: [*]const u8, field_len: usize, out: *ZzddsFilterValue) callconv(.c) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, field[0..field_len], "x")) {
                out.* = .{ .kind = 1, .i = self.x };
                return true;
            }
            return false;
        }
    };

    const matching = Sample{ .x = 5 };
    try std.testing.expect(zzdds_cft_match_sample(cft_handle, @constCast(&matching), Sample.get));

    const non_matching = Sample{ .x = 6 };
    try std.testing.expect(!zzdds_cft_match_sample(cft_handle, @constCast(&non_matching), Sample.get));
}

const StackLifetimeWatch = struct {
    child: std.mem.Allocator = std.testing.allocator,
    participant: usize = 0,
    owner: usize = 0,
    owner_freed: bool = false,
    discovery: usize = 0,
    stack: usize = 0,
    participant_freed: bool = false,
    discovery_freed: bool = false,
    stack_freed: bool = false,
    fn allocate(ctx: ?*anyopaque, n: usize, alignment: usize) callconv(.c) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        return self.child.rawAlloc(n, std.mem.Alignment.fromByteUnits(alignment), @returnAddress());
    }
    fn resize(ctx: ?*anyopaque, ptr: ?[*]u8, old: usize, n: usize, alignment: usize) callconv(.c) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        return self.child.rawResize(ptr.?[0..old], std.mem.Alignment.fromByteUnits(alignment), n, @returnAddress());
    }
    fn free(ctx: ?*anyopaque, ptr: ?[*]u8, n: usize, alignment: usize) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        const addr = @intFromPtr(ptr);
        if (addr == self.owner) self.owner_freed = true;
        if (addr == self.participant) self.participant_freed = true;
        if (addr == self.discovery) self.discovery_freed = true;
        if (addr == self.stack) self.stack_freed = true;
        self.child.rawFree(ptr.?[0..n], std.mem.Alignment.fromByteUnits(alignment), @returnAddress());
    }
};

// A `set_default_runtime` that got in before the factory's deletion began
// and stores after it cleared the selection: it must not keep the runtime.
test "a runtime selected while the factory is being deleted is let go" {
    const testing = std.testing;
    if (!@import("../runtime/root.zig").poll_backend.supported) return error.SkipZigTest;
    var cfg = ZZDDS.RuntimeConfig.default();
    cfg.mode = .RUNTIME_MODE_MANUAL;
    const rt = try ExecutionRuntimeImpl.create(testing.allocator, &cfg);
    const factory = try createFactory(null);
    const owner: *FactoryOwner = @ptrCast(@alignCast(factory.ptr));
    // The setter's reference, taken before deletion began.
    try testing.expect(owner.lifetime.acquire());
    owner.deinit();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, owner.storeSelection(rt));
    owner.lifetime.release(owner, FactoryOwner.destroy);
    // Only the handle holds it.
    try testing.expectEqual(DDS.RETCODE_OK, rt.toExecutionRuntime().destroy());
}

// Observe reclamation without dereferencing retired storage.
test "C factory stack survives until deferred participant cleanup completes" {
    const testing = std.testing;
    const runtime = @import("../runtime/root.zig");
    if (!runtime.testing.ManualPoll.supported) return error.SkipZigTest;
    var mr: runtime.testing.ManualPoll = undefined;
    try mr.init(testing.allocator);
    defer mr.deinit();
    try runtime.default_registry.global.install(&mr.runtime);
    defer runtime.default_registry.global.clear();
    for ([_]bool{ true, false }) |delete_participant_first| {
        var watch: StackLifetimeWatch = .{};
        const allocator: zidl_bindings.ZidlAllocator = .{ .ctx = &watch, .alloc = StackLifetimeWatch.allocate, .resize = StackLifetimeWatch.resize, .free = StackLifetimeWatch.free };
        const factory = try createFactory(&allocator);
        const dp = factory.create_participant_ex(211, .{}, null, 0, ZZDDS.DomainParticipantConfig.default());
        try testing.expect(!nil.isNil(dp));
        const owner: *FactoryOwner = @ptrCast(@alignCast(factory.ptr));
        const stack = owner.stacks.items[0];
        const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
        watch.owner = @intFromPtr(owner);
        watch.participant = @intFromPtr(p);
        watch.discovery = @intFromPtr(stack.discovery);
        watch.stack = @intFromPtr(stack);
        // A second deferred participant keeps the outer owner alive after
        // the watched participant's own stack has finished cleanup.
        const second = factory.create_participant_ex(212, .{}, null, 0, ZZDDS.DomainParticipantConfig.default());
        try testing.expect(!nil.isNil(second));
        const second_impl: *DomainParticipantImpl = @ptrCast(@alignCast(second.ptr));
        var second_traversal: listener_lane.Traversal = .{};
        second_traversal.begin(&second_impl.listener_group);
        try testing.expect(second_traversal.counted);
        var traversal: listener_lane.Traversal = .{};
        traversal.begin(&p.listener_group);
        try testing.expect(traversal.counted);
        const dds = factory.vtable.as_DomainParticipantFactory(factory.ptr);
        const rc = if (delete_participant_first) dds.delete_participant(dp) else DDS.RETCODE_OK;
        const pending_users = if (delete_participant_first) stack.factory.attached_users else 1;
        factory.vtable.deinit(factory.ptr);
        // Capture before ending the traversal: deletion has returned, but its
        // participant teardown cannot run until that traversal finishes.
        const owner_freed_early = watch.owner_freed;
        const participant_freed_early = watch.participant_freed;
        const discovery_freed_early = watch.discovery_freed;
        const stack_freed_early = watch.stack_freed;
        traversal.end();
        while (true) {
            const result = try mr.runtime.drive(64, 0);
            if (result.turns == 0) break;
        }
        const owner_freed_after_first = watch.owner_freed;
        second_traversal.end();
        while (true) {
            const result = try mr.runtime.drive(64, 0);
            if (result.turns == 0) break;
        }
        try testing.expectEqual(DDS.RETCODE_OK, rc);
        try testing.expectEqual(@as(u32, 1), pending_users);
        try testing.expect(!owner_freed_after_first);
        try testing.expect(!owner_freed_early);
        try testing.expect(!participant_freed_early);
        try testing.expect(!discovery_freed_early);
        try testing.expect(!stack_freed_early);
        try testing.expect(watch.owner_freed);
        try testing.expect(watch.participant_freed);
        try testing.expect(watch.discovery_freed);
        try testing.expect(watch.stack_freed);
    }
}

test "stack cleanup waits for a traversal's enclosing ingress or timer turn" {
    const testing = std.testing;
    const runtime = @import("../runtime/root.zig");
    if (!runtime.testing.ManualPoll.supported) return error.SkipZigTest;
    var mr: runtime.testing.ManualPoll = undefined;
    try mr.init(testing.allocator);
    defer mr.deinit();
    try runtime.default_registry.global.install(&mr.runtime);
    defer runtime.default_registry.global.clear();
    for ([_]bool{ false, true }) |ingress| {
        for ([_]bool{ false, true }) |help_final| {
            var watch: StackLifetimeWatch = .{};
            const allocator: zidl_bindings.ZidlAllocator = .{ .ctx = &watch, .alloc = StackLifetimeWatch.allocate, .resize = StackLifetimeWatch.resize, .free = StackLifetimeWatch.free };
            const factory = try createFactory(&allocator);
            watch.owner = @intFromPtr(factory.ptr);
            const dp = factory.create_participant_ex(213, .{}, null, 0, ZZDDS.DomainParticipantConfig.default());
            try testing.expect(!nil.isNil(dp));
            const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
            const Probe = struct {
                request: runtime.Request = .init(run),
                participant: *DomainParticipantImpl,
                factory: ZZDDS.DomainParticipantFactory,
                watch: *StackLifetimeWatch,
                help_final: bool,
                helped: bool = true,
                freed_early: bool = false,
                fn groupFinished(group: *listener_lane.Group) bool {
                    return group.rest == null;
                }
                fn run(req: *runtime.Request, turn: *runtime.Turn) runtime.Outcome {
                    const self: *@This() = @fieldParentPtr("request", req);
                    var traversal: listener_lane.Traversal = .{};
                    traversal.begin(&self.participant.listener_group);
                    self.factory.vtable.deinit(self.factory.ptr);
                    traversal.end();
                    // Let group completion run before this enclosing turn
                    // ends, or let it run afterwards: both orders must work.
                    if (self.help_final) self.helped = turn.runtime.helpUntil(turn.now_ns + std.time.ns_per_s, &self.participant.listener_group, groupFinished);
                    self.freed_early = self.watch.owner_freed;
                    return .done;
                }
            };
            var probe: Probe = .{ .participant = p, .factory = factory, .watch = &watch, .help_final = help_final };
            try mr.runtime.submitInternal(if (ingress) &p.ingress else &p.timers, &probe.request);
            while (true) {
                const result = try mr.runtime.drive(64, 0);
                if (result.turns == 0) break;
            }
            try testing.expect(probe.helped);
            try testing.expect(!probe.freed_early);
            try testing.expect(watch.owner_freed);
        }
    }
}
