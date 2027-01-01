//! PublisherImpl — DCPS Publisher implementation.
//!
//! A Publisher groups DataWriters under a common QoS policy and provides
//! coherent-change semantics (begin/end_coherent_changes with a nesting
//! counter and a two-phase end-of-coherent-set flush; see vtBeginCoherent /
//! vtEndCoherent below).
//!
//! Entity lifecycle:
//!   create_datawriter   → allocates DataWriterImpl + ProtocolWriter via participant cbs
//!   delete_datawriter   → destroys DataWriterImpl + retracts from discovery via participant cbs

const std = @import("std");
const DDS = @import("zzdds_generated").DDS;
const nil = @import("nil.zig");
const proto = @import("../protocol/interface.zig");
const writer_mod = @import("writer.zig");
const topic_mod = @import("topic.zig");
const key_value = @import("key_value.zig");
const qos_change = @import("qos_change.zig");
const qos_match = @import("qos_match.zig");
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const extensions_mod = @import("../c_abi/extensions.zig");
const waitset = @import("waitset.zig");
const Mutex = @import("../util/mutex.zig").Mutex;
const DefaultQos = @import("default_qos.zig").DefaultQos;
const time_mod = @import("../util/time.zig");
const Hook = @import("../runtime/core.zig").Hook;
const ListenerGroup = @import("listener_lane.zig").Group;
const Runtime = @import("../runtime/core.zig").Runtime;
const c_abi_handle = @import("../util/c_abi_handle.zig");
const listener_box_mod = @import("../util/listener_box.zig");
const listener_lane = @import("listener_lane.zig");
const ListenerBox = listener_box_mod.ListenerBox;
const listener_fallback = @import("../util/listener_fallback.zig");
const EntityQuiesce = @import("../util/entity_quiesce.zig").EntityQuiesce;
const participant_mod = @import("participant.zig");
const config_mod = @import("../config/schema.zig");
const generated_config_mod = @import("../config/generated.zig");

/// Callbacks from the owning DomainParticipant, supplied at construction time.
/// All function pointers must remain valid for the lifetime of the PublisherImpl.
pub const ParticipantCbs = struct {
    ctx: *anyopaque,

    /// The key projection registered for `type_name`
    /// (`TypeSupport.key_projection`), with a reference the new endpoint
    /// releases as it is freed; null if none, and for participants that have
    /// no type registry.
    key_projection: ?*const fn (ctx: *anyopaque, type_name: []const u8) ?key_value.KeyProjection = null,

    /// Entity::enable()'s "factory not enabled" precondition (spec: can't
    /// enable a child before its own factory entity). Reads the owning
    /// DomainParticipantImpl's `enabled` flag.
    is_participant_enabled: *const fn (ctx: *anyopaque) bool,

    /// Takes the reference a new DataWriter holds on its Topic; null when the
    /// Topic is not this participant's.
    retain_topic: *const fn (ctx: *anyopaque, topic: *anyopaque) ?topic_mod.TopicUse,

    /// Allocate and start an RTPS ProtocolWriter for a topic.
    /// Called on create_datawriter; the returned ProtocolWriter is owned by
    /// the DataWriterImpl. `topic` is the Topic whose TOPIC_DATA it
    /// announces, retained by the writer for its life.
    create_proto_writer: *const fn (
        ctx: *anyopaque,
        topic: ?*topic_mod.TopicImpl,
        topic_name: []const u8,
        type_name: []const u8,
        qos: DDS.DataWriterQos,
        presentation: DDS.PresentationQosPolicy,
        publication_handle: *DDS.InstanceHandle_t,
        guid: *proto.Guid,
    ) anyerror!proto.ProtocolWriter,

    /// Tear down the ProtocolWriter identified by handle.
    /// Called on delete_datawriter.
    destroy_proto_writer: *const fn (ctx: *anyopaque, handle: DDS.InstanceHandle_t) void,

    /// Register an incompatible-QoS notification callback for a writer.
    /// Called once per DataWriter after create_proto_writer succeeds.
    /// Participant stores the callback and invokes it when a discovered reader's
    /// QoS is incompatible with this writer's offered QoS.
    register_incompat_qos: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque, policy_id: i32) void,
    ) void,

    /// Register a publication-matched notification callback for a writer.
    /// Participant calls this when a remote DataReader matches or unmatches.
    register_matched_notify: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque) void,
    ) void,

    /// Have discovery prepare the announcements of the writers identified
    /// by handles, with this Publisher's partitions, GROUP_DATA and
    /// presentation:
    /// reserve what announcing each and later disposing of it needs. Skips
    /// a writer that has one with them prepared already. All or none:
    /// fails changing nothing. Called for a writer at creation, before it
    /// joins this Publisher, and for all of them when the partitions,
    /// GROUP_DATA or presentation change.
    prepare_writers: *const fn (ctx: *anyopaque, handles: []const DDS.InstanceHandle_t, publisher_handle: DDS.InstanceHandle_t, partition_names: []const []const u8, group_data: []const u8, presentation: DDS.PresentationQosPolicy) anyerror!void,

    /// `prepare_writers`, for the writer identified by handle and its new
    /// QoS, before the change takes effect.
    prepare_writer_qos: *const fn (ctx: *anyopaque, handle: DDS.InstanceHandle_t, publisher_handle: DDS.InstanceHandle_t, qos: *const DDS.DataWriterQos) anyerror!void,

    /// Announce the writer identified by handle, prepared already, to the
    /// discovery layer, or announce it again once its announcement changed.
    /// Called after register_incompat_qos so that
    /// synchronous discovery callbacks (e.g. DirectDiscovery) fire with the
    /// incompat callback already set.
    announce_writer: *const fn (ctx: *anyopaque, handle: DDS.InstanceHandle_t) void,

    /// Clock passed to DataWriterImpl for DEADLINE and LIVELINESS interval timers.
    timer_clock: time_mod.Clock,

    /// Given to each DataWriterImpl: run when something may fall due sooner than
    /// the participant's timer checks are armed for.
    timers_changed: ?Hook = null,
    /// Given to each DataWriterImpl, for `get_matched_subscription_data`.
    matched_subscription_data: ?writer_mod.MatchedSubscriptionData = null,

    /// The participant's listener group on a shared runtime: each
    /// DataWriterImpl runs its listeners on its own context in it. Null runs them
    /// inline.
    listener_group: ?*ListenerGroup = null,

    /// Register a timer-check callback (DEADLINE + LIVELINESS) for a writer.
    /// Called once per DataWriter after create_proto_writer succeeds.
    /// quiesce_acquire/quiesce_release let checkTimers() hold the writer's
    /// EntityQuiesce reference across its own unlock-then-dispatch window --
    /// see DataWriterImpl.quiesceAcquireFn's doc comment.
    register_timer_notify: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque, now_ns: i64) void,
        next_due_fn: *const fn (notify_ctx: *anyopaque) ?i64,
        quiesce_acquire: *const fn (notify_ctx: *anyopaque) bool,
        quiesce_release: *const fn (notify_ctx: *anyopaque) void,
    ) void,

    /// Register a liveliness-assert callback for a writer.
    /// Called by participant.assert_liveliness() to propagate to all writers.
    register_liveliness_assert: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        assert_fn: *const fn (notify_ctx: *anyopaque) void,
    ) void,

    /// Register a last-assertion-timestamp getter for a writer. Read by
    /// checkTimers()'s WLP driver (RTPS §8.7.2.2.3) to decide whether a
    /// MANUAL_BY_PARTICIPANT writer was asserted since the last periodic
    /// check.
    register_liveliness_query: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        last_assert_ns: *const fn (notify_ctx: *anyopaque) i64,
    ) void,
};

pub const PublisherImpl = struct {
    alloc: std.mem.Allocator,
    participant: DDS.DomainParticipant,
    cbs: ParticipantCbs,
    /// Replaced under `qos_mu`, and read under it: its partitions, and its
    /// PRESENTATION through `presentationQos`, which may change until the
    /// Publisher is enabled.
    qos: DDS.PublisherQos,
    /// Orders a QoS change against the writers' preparations, so none is
    /// prepared with partitions replaced meanwhile.
    qos_mu: Mutex = .{},
    /// Entity::enable() state. Seeded by vtCreatePublisher (participant.zig)
    /// from the owning participant's `qos.entity_factory.autoenable_created_entities`
    /// -- NOT from this Publisher's own `qos.entity_factory`, which instead
    /// governs whether *this Publisher's* future DataWriters start enabled.
    enabled: std.atomic.Value(bool),
    listener_box: *ListenerBox(DDS.PublisherListener),
    /// Replaced registrations whose callbacks may still be running.
    retired_listeners: listener_box_mod.Retired(DDS.PublisherListener) = .{},
    /// Guards `listener_box` swaps/acquires only — never held across a
    /// dispatch or any other call (see listener_box.zig).
    listener_mu: Mutex = .{},
    /// See `writer.zig`'s matching field: `resolveWriterFallback` (called
    /// from a discovery/timer thread) reads it while an application
    /// `set_listener` may be writing it, so both go through
    /// `@atomicLoad`/`@atomicStore` `.monotonic`; initialisers stay plain.
    listener_mask: DDS.StatusMask,
    instance_handle: DDS.InstanceHandle_t,
    status_changes: DDS.StatusMask,
    status_cond: ?*waitset.StatusConditionImpl,

    default_dw_qos: DefaultQos(DDS.DataWriterQos),

    /// Active DataWriter instances owned by this publisher; guarded by `mu`.
    writers: std.ArrayListUnmanaged(*writer_mod.DataWriterImpl),
    mu: Mutex,
    /// The wait_for_acknowledgments calls in progress, which `deinit`
    /// settles ALREADY_DELETED, and whether it has. Guarded by `mu`.
    ack_waiters: std.ArrayListUnmanaged(*proto.ack_wait.Waiter) = .empty,
    ack_waits_closed: bool = false,

    /// Nesting counter for begin/end_coherent_changes.  The coherent set on the
    /// underlying writers is opened at depth 0→1 and closed at depth 1→0.
    coherent_depth: u32,
    /// True while suspend_publications is in effect.  Tracked separately from
    /// coherent_active on the writers so that end_coherent_changes can re-open
    /// the suspension window after flushing the coherent set.
    suspend_active: bool,
    /// Shared group sequence number counter advanced across all writers during
    /// begin/end_coherent_changes.  Passed by pointer to each writer's endCoherentSet
    /// so that multiple writers in the same GROUP_PRESENTATION coherent set receive
    /// globally unique, write-ordered GSNs rather than independent per-writer sequences.
    group_seq_num_counter: i64,

    /// One box for the whole object, shared across every interface view
    /// (Publisher, Entity) — see `views` below and
    /// `zidl/docs/design/binding-c-abi-identity.md`.
    c_abi: c_abi_handle.CachedCAbiHandle = .{},

    /// Deferred teardown, like DataWriterImpl's. A DataWriterImpl holds a
    /// reference on its parent PublisherImpl for its whole (possibly
    /// quiesce-deferred) lifetime, so `resolveWriterFallback` -- reached
    /// from a writer's discovery-driven `notifyPublicationMatched` after
    /// `participant.mu` is released -- can never read a freed PublisherImpl
    /// even if `delete_publisher` races it (DDS 1.4 listener-fallback chain).
    quiesce: EntityQuiesce = .{},

    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        participant: DDS.DomainParticipant,
        cbs: ParticipantCbs,
        qos_defaults: config_mod.QosDefaults,
        qos: DDS.PublisherQos,
        listener: DDS.PublisherListener,
        mask: DDS.StatusMask,
        handle: DDS.InstanceHandle_t,
    ) !*Self {
        // Owns `listener` from here, installed or not: a failure drops the
        // box's hold, which releases it.
        const listener_box = try ListenerBox(DDS.PublisherListener).adopt(alloc, listener);
        errdefer listener_box.releaseHold(alloc);
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .participant = participant,
            .cbs = cbs,
            .qos = .{},
            .enabled = .init(true),
            .listener_box = undefined,
            .listener_mask = mask,
            .instance_handle = handle,
            .status_changes = 0,
            .status_cond = null,
            // The DDS RELIABILITY QoS default: a writer blocks up to 100 ms.
            .default_dw_qos = .{ .value = .{ .reliability = .{ .max_blocking_time = .{ .sec = 0, .nanosec = 100 * std.time.ns_per_ms } } } },
            .writers = .empty,
            .mu = .{},
            .coherent_depth = 0,
            .suspend_active = false,
            .group_seq_num_counter = 0,
        };
        errdefer alloc.destroy(self);
        self.listener_box = listener_box;
        self.qos = try qos.clone(alloc);
        errdefer self.qos.deinit(alloc);
        // See config/generated.zig's applyQosDefaults doc comment: this is the
        // one place a config-file QosDefaults value reaches get_default_datawriter_qos().
        generated_config_mod.applyQosDefaults(&self.default_dw_qos.value, &qos_defaults);
        const sc = try waitset.StatusConditionImpl.init(alloc, self.toEntity(), getStatusFn);
        self.status_cond = sc;
        return self;
    }

    /// Drops this publisher's own quiesce reference; `reallyDeinit` runs
    /// immediately unless a child DataWriterImpl (or an in-flight fallback
    /// dispatch) still holds one, in which case that release runs it.
    pub fn deinit(self: *Self) void {
        self.quiesce.close();
        // Tear owned DataWriters down synchronously first: each w.deinit()
        // drops the lifetime ref it holds on us (writer.zig init), so by
        // beginTeardown the only refs left are our own "alive" one and any
        // still-in-flight fallback dispatch -- which is exactly what should
        // keep us alive past this call. Writers still here go as the
        // participant is torn down, its discovery and reception already
        // stopped, so they unregister nothing: a deletion while it runs
        // (`deleteWriters`) has taken them first.
        self.closeAckWaits();
        for (self.writers.items) |w| self.destroyWriter(w);
        self.writers.clearRetainingCapacity();
        self.c_abi.retire();
        if (self.status_cond) |sc| sc.c_abi.retire();
        self.quiesce.beginTeardown(self, reallyDeinit);
    }

    /// `*anyopaque` variants for the DataWriterImpl lifetime-ref and
    /// participant.zig's fallback path (see DataWriterImpl.quiesceAcquireFn).
    pub fn quiesceAcquireFn(ctx: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.quiesce.acquire();
    }
    pub fn quiesceReleaseFn(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.quiesce.release(self, reallyDeinit);
    }

    fn reallyDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.retired_listeners.deinit(self.alloc);
        self.listener_box.releaseHold(self.alloc);
        if (self.status_cond) |sc| sc.deinit();
        self.c_abi.free(self.alloc);
        // Owned DataWriters were torn down synchronously in deinit(); the list
        // is empty here.
        self.writers.deinit(self.alloc);
        std.debug.assert(self.ack_waiters.items.len == 0);
        self.ack_waiters.deinit(self.alloc);
        self.qos.deinit(self.alloc);
        self.default_dw_qos.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    pub fn toDDSPublisher(self: *Self) DDS.Publisher {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn toEntity(self: *Self) DDS.Entity {
        return .{ .ptr = self, .vtable = &entity_vtable };
    }

    // ── Entity vtable ─────────────────────────────────────────────────────────

    pub const entity_vtable = DDS.Entity.Vtable{
        .enable = vtEnable,
        .get_statuscondition = vtGetStatusCond,
        .get_status_changes = vtGetStatusChanges,
        .get_instance_handle = vtGetHandle,
        .deinit = vtDeinit,
        .get_c_abi_handle = vtGetCAbiHandle,
        .get_allocator = vtGetAllocator,
    };

    // ── DDS.Publisher vtable ──────────────────────────────────────────────────

    pub const vtable = DDS.Publisher.Vtable{
        .enable = vtEnable,
        .get_statuscondition = vtGetStatusCond,
        .get_status_changes = vtGetStatusChanges,
        .get_instance_handle = vtGetHandle,
        .create_datawriter = vtCreateDataWriter,
        .delete_datawriter = vtDeleteDataWriter,
        .lookup_datawriter = vtLookupDataWriter,
        .delete_contained_entities = vtDeleteContained,
        .set_qos = vtSetQos,
        .get_qos = vtGetQos,
        .set_listener = vtSetListener,
        .get_listener = vtGetListener,
        .suspend_publications = vtSuspendPublications,
        .resume_publications = vtResumePublications,
        .begin_coherent_changes = vtBeginCoherent,
        .end_coherent_changes = vtEndCoherent,
        .wait_for_acknowledgments = vtWaitForAck,
        .get_participant = vtGetParticipant,
        .set_default_datawriter_qos = vtSetDefaultDwQos,
        .get_default_datawriter_qos = vtGetDefaultDwQos,
        .copy_from_topic_qos = vtCopyFromTopicQos,
        .deinit = vtDeinit,
        .get_c_abi_handle = vtGetCAbiHandle,
        .get_allocator = vtGetAllocator,
        .as_Entity = vtAsEntity,
    };

    /// One `CAbiViews` value for the whole object (see `zidl_bindings.unboxAsView`).
    /// One `CAbiViews` value for the whole object, covering Entity,
    /// Publisher and (via `extensions.zig`'s `publisher_vtable`, sharing this
    /// same `c_abi` field) zzdds::Publisher. See `DataWriterImpl.views`.
    pub const views = ZZDDS.Publisher.CAbiViews{
        .base = .{
            .base = .{ .flat_vtable = &entity_vtable },
            .flat_vtable = &vtable,
        },
        .flat_vtable = &extensions_mod.publisher_vtable,
    };

    fn vtGetCAbiHandle(ctx: *anyopaque) *anyopaque {
        const self = cast(ctx);
        return self.c_abi.get(self.alloc, ctx, &views);
    }

    fn vtGetAllocator(ctx: *anyopaque) std.mem.Allocator {
        return cast(ctx).alloc;
    }

    fn vtAsEntity(ctx: *anyopaque) DDS.Entity {
        return .{ .ptr = ctx, .vtable = &entity_vtable };
    }

    fn vtEnable(ctx: *anyopaque) DDS.ReturnCode_t {
        const self = cast(ctx);
        if (self.enabled.load(.acquire)) return DDS.RETCODE_OK;
        if (!self.cbs.is_participant_enabled(self.cbs.ctx)) return DDS.RETCODE_PRECONDITION_NOT_MET;
        self.enabled.store(true, .release);
        return DDS.RETCODE_OK;
    }

    /// NOT_ENABLED precondition, mirroring participant.zig's identical helper.
    fn checkEnabledPrecondition(self: *Self) DDS.ReturnCode_t {
        return if (self.enabled.load(.acquire)) DDS.RETCODE_OK else DDS.RETCODE_NOT_ENABLED;
    }

    /// PRESENTATION, read under `qos_mu`: `set_qos` replaces the whole QoS,
    /// and may change PRESENTATION until the Publisher is enabled.
    fn presentationQos(self: *Self) DDS.PresentationQosPolicy {
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        return self.qos.presentation;
    }

    fn vtGetStatusCond(ctx: *anyopaque) DDS.StatusCondition {
        const self = cast(ctx);
        if (self.status_cond) |sc| return sc.toDDSStatusCondition();
        return nil.nil_status_condition;
    }

    fn vtGetStatusChanges(ctx: *anyopaque) DDS.StatusMask {
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        return self.status_changes;
    }

    fn vtGetHandle(ctx: *anyopaque) DDS.InstanceHandle_t {
        return cast(ctx).instance_handle;
    }

    fn vtCreateDataWriter(
        ctx: *anyopaque,
        a_topic: DDS.Topic,
        qos: *const DDS.DataWriterQos,
        a_listener: ?*const DDS.DataWriterListener,
        mask: DDS.StatusMask,
    ) DDS.DataWriter {
        const listener = writer_mod.listenerExFromBase(if (a_listener) |l| l.* else DDS.noop_DataWriterListener);
        return cast(ctx).createDataWriter(a_topic, qos, listener, mask);
    }

    /// create_datawriter with an extended listener, which is what the writer
    /// stores either way. Backs both DDS create_datawriter (listener widened)
    /// and zzdds::Publisher::create_datawriter_ex. The listener is installed
    /// before the writer announces itself or matches a remote reader, so no
    /// status change during creation can reach an empty listener.
    pub fn createDataWriter(
        self: *Self,
        a_topic: DDS.Topic,
        qos: *const DDS.DataWriterQos,
        listener: ZZDDS.DataWriterListenerEx,
        mask: DDS.StatusMask,
    ) DDS.DataWriter {
        // `listener` is this operation's, installed or not: released on a
        // failure before `finishDataWriter` takes it over.
        var listener_given = true;
        defer if (listener_given) listener_box_mod.releaseGiven(listener);
        var traversal: listener_lane.Traversal = .{};
        traversal.begin(self.cbs.listener_group);
        defer traversal.end();
        if (self.cbs.listener_group != null and !traversal.counted) return nil.nil_datawriter;

        // NOT gated on this Publisher's own enabled state -- create_datawriter
        // must work on a disabled Publisher (nested disabled trees are how
        // autoenable_created_entities=false is meant to be used: build
        // everything disabled, then enable() top-down). The new writer's OWN
        // enabled state (below) is independently governed by this Publisher's
        // qos.entity_factory, regardless of whether the Publisher itself is
        // currently enabled.
        const parts = self.createProtoWriter(a_topic, qos) catch return nil.nil_datawriter;
        listener_given = false;
        return self.finishDataWriter(a_topic, qos, listener, mask, parts);
    }

    /// The protocol writer of a DataWriter under construction; see
    /// `createProtoWriter`.
    pub const ProtoWriterParts = struct {
        pw: proto.ProtocolWriter,
        publication_handle: DDS.InstanceHandle_t,
        guid: proto.Guid,
        topic_use: topic_mod.TopicUse,
        /// The representation it writes and offers (`qos_match.writerOffer`).
        representation: i16,
    };

    /// First step of `createDataWriter`: creates the protocol writer, which
    /// joins the participant's active writers. Discovery does not match it
    /// until `finishDataWriter` has registered its matched notify. Separate
    /// so tests can deliver discovery between the two steps.
    pub fn createProtoWriter(self: *Self, a_topic: DDS.Topic, qos: *const DDS.DataWriterQos) !ProtoWriterParts {
        if (!qos_change.consistent(DDS.DataWriterQos, qos)) return error.InconsistentPolicy;
        // First, before `a_topic` is read: it may not be this participant's.
        const topic_use = self.cbs.retain_topic(self.cbs.ctx, a_topic.ptr) orelse return error.TopicOfAnotherParticipant;
        errdefer topic_use.abandon();
        var proto_qos = qos.*;
        var offer = [1]i16{0};
        if (comptime @import("build_options").xtypes) {
            // Decided once, as DATA_REPRESENTATION cannot change: its own first
            // entry, else its Topic's (DDS-XTypes 1.3 §7.6.3.1.1). The protocol
            // writer announces it alone.
            const own = qos.data_representation.value;
            const own_ids: []const i16 = if (own._buffer) |b| b[0..own._length] else &.{};
            offer[0] = if (topic_use.topicImpl()) |t| t.representationOffer(own_ids) else qos_match.writerOffer(own_ids, &.{});
            if (!qos_match.encodable(offer[0])) return error.UnsupportedRepresentation;
            proto_qos.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &offer, ._release = false };
        }
        var parts: ProtoWriterParts = .{ .pw = undefined, .publication_handle = DDS.HANDLE_NIL, .guid = undefined, .topic_use = topic_use, .representation = offer[0] };
        parts.pw = try self.cbs.create_proto_writer(
            self.cbs.ctx,
            topic_use.topicImpl(),
            a_topic.get_name(),
            a_topic.get_type_name(),
            proto_qos,
            self.presentationQos(),
            &parts.publication_handle,
            &parts.guid,
        );
        // Before the writer is published, so a writer whose announcement
        // cannot be reserved is never created.
        self.prepareDataWriter(parts.publication_handle) catch |err| {
            self.cbs.destroy_proto_writer(self.cbs.ctx, parts.publication_handle);
            return err;
        };
        return parts;
    }

    /// Second step of `createDataWriter`: wraps the protocol writer in a
    /// DataWriterImpl, registers its participant callbacks and announces it
    /// (which matches it). Destroys the protocol writer on failure.
    pub fn finishDataWriter(
        self: *Self,
        a_topic: DDS.Topic,
        qos: *const DDS.DataWriterQos,
        listener: ZZDDS.DataWriterListenerEx,
        mask: DDS.StatusMask,
        parts: ProtoWriterParts,
    ) DDS.DataWriter {
        var traversal: listener_lane.Traversal = .{};
        traversal.begin(self.cbs.listener_group);
        defer traversal.end();
        if (self.cbs.listener_group != null and !traversal.counted) {
            self.cbs.destroy_proto_writer(self.cbs.ctx, parts.publication_handle);
            parts.topic_use.abandon();
            listener_box_mod.releaseGiven(listener);
            return nil.nil_datawriter;
        }

        const pw = parts.pw;
        const publication_handle = parts.publication_handle;
        const guid = parts.guid;
        const dw = writer_mod.DataWriterImpl.init(
            self.alloc,
            a_topic,
            self.toDDSPublisher(),
            pw,
            qos.*,
            listener,
            mask,
            publication_handle,
            guid,
            self.cbs.timer_clock,
        ) catch {
            self.cbs.destroy_proto_writer(self.cbs.ctx, publication_handle);
            parts.topic_use.abandon();
            return nil.nil_datawriter;
        };
        dw.topic_use = parts.topic_use;
        dw.representation = parts.representation;
        dw.timers_changed = self.cbs.timers_changed;
        dw.matched_subscription_data = self.cbs.matched_subscription_data;
        if (self.cbs.key_projection) |f| dw.key_projection = f(self.cbs.ctx, a_topic.get_type_name());
        if (self.cbs.listener_group) |g| dw.listeners.attach(g);
        self.cbs.register_incompat_qos(
            self.cbs.ctx,
            publication_handle,
            dw,
            writer_mod.DataWriterImpl.notifyIncompatibleQos,
        );
        self.cbs.register_matched_notify(
            self.cbs.ctx,
            publication_handle,
            dw,
            writer_mod.DataWriterImpl.notifyPublicationMatched,
        );
        self.cbs.register_timer_notify(
            self.cbs.ctx,
            publication_handle,
            dw,
            writer_mod.DataWriterImpl.checkTimersFn,
            writer_mod.DataWriterImpl.nextTimerDueFn,
            writer_mod.DataWriterImpl.quiesceAcquireFn,
            writer_mod.DataWriterImpl.quiesceReleaseFn,
        );
        self.cbs.register_liveliness_assert(
            self.cbs.ctx,
            publication_handle,
            dw,
            writer_mod.DataWriterImpl.assertLivelinessFn,
        );
        self.cbs.register_liveliness_query(
            self.cbs.ctx,
            publication_handle,
            dw,
            writer_mod.DataWriterImpl.livelinessLastNsFn,
        );
        // Direct ProtocolWriter registration (not routed through ParticipantCbs
        // like the callbacks above; the reader-match callback is installed by
        // DataWriterImpl.init, before matched_notify exposes `dw` to
        // discovery). This signal is purely RTPS-internal
        // (AckNack/Heartbeat correlation), unlike matched_notify which needs
        // SEDP bookkeeping in the participant's active_writers map.
        pw.setProtocolReadyCallback(.{
            .ctx = dw,
            .on_ready = writer_mod.DataWriterImpl.notifyReaderProtocolReady,
            // Belt-and-braces, not a fix for a reachable bug here today:
            // handleAckNack's own direct fire keeps participant.mu held
            // for its whole dispatch, so `dw` can't be concurrently freed
            // there. But onParticipantLost's writer-sweep resolves `dw`
            // from this same registration *after* releasing participant.mu
            // (see participant.zig's ParticipantLostFire firing loop), so
            // `dw` needs the same pin the reader side needs for real. See
            // protocol/interface.zig's ProtocolReadyCallback doc comment.
            .quiesce_acquire = writer_mod.DataWriterImpl.quiesceAcquireFn,
            .quiesce_release = writer_mod.DataWriterImpl.quiesceReleaseFn,
        });
        // Entity::enable() (ENTITY_FACTORY QoS): this Publisher's own
        // qos.entity_factory governs whether ITS DataWriters start enabled.
        // A disabled writer skips the outbound SEDP announcement entirely --
        // announceDataWriter() runs later, from writer.zig's vtEnable, once
        // the app calls enable() on it. Everything else above (proto writer,
        // matched/incompat/timer/liveliness registration) is real, harmless
        // local bookkeeping that only ever *reacts* to a remote peer's own
        // announcement -- with no outbound announcement of our own, no peer
        // can discover this writer to trigger any of it. (Verified by the
        // discovery-level test added alongside this change -- see
        // test/dcps/mock_loopback_test.zig.) Also gated on this Publisher's
        // own current enabled state (PR #91 Greptile finding): a disabled
        // Publisher with the (spec-default) true QoS must not produce an
        // already-enabled DataWriter that could announce/match before its
        // own parent is operational.
        self.qos_mu.lock();
        dw.enabled.store(self.enabled.load(.acquire) and self.qos.entity_factory.autoenable_created_entities, .release);
        // Held until creation returns: once the writer is in the Publisher,
        // a callback the announcement's matches raise may delete it, and
        // creation then returns nil rather than a freed writer.
        _ = dw.acquireQuiesce();
        defer dw.releaseQuiesce();
        // Joins this Publisher before it is announced, so a failed append
        // announces nothing, and a callback the announcement's matches raise
        // gets a writer delete_datawriter can find. Prepared again first,
        // under `qos_mu`: a partition change since `createProtoWriter`
        // prepared it did not find it, so this prepares it with what that
        // change set (nothing, without one), and a later change finds it.
        const joined = joined: {
            defer self.qos_mu.unlock();
            self.prepareDataWritersLocked(&.{publication_handle}, &self.qos) catch break :joined false;
            self.mu.lock();
            defer self.mu.unlock();
            self.writers.append(self.alloc, dw) catch break :joined false;
            break :joined true;
        };
        if (!joined) {
            self.cbs.destroy_proto_writer(self.cbs.ctx, publication_handle);
            dw.deinit();
            return nil.nil_datawriter;
        }
        if (dw.enabled.load(.acquire)) self.announceDataWriter(publication_handle);
        if (dw.quiesce.tearingDown()) return nil.nil_datawriter;
        return dw.toDDSDataWriter();
    }

    /// Prepares the writer's announcement with this Publisher's current
    /// partitions, GROUP_DATA and presentation (see
    /// ParticipantCbs.prepare_writers).
    fn prepareDataWriter(self: *Self, publication_handle: DDS.InstanceHandle_t) !void {
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        try self.prepareDataWritersLocked(&.{publication_handle}, &self.qos);
    }

    /// `prepareDataWriter` for `handles`, with the partitions, GROUP_DATA
    /// and presentation of `qos`. With `qos_mu` held.
    fn prepareDataWritersLocked(self: *Self, handles: []const DDS.InstanceHandle_t, qos: *const DDS.PublisherQos) !void {
        const pname_seq = &qos.partition.name;
        const pname_count: u32 = if (pname_seq._buffer != null) pname_seq._length else 0;
        var pname_buf: [64][]const u8 = undefined;
        const pname_slice = pname_buf[0..@min(pname_count, pname_buf.len)];
        if (pname_seq._buffer) |b| for (pname_slice, 0..) |*s, i| {
            s.* = std.mem.span(b[i]);
        };
        try self.cbs.prepare_writers(self.cbs.ctx, handles, self.instance_handle, pname_slice, groupDataOf(qos), qos.presentation);
    }

    /// The GROUP_DATA bytes of `qos`, borrowed.
    fn groupDataOf(qos: *const DDS.PublisherQos) []const u8 {
        const g = qos.group_data.value._buffer orelse return &.{};
        return g[0..qos.group_data.value._length];
    }

    /// Has the writer `publication_handle`'s announcement prepared with its
    /// new `qos`, before the change takes effect: see
    /// ParticipantCbs.prepare_writer_qos.
    pub fn prepareDataWriterQos(self: *Self, publication_handle: DDS.InstanceHandle_t, qos: *const DDS.DataWriterQos) !void {
        try self.cbs.prepare_writer_qos(self.cbs.ctx, publication_handle, self.instance_handle, qos);
    }

    /// The outbound SEDP publication announcement -- the one part of
    /// create_datawriter's discovery wiring that's actually deferred while a
    /// writer is disabled (see vtCreateDataWriter and writer.zig's vtEnable,
    /// which calls this directly once the app enables the writer). Cannot
    /// fail: `prepareDataWriter` reserved what it needs.
    pub fn announceDataWriter(self: *Self, publication_handle: DDS.InstanceHandle_t) void {
        self.cbs.announce_writer(self.cbs.ctx, publication_handle);
    }

    fn vtDeleteDataWriter(ctx: *anyopaque, a_datawriter: DDS.DataWriter) DDS.ReturnCode_t {
        const self = cast(ctx);
        const w = found: {
            self.mu.lock();
            defer self.mu.unlock();
            for (self.writers.items, 0..) |w, i| {
                if (w.toDDSDataWriter().ptr == a_datawriter.ptr) {
                    // PRECONDITION_NOT_MET if the writer has outstanding
                    // write-loans -- check before touching anything.
                    const precondition = w.checkDeletePrecondition();
                    if (precondition != DDS.RETCODE_OK) return precondition;
                    _ = self.writers.swapRemove(i);
                    break :found w;
                }
            }
            return DDS.RETCODE_BAD_PARAMETER;
        };
        // Torn down without `mu`: deinit waits for a running listener,
        // which may call back into this Publisher.
        self.deleteWriter(w);
        return DDS.RETCODE_OK;
    }

    /// Deletes a writer this Publisher no longer holds: it unregisters its
    /// instances (DDS 1.4 §2.2.2.4.1.6) before its protocol writer is
    /// destroyed and discovery withdraws it. Outside a coherent set, what it
    /// holds a suspension held, perhaps one since resumed while a set was
    /// open, so it first sends that as `resume_publications` does. In a
    /// coherent set, which it can no longer complete and its readers discard,
    /// its unregisters would be held in the set too, so it writes none.
    /// Without `mu`.
    fn deleteWriter(self: *Self, w: *writer_mod.DataWriterImpl) void {
        const in_coherent_set = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            break :blk w.in_coherent_set;
        };
        if (!in_coherent_set) {
            w.proto_writer.endCoherentSet(.none, false, null, null, false);
            w.unregisterAllForDelete();
        }
        self.destroyWriter(w);
    }

    /// Ends the Publisher's acknowledgment waits as it is deleted: a wait in
    /// progress is the Publisher's, not its writers', so it is settled before
    /// the writers close, which would settle it ERROR.
    fn closeAckWaits(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.ack_waits_closed = true;
        for (self.ack_waiters.items) |waiter| waiter.settleFailure(.closed);
    }

    /// Deletes every writer, each as `delete_datawriter` does: for a deletion
    /// of this Publisher while its participant runs, before `deinit`. The
    /// caller has checked `checkDeleteContainedPrecondition`.
    pub fn deleteWriters(self: *Self) void {
        self.closeAckWaits();
        var taken = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            const taken = self.writers;
            self.writers = .empty;
            break :blk taken;
        };
        for (taken.items) |w| self.deleteWriter(w);
        taken.deinit(self.alloc);
    }

    /// Deletes a writer already taken out of `writers`: its protocol writer,
    /// then the writer.
    fn destroyWriter(self: *Self, w: *writer_mod.DataWriterImpl) void {
        w.closeProto();
        self.cbs.destroy_proto_writer(self.cbs.ctx, w.instance_handle);
        w.deinit();
    }

    /// Checks every writer's delete precondition without tearing anything
    /// down -- shared by `vtDeleteContained` below and by
    /// `participant.zig`'s own cascade, which needs an all-or-nothing check
    /// across every publisher before any of them start tearing down.
    pub fn checkDeleteContainedPrecondition(self: *Self) DDS.ReturnCode_t {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.writers.items) |w| {
            const precondition = w.checkDeletePrecondition();
            if (precondition != DDS.RETCODE_OK) return precondition;
        }
        return DDS.RETCODE_OK;
    }

    fn vtLookupDataWriter(ctx: *anyopaque, topic_name: [*:0]const u8) DDS.DataWriter {
        const self = cast(ctx);
        const tn_s = std.mem.span(topic_name);
        self.mu.lock();
        defer self.mu.unlock();
        for (self.writers.items) |w| {
            if (std.mem.eql(u8, w.topic_name, tn_s)) {
                return w.toDDSDataWriter();
            }
        }
        return nil.nil_datawriter;
    }

    fn vtDeleteContained(ctx: *anyopaque) DDS.ReturnCode_t {
        const self = cast(ctx);
        var taken: std.ArrayListUnmanaged(*writer_mod.DataWriterImpl) = undefined;
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (self.writers.items) |w| {
                const precondition = w.checkDeletePrecondition();
                if (precondition != DDS.RETCODE_OK) return precondition;
            }
            taken = self.writers;
            self.writers = .empty;
        }
        // Torn down without `mu`, as in delete_datawriter.
        for (taken.items) |w| self.deleteWriter(w);
        taken.deinit(self.alloc);
        return DDS.RETCODE_OK;
    }

    /// A change of partitions, GROUP_DATA or presentation has every
    /// writer's announcement prepared again first: should that fail,
    /// nothing changes and the call returns OUT_OF_RESOURCES. The enabled
    /// writers are then announced again
    /// (docs/design/concurrency/architecture.md#local-endpoint-publication-announcement-and-disposal).
    fn vtSetQos(ctx: *anyopaque, qos: *const DDS.PublisherQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        var handles: std.ArrayListUnmanaged(DDS.InstanceHandle_t) = .empty;
        defer handles.deinit(self.alloc);
        {
            self.qos_mu.lock();
            defer self.qos_mu.unlock();
            if (self.enabled.load(.acquire) and
                !qos_change.eql(DDS.PresentationQosPolicy, &self.qos.presentation, &qos.presentation))
                return DDS.RETCODE_IMMUTABLE_POLICY;
            var new_qos = qos.clone(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            if (!qos_change.eql(DDS.PartitionQosPolicy, &self.qos.partition, &qos.partition) or
                !qos_change.eql(DDS.GroupDataQosPolicy, &self.qos.group_data, &qos.group_data) or
                !qos_change.eql(DDS.PresentationQosPolicy, &self.qos.presentation, &qos.presentation))
            {
                self.writerHandles(&handles, .all) catch {
                    new_qos.deinit(self.alloc);
                    return DDS.RETCODE_OUT_OF_RESOURCES;
                };
                self.prepareDataWritersLocked(handles.items, &new_qos) catch {
                    new_qos.deinit(self.alloc);
                    return DDS.RETCODE_OUT_OF_RESOURCES;
                };
            }
            self.qos.deinit(self.alloc);
            self.qos = new_qos;
        }
        if (handles.items.len == 0) return DDS.RETCODE_OK;
        // A writer enabled meanwhile is announced by its enable as well.
        self.writerHandles(&handles, .enabled) catch unreachable;
        for (handles.items) |h| self.announceDataWriter(h);
        return DDS.RETCODE_OK;
    }

    /// Replaces `out` with the handles of this Publisher's writers, or of
    /// those enabled. Room for all of them is made first: with as much
    /// already, it cannot fail.
    fn writerHandles(self: *Self, out: *std.ArrayListUnmanaged(DDS.InstanceHandle_t), which: enum { all, enabled }) !void {
        self.mu.lock();
        defer self.mu.unlock();
        out.clearRetainingCapacity();
        if (which == .all) try out.ensureTotalCapacityPrecise(self.alloc, self.writers.items.len);
        for (self.writers.items) |w| {
            if (which == .enabled and !w.enabled.load(.acquire)) continue;
            if (out.items.len == out.capacity) break;
            out.appendAssumeCapacity(w.instance_handle);
        }
    }

    fn vtGetQos(ctx: *anyopaque, qos: *DDS.PublisherQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        qos.* = self.qos.clone(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtSetListener(ctx: *anyopaque, a_listener: ?*const DDS.PublisherListener, mask: DDS.StatusMask) DDS.ReturnCode_t {
        const self = cast(ctx);
        // A callback the setter waits for may delete this publisher: the
        // reference keeps it until the setter is done with it.
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);
        return self.swapListener(if (a_listener) |l| l.* else DDS.noop_PublisherListener, mask);
    }

    fn vtGetListener(ctx: *anyopaque) DDS.PublisherListener {
        const self = cast(ctx);
        self.listener_mu.lock();
        defer self.listener_mu.unlock();
        return listener_box_mod.handOut(self.listener_box.listener);
    }

    /// Installs `new_listener` and `mask`, retiring the registration it
    /// replaces (listener_box.zig's `Retired`): a dispatch already using
    /// that one keeps it alive until it returns.
    fn swapListener(self: *Self, new_listener: DDS.PublisherListener, mask: DDS.StatusMask) DDS.ReturnCode_t {
        // Owns the registration it was given (`adopt`): on failure the
        // old one stays installed and this one is released.
        const new_box = ListenerBox(DDS.PublisherListener).adopt(self.alloc, new_listener) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        const upto = self.retired_listeners.install(&self.listener_mu, &self.listener_box, new_box);
        @atomicStore(DDS.StatusMask, &self.listener_mask, mask, .monotonic);
        // From application code, returns once no callback uses what it
        // replaced (docs/design/concurrency/listeners.md#replacement-completion).
        self.retired_listeners.drain(self.alloc, &self.listener_mu, upto, !listener_lane.inCallbackChain());
        return DDS.RETCODE_OK;
    }

    /// Call with no lock held. Returns a box the caller may safely read/
    /// dispatch through with no lock held; must call `releaseRef` on it when
    /// done (see listener_box.zig). `pub`: also used by `writer.zig`'s
    /// DDS 1.4 §2.2.4.1.5 "nearest enclosing non-null listener" fallback.
    pub fn acquireListener(self: *Self) *ListenerBox(DDS.PublisherListener) {
        self.listener_mu.lock();
        defer self.listener_mu.unlock();
        return self.listener_box.acquireLocked();
    }

    /// Second link in the DDS 1.4 §2.2.4.1.5 "nearest enclosing non-null
    /// listener" fallback chain for a contained DataWriter's status events —
    /// consulted only after the writer itself had no usable listener for
    /// `field`. The writer invokes the callback with its own handle (per
    /// spec — the callback that runs still receives the entity whose status
    /// actually changed). Safe to downcast `self.participant.ptr`: every
    /// `DDS.Publisher` in this codebase is backed by a `PublisherImpl`,
    /// which is always constructed with a real `DomainParticipantImpl` (see
    /// `DomainParticipantImpl.vtCreatePublisher`) — and per
    /// `docs/decisions.md`'s "Listener hierarchy fallback" entry, this
    /// publisher's own participant is guaranteed alive while this
    /// publisher is pinned (participant teardown cascades through publishers
    /// synchronously and never frees itself until every publisher's own
    /// `deinit()`, including this one if it were mid-fallback, has
    /// returned).
    ///
    /// Resolves without invoking (see `listener_fallback.Resolved`): the
    /// callback from this level, else the participant's, else null. A
    /// resolution keeps this entity's lifetime pinned until released.
    pub fn resolveWriterFallback(self: *Self, comptime Cb: type, comptime field: []const u8, bit: DDS.StatusMask) ?listener_fallback.Resolved(Cb) {
        // A child DataWriterImpl holds a lifetime ref (see `quiesce`), so
        // reaching here means the struct is live; acquire keeps it so
        // until the resolution is released, and refuses once teardown has
        // begun.
        if (!self.quiesce.acquire()) return null;
        const mask = @atomicLoad(DDS.StatusMask, &self.listener_mask, .monotonic);
        const resolved = listener_fallback.resolveBox(Cb, field, mask, bit, self.acquireListener(), self.alloc) orelse blk: {
            if (nil.isNil(self.participant)) break :blk null;
            const p: *participant_mod.DomainParticipantImpl = @ptrCast(@alignCast(self.participant.ptr));
            break :blk p.resolveFallback(Cb, field, bit);
        };
        if (resolved) |r| return r.pinned(self, releasePin);
        self.quiesce.release(self, reallyDeinit);
        return null;
    }

    fn releasePin(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.quiesce.release(self, reallyDeinit);
    }

    fn vtSuspendPublications(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        self.suspend_active = true;
        for (self.writers.items) |w| w.proto_writer.beginCoherentSet(false);
        return DDS.RETCODE_OK;
    }

    fn vtResumePublications(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        self.suspend_active = false;
        // If begin_coherent_changes is active, the coherent window owns the deferred
        // writes — don't flush them here; end_coherent_changes will do it correctly.
        // Only flush with .none when there is no open coherent window.
        if (self.coherent_depth == 0) {
            for (self.writers.items) |w| w.proto_writer.endCoherentSet(.none, false, null, null, false);
        }
        return DDS.RETCODE_OK;
    }

    fn vtBeginCoherent(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        if (self.coherent_depth == 0) {
            for (self.writers.items) |w| {
                w.proto_writer.beginCoherentSet(true);
                w.in_coherent_set = true;
            }
        }
        self.coherent_depth += 1;
        return DDS.RETCODE_OK;
    }

    fn vtEndCoherent(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        // Before `mu`, as `qos_mu` is taken first.
        const pres = self.presentationQos();
        self.mu.lock();
        defer self.mu.unlock();
        if (self.coherent_depth == 0) return DDS.RETCODE_PRECONDITION_NOT_MET;
        self.coherent_depth -= 1;
        if (self.coherent_depth == 0) {
            const mode: proto.CoherentFlushMode = if (pres.coherent_access)
                if (pres.access_scope == .GROUP_PRESENTATION_QOS) .full else .coherent_only
            else
                .group_seq_only;
            // GROUP scope: the set spans every writer (RTPS 2.5 §8.7.6).  Its id is
            // the group sequence number of its first sample; the End Coherent Set
            // markers every writer sends take the one after its last.  The TOCTOU
            // window between counting and flushing is negligible in practice:
            // concurrent writes during end_coherent_changes are application-level
            // misuse that the DDS spec does not require implementations to handle.
            var total_n: i64 = 0;
            for (self.writers.items) |w| total_n += @intCast(w.proto_writer.coherentWindowCount());
            const group_set: ?proto.GroupCoherentSet = if (mode == .full and total_n > 0) .{
                .first_gsn = self.group_seq_num_counter + 1,
                .end_gsn = self.group_seq_num_counter + total_n + 1,
                .writer_group_info = self.writerGroupInfo(),
            } else null;
            // Pass suspend_active as `resuspend` so the flush and re-arm happen
            // atomically inside writer.mu — no window where coherent_active=false.
            // Pass &group_seq_num_counter so all writers share a monotone GSN space.
            //
            // Two-phase flush for any coherent-access mode (INSTANCE, TOPIC, GROUP):
            // send DATA for all writers first (defer_eoc=true), then send every
            // writer's end marker and HB together.  This keeps the markers close
            // together on the wire so a subscriber completes all its per-reader
            // coherent sets at the same time, preventing a subscriber poll from
            // splitting a multi-topic set.
            const defer_eoc = mode == .full or mode == .coherent_only;
            for (self.writers.items) |w| {
                w.proto_writer.endCoherentSet(mode, self.suspend_active, &self.group_seq_num_counter, group_set, defer_eoc);
                w.in_coherent_set = false;
            }
            // The End Coherent Set markers took group sequence number end_gsn.
            if (group_set != null) self.group_seq_num_counter += 1;
            if (defer_eoc) {
                // Send all writers' EOC DATAs in a single UDP datagram per destination
                // so Connext's subscriber poll cannot split a multi-topic coherent window
                // across delivery iterations.  Applies to all coherent-access scopes:
                // INSTANCE and TOPIC (coherent_only) as well as GROUP (full) — in both
                // cases Connext triggers per-reader delivery when it sees the EOC DATA,
                // so all EOCs must land in the same recvmsg() call to be atomic.
                var eoc_infos: std.ArrayListUnmanaged(proto.EOCProxyInfo) = .empty;
                defer eoc_infos.deinit(self.alloc);
                for (self.writers.items) |w| w.proto_writer.takeEOCProxyInfos(self.alloc, &eoc_infos) catch {};
                if (eoc_infos.items.len > 0) {
                    self.writers.items[0].proto_writer.sendCombinedEOCData(eoc_infos.items);
                }
                for (self.writers.items) |w| w.proto_writer.flushGroupEOCHBOnly(eoc_infos.items);
            }
        }
        return DDS.RETCODE_OK;
    }

    /// PID_WRITER_GROUP_INFO: digest of this publisher's writers (RTPS 2.5
    /// §9.3.2.5).  Caller holds `mu`.
    fn writerGroupInfo(self: *Self) [4]u8 {
        var ids = self.alloc.alloc(proto.EntityId, self.writers.items.len) catch return .{ 0, 0, 0, 0 };
        defer self.alloc.free(ids);
        for (self.writers.items, 0..) |w, i| ids[i] = w.guid.entity_id;
        return proto.groupDigest(ids);
    }

    /// Waits for each reliable writer's readers matched now to acknowledge
    /// what it has written (docs/design/concurrency/operations.md#publisher-acknowledgment-wait-aggregation-contract):
    /// ERROR if one of those writers is deleted first, ALREADY_DELETED if
    /// the Publisher is.
    fn vtWaitForAck(ctx: *anyopaque, timeout: *const DDS.Duration_t) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        const timeout_ns = writer_mod.waitTimeoutNs(timeout.*) catch return DDS.RETCODE_BAD_PARAMETER;
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);

        var waiter = proto.ack_wait.Waiter.init(self.runtimeOf(), timeout_ns);
        defer waiter.deinit();
        // The reliable writers now, each kept until the wait ends: writers
        // created later do not join.
        var caps: std.ArrayListUnmanaged(WriterCapture) = .empty;
        defer caps.deinit(self.alloc);
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.ack_waits_closed) return DDS.RETCODE_ALREADY_DELETED;
            var n: usize = 0;
            for (self.writers.items) |w| {
                if (w.qos.reliability.kind != .BEST_EFFORT_RELIABILITY_QOS) n += 1;
            }
            if (n == 0) return DDS.RETCODE_OK;
            caps.ensureTotalCapacityPrecise(self.alloc, n) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            self.ack_waiters.append(self.alloc, &waiter) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            for (self.writers.items) |w| {
                if (w.qos.reliability.kind == .BEST_EFFORT_RELIABILITY_QOS) continue;
                if (!w.acquireQuiesce()) continue;
                caps.appendAssumeCapacity(.{ .writer = w, .cap = .{ .waiter = &waiter } });
                waiter.expect();
            }
        }
        defer {
            self.mu.lock();
            const i = std.mem.indexOfScalar(*proto.ack_wait.Waiter, self.ack_waiters.items, &waiter).?;
            _ = self.ack_waiters.swapRemove(i);
            self.mu.unlock();
        }
        defer for (caps.items) |*c| {
            c.writer.endAckWait(&c.cap);
            c.writer.releaseQuiesce();
        };
        if (caps.items.len == 0) return DDS.RETCODE_OK;
        // Every writer's part begins before any is waited for.
        for (caps.items) |*c| c.writer.beginAckWait(&c.cap) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return writer_mod.ackWaitResult(waiter.wait(), DDS.RETCODE_ERROR);
    }

    const WriterCapture = struct {
        writer: *writer_mod.DataWriterImpl,
        cap: proto.ack_wait.Capture,
    };

    /// The runtime this Publisher's participant runs on, if it has one.
    fn runtimeOf(self: *Self) ?*Runtime {
        const group = self.cbs.listener_group orelse return null;
        return group.runtime;
    }

    // NOT gated on enabled state: a pure navigational getter (no side effect,
    // no dependency on the entity actually operating), same category as
    // get_instance_handle -- which the spec explicitly exempts.
    fn vtGetParticipant(ctx: *anyopaque) DDS.DomainParticipant {
        return cast(ctx).participant;
    }

    // NOT gated on enabled state -- empirically confirmed this must not be
    // gated: building a disabled entity tree (autoenable_created_entities
    // =false) legitimately needs to configure a still-disabled Publisher's
    // default DataWriter QoS *before* enabling anything, exactly like
    // create_datawriter itself (see vtCreateDataWriter's comment). Found via
    // integration-tests/zig/enable-defer: a caller that (correctly, per an
    // earlier draft of this guard) ignored this operation's return code got
    // a silently-uninitialized QoS struct instead of a clear NOT_ENABLED it
    // could act on -- gating this operation doesn't protect anything, it
    // just makes the failure quieter.
    fn vtSetDefaultDwQos(ctx: *anyopaque, qos: *const DDS.DataWriterQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        if (!qos_change.consistent(DDS.DataWriterQos, qos)) return DDS.RETCODE_INCONSISTENT_POLICY;
        self.default_dw_qos.set(self.alloc, qos) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtGetDefaultDwQos(ctx: *anyopaque, qos: *DDS.DataWriterQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        qos.* = self.default_dw_qos.get(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtCopyFromTopicQos(ctx: *anyopaque, dw_qos: *DDS.DataWriterQos, topic_qos: *const DDS.TopicQos) DDS.ReturnCode_t {
        // Copy the subset of Topic QoS fields that apply to DataWriter.
        // DATA_REPRESENTATION too (DDS-XTypes 1.3 §7.6.3.1.1): a copy,
        // replacing the list `dw_qos` owned. First, so nothing changes if it
        // cannot be made.
        if (comptime @import("build_options").xtypes) {
            const alloc = cast(ctx).alloc;
            const repr = topic_qos.data_representation.value.clone(alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            dw_qos.data_representation.value.deinit(alloc);
            dw_qos.data_representation.value = repr;
        }
        dw_qos.durability = topic_qos.durability;
        dw_qos.deadline = topic_qos.deadline;
        dw_qos.latency_budget = topic_qos.latency_budget;
        dw_qos.liveliness = topic_qos.liveliness;
        dw_qos.reliability = topic_qos.reliability;
        dw_qos.destination_order = topic_qos.destination_order;
        dw_qos.history = topic_qos.history;
        dw_qos.resource_limits = topic_qos.resource_limits;
        dw_qos.transport_priority = topic_qos.transport_priority;
        dw_qos.lifespan = topic_qos.lifespan;
        dw_qos.ownership = topic_qos.ownership;
        return DDS.RETCODE_OK;
    }

    fn vtDeinit(ctx: *anyopaque) void {
        cast(ctx).deinit();
    }

    fn getStatusFn(entity_ptr: *anyopaque) DDS.StatusMask {
        const self = cast(entity_ptr);
        self.mu.lock();
        defer self.mu.unlock();
        return self.status_changes;
    }

    fn cast(ctx: *anyopaque) *Self {
        return @ptrCast(@alignCast(ctx));
    }
};
