//! SubscriberImpl — DCPS Subscriber implementation.
//!
//! A Subscriber groups DataReaders and provides access control.
//!
//! Entity lifecycle:
//!   create_datareader   → allocates DataReaderImpl + ProtocolReader via participant cbs
//!   delete_datareader   → destroys DataReaderImpl + retracts from discovery via participant cbs

const std = @import("std");
const DDS = @import("zzdds_generated").DDS;
const nil = @import("nil.zig");
const proto = @import("../protocol/interface.zig");
const reader_mod = @import("reader.zig");
const qos_change = @import("qos_change.zig");
const topic_mod = @import("topic.zig");
const key_value = @import("key_value.zig");
const filter_mod = @import("filter.zig");
const history_mod = @import("../rtps/history.zig");
const waitset = @import("waitset.zig");
const Mutex = @import("../util/mutex.zig").Mutex;
const DefaultQos = @import("default_qos.zig").DefaultQos;
const time_mod = @import("../util/time.zig");
const Hook = @import("../runtime/core.zig").Hook;
const ListenerGroup = @import("listener_lane.zig").Group;
const ListenerCall = @import("listener_lane.zig").Call;
const ListenerTraversal = @import("listener_lane.zig").Traversal;
const c_abi_handle = @import("../util/c_abi_handle.zig");
const listener_box_mod = @import("../util/listener_box.zig");
const listener_lane = @import("listener_lane.zig");
const ListenerBox = listener_box_mod.ListenerBox;
const listener_fallback = @import("../util/listener_fallback.zig");
const EntityQuiesce = @import("../util/entity_quiesce.zig").EntityQuiesce;
const participant_mod = @import("participant.zig");
const config_mod = @import("../config/schema.zig");
const generated_config_mod = @import("../config/generated.zig");
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const extensions_mod = @import("../c_abi/extensions.zig");

/// Callbacks from the owning DomainParticipant, supplied at construction time.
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

    /// Takes the reference a new DataReader holds on its Topic or
    /// ContentFilteredTopic; null when it is not this participant's.
    retain_topic: *const fn (ctx: *anyopaque, topic: *anyopaque) ?topic_mod.TopicUse,

    /// Allocate and start an RTPS ProtocolReader for a topic. `topic` is
    /// the Topic whose TOPIC_DATA it announces, retained by the reader for
    /// its life.
    create_proto_reader: *const fn (
        ctx: *anyopaque,
        topic: ?*topic_mod.TopicImpl,
        topic_name: []const u8,
        type_name: []const u8,
        qos: DDS.DataReaderQos,
        presentation: DDS.PresentationQosPolicy,
        subscription_handle: *DDS.InstanceHandle_t,
        guid: *proto.Guid,
    ) anyerror!proto.ProtocolReader,

    /// Tear down the ProtocolReader identified by handle.
    destroy_proto_reader: *const fn (ctx: *anyopaque, handle: DDS.InstanceHandle_t) void,

    /// Register an incompatible-QoS notification callback for a reader.
    /// Called once per DataReader after create_proto_reader succeeds.
    /// Participant stores the callback and invokes it when a discovered writer's
    /// QoS is incompatible with this reader's requested QoS.
    register_incompat_qos: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque, policy_id: i32) void,
    ) void,

    /// Register a subscription-matched notification callback for a reader.
    /// Participant calls this when a remote DataWriter matches or unmatches.
    register_matched_notify: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque) void,
    ) void,

    /// Have discovery prepare the announcements of the readers identified
    /// by handles, with this Subscriber's partitions, GROUP_DATA and
    /// presentation:
    /// reserve what announcing each and later disposing of it needs. Skips
    /// a reader that has one with them prepared already. All or none:
    /// fails changing nothing. Called for a reader at creation, before it
    /// joins this Subscriber, and for all of them when the partitions,
    /// GROUP_DATA or presentation change.
    prepare_readers: *const fn (ctx: *anyopaque, handles: []const DDS.InstanceHandle_t, partition_names: []const []const u8, group_data: []const u8, presentation: DDS.PresentationQosPolicy) anyerror!void,

    /// `prepare_readers`, for the reader identified by handle and its new
    /// QoS, before the change takes effect.
    prepare_reader_qos: *const fn (ctx: *anyopaque, handle: DDS.InstanceHandle_t, qos: *const DDS.DataReaderQos) anyerror!void,

    /// Announce the reader identified by handle, prepared already, to the
    /// discovery layer, or announce it again once its announcement changed.
    /// Called after register_incompat_qos so that
    /// synchronous discovery callbacks (e.g. DirectDiscovery) fire with the
    /// incompat callback already set.
    announce_reader: *const fn (ctx: *anyopaque, handle: DDS.InstanceHandle_t) void,

    /// Clock passed to DataReaderImpl for DEADLINE interval timers.
    timer_clock: time_mod.Clock,

    /// Given to each DataReaderImpl: run when something may fall due sooner than
    /// the participant's timer checks are armed for.
    timers_changed: ?Hook = null,
    /// Given to each DataReaderImpl, for `get_matched_publication_data`.
    matched_publication_data: ?reader_mod.MatchedPublicationData = null,

    /// The participant's listener group on a shared runtime: each
    /// DataReaderImpl runs its listeners on its own context in it. Null runs them
    /// inline.
    listener_group: ?*ListenerGroup = null,

    /// Register a timer-check callback (DEADLINE) for a reader.
    /// Called once per DataReader after create_proto_reader succeeds.
    /// quiesce_acquire/quiesce_release let checkTimers() hold the reader's
    /// EntityQuiesce reference across its own unlock-then-dispatch window --
    /// see DataReaderImpl.quiesceAcquireFn's doc comment.
    register_timer_notify: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque, now_ns: i64) void,
        next_due_fn: *const fn (notify_ctx: *anyopaque) ?i64,
        quiesce_acquire: *const fn (notify_ctx: *anyopaque) bool,
        quiesce_release: *const fn (notify_ctx: *anyopaque) void,
    ) void,

    /// Registers a callback so a later registerTypeSupport() replacement for
    /// this reader's type can push the new get_field getter in, instead of
    /// leaving the reader's cached copy pointing at a freed TypeSupport ctx
    /// -- and, in the SAME participant-lock critical section, invokes
    /// `refresh_fn` with type_name's *current* get_field getter (this is the
    /// reader's initial refresh). Bundling both into one call, with
    /// `refresh_fn` invoked synchronously rather than the current getter
    /// being returned for the caller to assign afterwards, closes a race: an
    /// out-of-line "return, then caller assigns" step would leave a window,
    /// after this call releases the participant lock but before the caller's
    /// assignment runs, in which a concurrent registerTypeSupport()
    /// replacement could refresh the reader through `refresh_fn` and free
    /// the old ctx -- only for the caller's now-stale assignment to
    /// overwrite that fresh value right back with a getter into freed
    /// memory. Routing the initial value through the same `refresh_fn` used
    /// by the replacement path means whichever one runs first (they're
    /// mutually excluded by the participant lock) always wins, with no
    /// separate unsynchronized step after it -- see participant.zig's
    /// subRegisterReaderGetFieldRefresh.
    register_get_field_refresh: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        type_name: []const u8,
        notify_ctx: *anyopaque,
        refresh_fn: *const fn (notify_ctx: *anyopaque, new_get_field: ?filter_mod.CdrFieldGetter, key_hashers: history_mod.KeyHashers) void,
    ) void,

    /// Register a WLP (RTPS §8.4.13) alive-notification callback for a
    /// reader. Called by participant.zig's wlpAliveFromDiscovery when an
    /// incoming ParticipantMessageData asserts liveliness for a remote
    /// participant this reader may have matched writers from.
    register_wlp_alive_notify: *const fn (
        ctx: *anyopaque,
        handle: DDS.InstanceHandle_t,
        notify_ctx: *anyopaque,
        notify_fn: *const fn (notify_ctx: *anyopaque, prefix: proto.GuidPrefix, kind: u8) void,
    ) void,
};

pub const SubscriberImpl = struct {
    alloc: std.mem.Allocator,
    participant: DDS.DomainParticipant,
    cbs: ParticipantCbs,
    /// Replaced under `qos_mu`, and read under it: its partitions, and its
    /// PRESENTATION through `presentationQos`, which may change until the
    /// Subscriber is enabled.
    qos: DDS.SubscriberQos,
    /// Orders a QoS change against the readers' preparations, so none is
    /// prepared with partitions replaced meanwhile.
    qos_mu: Mutex = .{},
    /// Entity::enable() state. Seeded by vtCreateSubscriber (participant.zig)
    /// from the owning participant's `qos.entity_factory.autoenable_created_entities`
    /// -- NOT from this Subscriber's own `qos.entity_factory`, which instead
    /// governs whether *this Subscriber's* future DataReaders start enabled.
    enabled: std.atomic.Value(bool),
    listener_box: *ListenerBox(DDS.SubscriberListener),
    /// Replaced registrations whose callbacks may still be running.
    retired_listeners: listener_box_mod.Retired(DDS.SubscriberListener) = .{},
    /// Guards `listener_box` swaps/acquires only — never held across a
    /// dispatch or any other call (see listener_box.zig).
    listener_mu: Mutex = .{},
    /// See `writer.zig`'s matching field. Read from discovery/timer
    /// threads in `resolveReaderFallback` and (cross-entity, for the
    /// reader's and participant's masks too) in
    /// `resolveDataAvailableFallback`, concurrently with an application
    /// `set_listener`; all runtime reads/writes are
    /// `@atomicLoad`/`@atomicStore` `.monotonic`. Initialisers stay plain.
    listener_mask: DDS.StatusMask,
    instance_handle: DDS.InstanceHandle_t,
    status_changes: DDS.StatusMask,
    /// DATA_ON_READERS (DDS 1.4 §2.2.4.2.2): one of its readers' data
    /// arrived since on_data_on_readers was last invoked, or one of them
    /// was last read, taken or had on_data_available invoked. Not the OR
    /// of the readers' DATA_AVAILABLE: invoking on_data_on_readers resets
    /// only this. Each change is one store, so a later one always wins
    /// (docs/design/concurrency/listeners.md#reader-and-subscriber-status-coordination).
    data_on_readers: std.atomic.Value(bool) = .init(false),
    status_cond: ?*waitset.StatusConditionImpl,

    default_dr_qos: DefaultQos(DDS.DataReaderQos),

    /// Active DataReader instances owned by this subscriber; guarded by `mu`.
    readers: std.ArrayListUnmanaged(*reader_mod.DataReaderImpl),
    mu: Mutex,
    /// GROUP-scope coherent access: the id of the last group set delivered or
    /// discarded, per publisher.  A part of one of these arriving later is
    /// discarded on sight.  Forgotten once no reader hears from the publisher.
    /// Guarded by `mu`.
    group_sets_done: std.AutoArrayHashMapUnmanaged(proto.Guid, proto.SequenceNumber) = .empty,

    /// One box for the whole object, shared across every interface view
    /// (Subscriber, Entity) — see `views` below and
    /// `zidl/docs/design/binding-c-abi-identity.md`.
    c_abi: c_abi_handle.CachedCAbiHandle = .{},

    /// Deferred teardown, mirroring PublisherImpl: a DataReaderImpl holds a
    /// lifetime reference on its parent SubscriberImpl so
    /// `resolveReaderFallback` -- reached from a reader's discovery-driven
    /// `notifySubscriptionMatched` after `participant.mu` is released --
    /// never reads a SubscriberImpl freed by a racing delete_subscriber.
    quiesce: EntityQuiesce = .{},

    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        participant: DDS.DomainParticipant,
        cbs: ParticipantCbs,
        qos_defaults: config_mod.QosDefaults,
        qos: DDS.SubscriberQos,
        listener: DDS.SubscriberListener,
        mask: DDS.StatusMask,
        handle: DDS.InstanceHandle_t,
    ) !*Self {
        // Owns `listener` from here, installed or not: a failure drops the
        // box's hold, which releases it.
        const listener_box = try ListenerBox(DDS.SubscriberListener).adopt(alloc, listener);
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
            .default_dr_qos = .{ .value = .{} },
            .readers = .empty,
            .mu = .{},
        };
        errdefer alloc.destroy(self);
        self.listener_box = listener_box;
        self.qos = try qos.clone(alloc);
        errdefer self.qos.deinit(alloc);
        // See config/generated.zig's applyQosDefaults doc comment: this is the
        // one place a config-file QosDefaults value reaches get_default_datareader_qos().
        generated_config_mod.applyQosDefaults(&self.default_dr_qos.value, &qos_defaults);
        const sc = try waitset.StatusConditionImpl.init(alloc, self.toEntity(), getStatusFn);
        self.status_cond = sc;
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.quiesce.close();
        // Tear owned DataReaders down synchronously first (see PublisherImpl's
        // matching comment): each r.deinit() drops the lifetime ref it holds
        // on us, so by beginTeardown only our "alive" ref and any in-flight
        // fallback dispatch remain.
        for (self.readers.items) |r| self.destroyReader(r);
        self.readers.clearRetainingCapacity();
        self.retireHandles();
        self.quiesce.beginTeardown(self, reallyDeinit);
    }

    pub fn retireHandles(self: *Self) void {
        self.c_abi.retire();
        if (self.status_cond) |sc| sc.c_abi.retire();
    }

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
        // Owned DataReaders were torn down synchronously in deinit(); empty here.
        self.readers.deinit(self.alloc);
        self.group_sets_done.deinit(self.alloc);
        self.qos.deinit(self.alloc);
        self.default_dr_qos.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    pub fn toDDSSubscriber(self: *Self) DDS.Subscriber {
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

    // ── DDS.Subscriber vtable ─────────────────────────────────────────────────

    pub const vtable = DDS.Subscriber.Vtable{
        .enable = vtEnable,
        .get_statuscondition = vtGetStatusCond,
        .get_status_changes = vtGetStatusChanges,
        .get_instance_handle = vtGetHandle,
        .create_datareader = vtCreateDataReader,
        .delete_datareader = vtDeleteDataReader,
        .delete_contained_entities = vtDeleteContained,
        .lookup_datareader = vtLookupDataReader,
        .get_datareaders = vtGetDataReaders,
        .notify_datareaders = vtNotifyDataReaders,
        .set_qos = vtSetQos,
        .get_qos = vtGetQos,
        .set_listener = vtSetListener,
        .get_listener = vtGetListener,
        .begin_access = vtBeginAccess,
        .end_access = vtEndAccess,
        .get_participant = vtGetParticipant,
        .set_default_datareader_qos = vtSetDefaultDrQos,
        .get_default_datareader_qos = vtGetDefaultDrQos,
        .copy_from_topic_qos = vtCopyFromTopicQos,
        .deinit = vtDeinit,
        .get_c_abi_handle = vtGetCAbiHandle,
        .get_allocator = vtGetAllocator,
        .as_Entity = vtAsEntity,
    };

    /// One `CAbiViews` value for the whole object (see `zidl_bindings.unboxAsView`).
    /// One `CAbiViews` value for the whole object, covering Entity,
    /// Subscriber and (via `extensions.zig`'s `subscriber_vtable`)
    /// zzdds::Subscriber. See `DataWriterImpl.views`.
    pub const views = ZZDDS.Subscriber.CAbiViews{
        .base = .{
            .base = .{ .flat_vtable = &entity_vtable },
            .flat_vtable = &vtable,
        },
        .flat_vtable = &extensions_mod.subscriber_vtable,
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
    /// and may change PRESENTATION until the Subscriber is enabled.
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
        return getStatusFn(ctx);
    }

    /// One of this Subscriber's readers' data arrived: sets DATA_ON_READERS
    /// and wakes its StatusCondition. Takes no lock, so a reader may call it
    /// holding its own.
    pub fn markDataOnReaders(self: *Self) void {
        self.data_on_readers.store(true, .release);
        if (self.status_cond) |sc| sc.notifyWakeup();
    }

    /// One of this Subscriber's readers was read or taken, or had
    /// on_data_available invoked: resets DATA_ON_READERS.
    pub fn resetDataOnReaders(self: *Self) void {
        self.data_on_readers.store(false, .release);
    }

    /// For data that arrived at one of its readers: invokes this
    /// Subscriber's on_data_on_readers, or its participant's, when one
    /// takes DATA_ON_READERS, in place of the reader's on_data_available
    /// (DDS 1.4 §2.2.4.4). Null when none does; otherwise whether it ran:
    /// not when DATA_ON_READERS was reset since, nor when its listener runs
    /// elsewhere (`listener_lane.admit`). Invoking it resets DATA_ON_READERS
    /// first, and no reader's DATA_AVAILABLE. The caller holds the reader's
    /// `quiesce`.
    pub fn dispatchDataOnReaders(self: *Self) ?bool {
        const Cb = listener_fallback.Callback(DDS.SubscriberListener, "on_data_on_readers");
        const target = self.resolveReaderFallback(Cb, "on_data_on_readers", DDS.DATA_ON_READERS_STATUS) orelse return null;
        defer target.release();
        if (!listener_lane.admit(target)) return false;
        if (!self.data_on_readers.swap(false, .acq_rel)) return false;
        target.invoke(vtGetCAbiHandle(self), .{});
        return true;
    }

    fn vtGetHandle(ctx: *anyopaque) DDS.InstanceHandle_t {
        return cast(ctx).instance_handle;
    }

    fn vtCreateDataReader(
        ctx: *anyopaque,
        a_topic: DDS.TopicDescription,
        qos: *const DDS.DataReaderQos,
        a_listener: ?*const DDS.DataReaderListener,
        mask: DDS.StatusMask,
    ) DDS.DataReader {
        const listener = reader_mod.listenerExFromBase(if (a_listener) |l| l.* else DDS.noop_DataReaderListener);
        return cast(ctx).createDataReader(a_topic, qos, listener, mask);
    }

    /// create_datareader with an extended listener; see
    /// `PublisherImpl.createDataWriter`. Backs both DDS create_datareader and
    /// zzdds::Subscriber::create_datareader_ex.
    pub fn createDataReader(
        self: *Self,
        a_topic: DDS.TopicDescription,
        qos: *const DDS.DataReaderQos,
        listener: ZZDDS.DataReaderListenerEx,
        mask: DDS.StatusMask,
    ) DDS.DataReader {
        // `listener` is this operation's, installed or not: released on a
        // failure before `DataReaderImpl.init` takes it over.
        var listener_given = true;
        defer if (listener_given) listener_box_mod.releaseGiven(listener);
        var traversal: listener_lane.Traversal = .{};
        traversal.begin(self.cbs.listener_group);
        defer traversal.end();
        if (self.cbs.listener_group != null and !traversal.counted) return nil.nil_datareader;

        // See publisher.zig's identical comment on create_datawriter: not
        // gated on this Subscriber's own enabled state, for the same reason.
        if (!qos_change.consistent(DDS.DataReaderQos, qos)) return nil.nil_datareader;
        // First, before `a_topic` is read: it may not be this participant's.
        const topic_use = self.cbs.retain_topic(self.cbs.ctx, a_topic.ptr) orelse return nil.nil_datareader;
        const topic_name = a_topic.get_name();
        const type_name = a_topic.get_type_name();
        const presentation = self.presentationQos();
        var subscription_handle = DDS.HANDLE_NIL;
        var guid: proto.Guid = undefined;
        const pr = self.cbs.create_proto_reader(
            self.cbs.ctx,
            topic_use.topicImpl(),
            topic_name,
            type_name,
            qos.*,
            presentation,
            &subscription_handle,
            &guid,
        ) catch {
            topic_use.abandon();
            return nil.nil_datareader;
        };
        // Before the reader is published, so a reader whose announcement
        // cannot be reserved is never created.
        self.prepareDataReader(subscription_handle) catch {
            self.cbs.destroy_proto_reader(self.cbs.ctx, subscription_handle);
            topic_use.abandon();
            return nil.nil_datareader;
        };
        listener_given = false;
        const dr = reader_mod.DataReaderImpl.init(
            self.alloc,
            a_topic,
            self.toDDSSubscriber(),
            pr,
            qos.*,
            listener,
            mask,
            subscription_handle,
            guid,
            self.cbs.timer_clock,
            presentation,
        ) catch {
            self.cbs.destroy_proto_reader(self.cbs.ctx, subscription_handle);
            topic_use.abandon();
            return nil.nil_datareader;
        };
        dr.topic_use = topic_use;
        dr.timers_changed = self.cbs.timers_changed;
        dr.matched_publication_data = self.cbs.matched_publication_data;
        if (self.cbs.key_projection) |f| dr.key_projection = f(self.cbs.ctx, a_topic.get_type_name());
        if (self.cbs.listener_group) |g| dr.listeners.attach(g);
        // Record the ContentFilteredTopic association (if any) before the
        // get_field registration below, so its synchronous initial refresh
        // (which runs refreshGetFieldFn) can build cft_filter from it.
        if (topic_mod.asCft(a_topic)) |cft| {
            dr.cft_ptr = cft;
        }
        // Wire up get_field_fn (and cft_filter, via cft_ptr above) for
        // QueryCondition/CFT evaluation, and the key-hash functions for a
        // sample reassembled without PID_KEY_HASH, before the reader can
        // match (register_matched_notify below): a writer matched first
        // could replay such a sample. Arm this reader for a later
        // TypeSupport re-registration to refresh them instead of leaving
        // them pointing at a freed ctx -- see reader.zig's refreshGetFieldFn.
        // Both the registration and the initial refresh happen in one call
        // (one participant-lock critical section, refresh_fn invoked
        // synchronously) so a concurrent registerTypeSupport() can never
        // land in between and have its own refresh overwritten by a stale
        // value here -- see ParticipantCbs.register_get_field_refresh's doc
        // comment.
        self.cbs.register_get_field_refresh(
            self.cbs.ctx,
            subscription_handle,
            type_name,
            dr,
            reader_mod.DataReaderImpl.refreshGetFieldFn,
        );
        self.cbs.register_incompat_qos(
            self.cbs.ctx,
            subscription_handle,
            dr,
            reader_mod.DataReaderImpl.notifyIncompatibleQos,
        );
        self.cbs.register_matched_notify(
            self.cbs.ctx,
            subscription_handle,
            dr,
            reader_mod.DataReaderImpl.notifySubscriptionMatched,
        );
        self.cbs.register_timer_notify(
            self.cbs.ctx,
            subscription_handle,
            dr,
            reader_mod.DataReaderImpl.checkTimersFn,
            reader_mod.DataReaderImpl.nextTimerDueFn,
            reader_mod.DataReaderImpl.quiesceAcquireFn,
            reader_mod.DataReaderImpl.quiesceReleaseFn,
        );
        self.cbs.register_wlp_alive_notify(
            self.cbs.ctx,
            subscription_handle,
            dr,
            reader_mod.DataReaderImpl.onParticipantAliveCb,
        );
        // Direct ProtocolReader registration (not routed through
        // ParticipantCbs like the callbacks above): this signal is purely
        // RTPS-internal (a targeted HEARTBEAT's readerId, or immediate at
        // match for BEST_EFFORT), unlike notifySubscriptionMatched which
        // needs SEDP bookkeeping in the participant's active_readers map.
        pr.setProtocolReadyCallback(.{
            .ctx = dr,
            .on_ready = reader_mod.DataReaderImpl.notifyWriterProtocolReady,
            // Pins `dr` alive until the proto's own quiesce-protected
            // teardown actually completes -- handleHeartbeat's direct fire
            // and participant.zig's onWriterLost/onParticipantLost
            // deferred fires all resolve `dr` from this proto after
            // releasing participant.mu, so `dr`'s own lifetime otherwise
            // has no relationship to the proto's (see
            // protocol/interface.zig's ProtocolReadyCallback doc comment).
            .quiesce_acquire = reader_mod.DataReaderImpl.quiesceAcquireFn,
            .quiesce_release = reader_mod.DataReaderImpl.quiesceReleaseFn,
        });
        // Entity::enable() (ENTITY_FACTORY QoS): this Subscriber's own
        // qos.entity_factory governs whether ITS DataReaders start enabled.
        // A disabled reader skips the outbound SEDP announcement entirely --
        // announceDataReader() runs later, from reader.zig's vtEnable, once
        // the app calls enable() on it. See publisher.zig's identical
        // comment for the reasoning on why the rest of this function's
        // registrations are safe to leave unconditional. Also gated on this
        // Subscriber's own current enabled state -- see publisher.zig's
        // identical DataWriter gate (PR #91 Greptile finding).
        self.qos_mu.lock();
        dr.enabled.store(self.enabled.load(.acquire) and self.qos.entity_factory.autoenable_created_entities, .release);
        // Joins this Subscriber before it is announced, prepared again
        // first, held until creation returns; see
        // PublisherImpl.finishDataWriter.
        _ = dr.acquireQuiesce();
        defer dr.releaseQuiesce();
        const joined = joined: {
            defer self.qos_mu.unlock();
            self.prepareDataReadersLocked(&.{subscription_handle}, &self.qos) catch break :joined false;
            self.mu.lock();
            defer self.mu.unlock();
            self.readers.append(self.alloc, dr) catch break :joined false;
            break :joined true;
        };
        if (!joined) {
            self.cbs.destroy_proto_reader(self.cbs.ctx, subscription_handle);
            dr.deinit();
            return nil.nil_datareader;
        }
        if (dr.enabled.load(.acquire)) self.announceDataReader(subscription_handle);
        if (dr.quiesce.tearingDown()) return nil.nil_datareader;
        return dr.toDDSDataReader();
    }

    /// Prepares the reader's announcement with this Subscriber's current
    /// partitions and presentation (see ParticipantCbs.prepare_reader).
    fn prepareDataReader(self: *Self, subscription_handle: DDS.InstanceHandle_t) !void {
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        try self.prepareDataReadersLocked(&.{subscription_handle}, &self.qos);
    }

    /// `prepareDataReader` for `handles`, with the partitions, GROUP_DATA
    /// and presentation of `qos`. With `qos_mu` held.
    fn prepareDataReadersLocked(self: *Self, handles: []const DDS.InstanceHandle_t, qos: *const DDS.SubscriberQos) !void {
        const pname_seq = &qos.partition.name;
        const pname_count: u32 = if (pname_seq._buffer != null) pname_seq._length else 0;
        var pname_buf: [64][]const u8 = undefined;
        const pname_slice = pname_buf[0..@min(pname_count, pname_buf.len)];
        if (pname_seq._buffer) |b| for (pname_slice, 0..) |*s, i| {
            s.* = std.mem.span(b[i]);
        };
        try self.cbs.prepare_readers(self.cbs.ctx, handles, pname_slice, groupDataOf(qos), qos.presentation);
    }

    /// The GROUP_DATA bytes of `qos`, borrowed.
    fn groupDataOf(qos: *const DDS.SubscriberQos) []const u8 {
        const g = qos.group_data.value._buffer orelse return &.{};
        return g[0..qos.group_data.value._length];
    }

    /// Has the reader `subscription_handle`'s announcement prepared with its
    /// new `qos`, before the change takes effect: see
    /// ParticipantCbs.prepare_reader_qos.
    pub fn prepareDataReaderQos(self: *Self, subscription_handle: DDS.InstanceHandle_t, qos: *const DDS.DataReaderQos) !void {
        try self.cbs.prepare_reader_qos(self.cbs.ctx, subscription_handle, qos);
    }

    /// The outbound SEDP subscription announcement -- the one part of
    /// create_datareader's discovery wiring that's actually deferred while a
    /// reader is disabled (see vtCreateDataReader and reader.zig's vtEnable,
    /// which calls this directly once the app enables the reader). Cannot
    /// fail: `prepareDataReader` reserved what it needs.
    pub fn announceDataReader(self: *Self, subscription_handle: DDS.InstanceHandle_t) void {
        self.cbs.announce_reader(self.cbs.ctx, subscription_handle);
    }

    fn vtDeleteDataReader(ctx: *anyopaque, a_datareader: DDS.DataReader) DDS.ReturnCode_t {
        const self = cast(ctx);
        const r = found: {
            self.mu.lock();
            defer self.mu.unlock();
            for (self.readers.items, 0..) |r, i| {
                if (r.toDDSDataReader().ptr == a_datareader.ptr) {
                    // Spec §2.2.2.5.2.6: PRECONDITION_NOT_MET if the reader has
                    // outstanding loans -- check before touching anything.
                    const precondition = r.checkDeletePrecondition();
                    if (precondition != DDS.RETCODE_OK) return precondition;
                    _ = self.readers.swapRemove(i);
                    break :found r;
                }
            }
            return DDS.RETCODE_BAD_PARAMETER;
        };
        // Torn down without `mu`: deinit waits for a running listener,
        // which may call back into this Subscriber.
        self.destroyReader(r);
        return DDS.RETCODE_OK;
    }

    /// Deletes a reader already taken out of `readers`: its protocol reader,
    /// then the reader.
    fn destroyReader(self: *Self, r: *reader_mod.DataReaderImpl) void {
        r.closeProto();
        self.cbs.destroy_proto_reader(self.cbs.ctx, r.instance_handle);
        r.deinit();
    }

    /// Checks every reader's delete precondition without tearing anything
    /// down -- shared by `vtDeleteContained` below and by
    /// `participant.zig`'s own cascade, which needs an all-or-nothing check
    /// across every subscriber before any of them start tearing down.
    pub fn checkDeleteContainedPrecondition(self: *Self) DDS.ReturnCode_t {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.readers.items) |r| {
            const precondition = r.checkDeletePrecondition();
            if (precondition != DDS.RETCODE_OK) return precondition;
        }
        return DDS.RETCODE_OK;
    }

    fn vtDeleteContained(ctx: *anyopaque) DDS.ReturnCode_t {
        const self = cast(ctx);
        var taken: std.ArrayListUnmanaged(*reader_mod.DataReaderImpl) = undefined;
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (self.readers.items) |r| {
                const precondition = r.checkDeletePrecondition();
                if (precondition != DDS.RETCODE_OK) return precondition;
            }
            taken = self.readers;
            self.readers = .empty;
        }
        // Torn down without `mu`, as in delete_datareader.
        for (taken.items) |r| self.destroyReader(r);
        taken.deinit(self.alloc);
        return DDS.RETCODE_OK;
    }

    fn vtLookupDataReader(ctx: *anyopaque, topic_name: [*:0]const u8) DDS.DataReader {
        const self = cast(ctx);
        const tn_s = std.mem.span(topic_name);
        self.mu.lock();
        defer self.mu.unlock();
        for (self.readers.items) |r| {
            if (std.mem.eql(u8, r.topic_desc.get_name(), tn_s)) {
                return r.toDDSDataReader();
            }
        }
        return nil.nil_datareader;
    }

    fn vtGetDataReaders(
        ctx: *anyopaque,
        readers: ?*DDS.DataReaderSeq,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
    ) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const seq = readers orelse return DDS.RETCODE_BAD_PARAMETER;
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        if (seq._release) {
            if (seq._buffer) |ob| self.alloc.free(ob[0..seq._maximum]);
        }
        seq.* = .{};
        // Pending samples are always NOT_READ / NEW / ALIVE.
        const want_not_read = (sample_states & DDS.NOT_READ_SAMPLE_STATE) != 0;
        const want_new = (view_states & DDS.NEW_VIEW_STATE) != 0;
        const want_alive = (instance_states & DDS.ALIVE_INSTANCE_STATE) != 0;
        // Collect matching readers into a temporary list, then assign to the seq.
        var tmp = std.ArrayListUnmanaged(DDS.DataReader).empty;
        defer tmp.deinit(self.alloc);
        for (self.readers.items) |r| {
            if (want_not_read and want_new and want_alive and r.hasPendingData()) {
                tmp.append(self.alloc, r.toDDSDataReader()) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            }
        }
        if (tmp.items.len > 0) {
            const buf = self.alloc.dupe(DDS.DataReader, tmp.items) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            seq._buffer = buf.ptr;
            seq._length = @intCast(buf.len);
            seq._maximum = @intCast(buf.len);
            seq._release = true;
        }
        return DDS.RETCODE_OK;
    }

    fn vtNotifyDataReaders(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        // Listeners run after self.mu is released (a listener may call back
        // into this Subscriber); each reader is pinned so a concurrent
        // delete_datareader cannot free it meanwhile.
        var stack_buf: [16]*reader_mod.DataReaderImpl = undefined;
        var sfa = std.heap.BufferFirstAllocator.init(std.mem.sliceAsBytes(&stack_buf), self.alloc);
        const a = sfa.allocator();
        var pinned: std.ArrayListUnmanaged(*reader_mod.DataReaderImpl) = .empty;
        defer pinned.deinit(a);
        self.mu.lock();
        for (self.readers.items) |r| {
            if (!r.acquireQuiesce()) continue;
            pinned.append(a, r) catch {
                r.releaseQuiesce();
                self.mu.unlock();
                for (pinned.items) |p| p.releaseQuiesce();
                return DDS.RETCODE_OUT_OF_RESOURCES;
            };
        }
        self.mu.unlock();
        // The participant's deletion waits for the whole traversal or, from
        // one of its callbacks, follows it: the readers still pinned use
        // its listener group, which they share.
        var traversal: ListenerTraversal = .{};
        traversal.begin(if (pinned.items.len > 0) pinned.items[0].listeners.group else null);
        defer traversal.end();
        for (pinned.items, 0..) |r, i| {
            // Tracked, so a deletion of `r` from outside a callback waits for it.
            var call: ListenerCall = .{};
            var child: listener_box_mod.ChildWatch = undefined;
            child.begin();
            // Left to the reader's turn as its own kind, so DATA_ON_READERS
            // cannot take it there.
            if (r.listeners.enter(&call, listener_lane.NOTIFY_DATA_AVAILABLE)) {
                _ = r.dispatchReaderDataAvailable();
                r.listeners.leave(&call);
            }
            child.end();
            const failed = child.failed;
            r.releaseQuiesce();
            // A child's listener failed: the batch stops there, its earlier
            // effects kept (docs/design/concurrency/listeners.md#failure-after-dispatch-commit).
            if (failed) {
                for (pinned.items[i + 1 ..]) |rest| rest.releaseQuiesce();
                return DDS.RETCODE_ERROR;
            }
        }
        return DDS.RETCODE_OK;
    }

    /// Publisher's `vtSetQos`, for readers.
    fn vtSetQos(ctx: *anyopaque, qos: *const DDS.SubscriberQos) DDS.ReturnCode_t {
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
                self.readerHandles(&handles, .all) catch {
                    new_qos.deinit(self.alloc);
                    return DDS.RETCODE_OUT_OF_RESOURCES;
                };
                self.prepareDataReadersLocked(handles.items, &new_qos) catch {
                    new_qos.deinit(self.alloc);
                    return DDS.RETCODE_OUT_OF_RESOURCES;
                };
            }
            self.qos.deinit(self.alloc);
            self.qos = new_qos;
        }
        if (handles.items.len == 0) return DDS.RETCODE_OK;
        // A reader enabled meanwhile is announced by its enable as well.
        self.readerHandles(&handles, .enabled) catch unreachable;
        for (handles.items) |h| self.announceDataReader(h);
        return DDS.RETCODE_OK;
    }

    /// Publisher's `writerHandles`, for readers.
    fn readerHandles(self: *Self, out: *std.ArrayListUnmanaged(DDS.InstanceHandle_t), which: enum { all, enabled }) !void {
        self.mu.lock();
        defer self.mu.unlock();
        out.clearRetainingCapacity();
        if (which == .all) try out.ensureTotalCapacityPrecise(self.alloc, self.readers.items.len);
        for (self.readers.items) |r| {
            if (which == .enabled and !r.enabled.load(.acquire)) continue;
            if (out.items.len == out.capacity) break;
            out.appendAssumeCapacity(r.instance_handle);
        }
    }

    fn vtGetQos(ctx: *anyopaque, qos: *DDS.SubscriberQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        qos.* = self.qos.clone(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtSetListener(ctx: *anyopaque, a_listener: ?*const DDS.SubscriberListener, mask: DDS.StatusMask) DDS.ReturnCode_t {
        const self = cast(ctx);
        // A callback the setter waits for may delete this subscriber: the
        // reference keeps it until the setter is done with it.
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);
        return self.swapListener(if (a_listener) |l| l.* else DDS.noop_SubscriberListener, mask);
    }

    fn vtGetListener(ctx: *anyopaque) DDS.SubscriberListener {
        const self = cast(ctx);
        self.listener_mu.lock();
        defer self.listener_mu.unlock();
        return listener_box_mod.handOut(self.listener_box.listener);
    }

    /// Installs `new_listener` and `mask`, retiring the registration it
    /// replaces (listener_box.zig's `Retired`): a dispatch already using
    /// that one keeps it alive until it returns.
    fn swapListener(self: *Self, new_listener: DDS.SubscriberListener, mask: DDS.StatusMask) DDS.ReturnCode_t {
        // Owns the registration it was given (`adopt`): on failure the
        // old one stays installed and this one is released.
        const new_box = ListenerBox(DDS.SubscriberListener).adopt(self.alloc, new_listener) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        const upto = self.retired_listeners.install(&self.listener_mu, &self.listener_box, new_box);
        @atomicStore(DDS.StatusMask, &self.listener_mask, mask, .monotonic);
        // From application code, returns once no callback uses what it
        // replaced (docs/design/concurrency/listeners.md#replacement-completion).
        self.retired_listeners.drain(self.alloc, &self.listener_mu, upto, !listener_lane.inCallbackChain());
        return DDS.RETCODE_OK;
    }

    /// Call with no lock held. Returns a box the caller may safely read/
    /// dispatch through with no lock held; must call `releaseRef` on it when
    /// done (see listener_box.zig). `pub`: also used by `reader.zig`'s
    /// DDS 1.4 §2.2.4.1.5 "nearest enclosing non-null listener" fallback,
    /// and by this file's own coherent-access batch dispatch
    /// (`resolveDataAvailableFallback`).
    pub fn acquireListener(self: *Self) *ListenerBox(DDS.SubscriberListener) {
        self.listener_mu.lock();
        defer self.listener_mu.unlock();
        return self.listener_box.acquireLocked();
    }

    /// Second link in the DDS 1.4 §2.2.4.1.5 "nearest enclosing non-null
    /// listener" fallback chain for a contained DataReader's status events,
    /// consulted only after the reader itself had no usable listener for
    /// `field`: the callback from this level or the participant's, not yet
    /// invoked (see `listener_fallback.Resolved`), or null. A resolution
    /// keeps this entity's lifetime pinned until released. Safe to downcast
    /// `self.participant.ptr`: see `publisher.zig`'s `resolveWriterFallback`
    /// doc comment for why the parent is guaranteed alive for the whole of
    /// this call; the same reasoning applies symmetrically here.
    pub fn resolveReaderFallback(self: *Self, comptime Cb: type, comptime field: []const u8, bit: DDS.StatusMask) ?listener_fallback.Resolved(Cb) {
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

    /// The outcome of resolving (but not yet firing) `on_data_available`'s
    /// DDS 1.4 §2.2.4.1.5 fallback chain for one reader — see
    /// `resolveDataAvailableFallback`. `cb`/`listener_data` are `null`/
    /// `null` iff no level in the chain had a usable listener, matching
    /// this codebase's pre-existing "nobody wants it" behavior. Whichever
    /// level's box was acquired to produce this resolution (possibly none,
    /// if the reader itself won) is released exactly once via `release()`.
    const DataAvailableResolution = struct {
        cb: ?*const fn (*anyopaque, ?*anyopaque) callconv(.c) void,
        listener_data: ?*anyopaque,
        owner: union(enum) {
            none,
            reader: struct { box: *ListenerBox(ZZDDS.DataReaderListenerEx), alloc: std.mem.Allocator },
            subscriber: struct { box: *ListenerBox(DDS.SubscriberListener), alloc: std.mem.Allocator },
            participant: struct { box: *ListenerBox(DDS.DomainParticipantListener), alloc: std.mem.Allocator },
        },

        fn release(self: DataAvailableResolution) void {
            switch (self.owner) {
                .none => {},
                .reader => |o| o.box.releaseRef(o.alloc),
                .subscriber => |o| o.box.releaseRef(o.alloc),
                .participant => |o| o.box.releaseRef(o.alloc),
            }
        }
    };

    /// Resolves (without firing) the DDS 1.4 §2.2.4.1.5 "nearest enclosing
    /// non-null listener" chain for `r`'s `on_data_available`, walking
    /// `r` -> `self` (this Subscriber) -> `self`'s participant. Boxes are
    /// acquired eagerly (cheap: a mutex + refcount bump per level, no user
    /// code runs) so the caller — `vtBeginAccess`'s coherent-access batch
    /// dispatch — can defer the actual `cb()` call until after releasing
    /// `subscriber.mu`, while still safely holding whichever box "won"
    /// against a concurrent delete_datareader/delete_subscriber/
    /// delete_participant (matches this call site's pre-existing reason for
    /// pre-acquiring `r`'s own box before deferring the fire). Call with
    /// `subscriber.mu` held (matches the call site; `self`/`self`'s
    /// participant are therefore guaranteed alive per `publisher.zig`'s
    /// `resolveWriterFallback` doc comment).
    fn resolveDataAvailableFallback(self: *Self, r: *reader_mod.DataReaderImpl) DataAvailableResolution {
        const rbox = r.acquireListener();
        if (listener_fallback.peek("on_data_available", @atomicLoad(DDS.StatusMask, &r.listener_mask, .monotonic), DDS.DATA_AVAILABLE_STATUS, rbox.listener)) |cb| {
            return .{ .cb = cb, .listener_data = rbox.listener.listener_data, .owner = .{ .reader = .{ .box = rbox, .alloc = r.alloc } } };
        }
        rbox.releaseRef(r.alloc);

        const sbox = self.acquireListener();
        if (listener_fallback.peek("on_data_available", @atomicLoad(DDS.StatusMask, &self.listener_mask, .monotonic), DDS.DATA_AVAILABLE_STATUS, sbox.listener)) |cb| {
            return .{ .cb = cb, .listener_data = sbox.listener.listener_data, .owner = .{ .subscriber = .{ .box = sbox, .alloc = self.alloc } } };
        }
        sbox.releaseRef(self.alloc);

        if (nil.isNil(self.participant)) return .{ .cb = null, .listener_data = null, .owner = .none };
        const p: *participant_mod.DomainParticipantImpl = @ptrCast(@alignCast(self.participant.ptr));
        const pbox = p.acquireListener();
        if (listener_fallback.peek("on_data_available", @atomicLoad(DDS.StatusMask, &p.listener_mask, .monotonic), DDS.DATA_AVAILABLE_STATUS, pbox.listener)) |cb| {
            return .{ .cb = cb, .listener_data = pbox.listener.listener_data, .owner = .{ .participant = .{ .box = pbox, .alloc = p.alloc } } };
        }
        pbox.releaseRef(p.alloc);

        return .{ .cb = null, .listener_data = null, .owner = .none };
    }

    /// Maximum time a coherent writer may go without starting or ending a set
    /// before begin_access stops waiting on it.
    const coherent_idle_gate_ns: i64 = 5 * std.time.ns_per_s;

    const ListenerSnaps = std.ArrayListUnmanaged(ListenerSnap);
    const ListenerSnap = struct {
        dr: DDS.DataReader,
        resolution: DataAvailableResolution,
    };

    /// With `r.mu` held: if `r` has samples to take, wake its WaitSets and
    /// queue its on_data_available for after subscriber.mu is released.
    /// Releases `r.mu`.
    fn notifyExposedUnlock(self: *Self, r: *reader_mod.DataReaderImpl, listener_snaps: *ListenerSnaps) void {
        // Only notify if this reader actually has samples -- a reader with
        // nothing exposed must not generate a spurious on_data_available or
        // WaitSet wakeup.
        const has_data = r.pending.items.len > 0;
        // Fire WaitSet wakeups while subscriber.mu is held to prevent
        // use-after-free from a concurrent delete_datareader.
        // data_notifiers are exclusively WaitSet-internal wakeup callbacks
        // (registered only by ReadConditionImpl/QueryConditionImpl via
        // addDataNotifier).  They acquire only WaitSet.cv_mu — never
        // subscriber.mu or reader.mu — so holding both locks here is safe.
        if (has_data) {
            for (r.data_notifiers.items) |n| n.on_data(n.ctx);
        }
        r.mu.unlock();
        if (has_data) {
            r.last_received_ns.store(r.timer_clock.nowNs(), .monotonic);
            if (r.status_cond) |sc| sc.notifyWakeup();
            if (r.listeners.post(DDS.DATA_AVAILABLE_STATUS)) return;
            const resolution = self.resolveDataAvailableFallback(r);
            // Reserved before the claim, so a failed allocation leaves the
            // status changed for a later notification instead of consumed.
            listener_snaps.ensureUnusedCapacity(self.alloc, 1) catch {
                resolution.release();
                return;
            };
            // Claimed now, while subscriber.mu keeps `r` alive: a callback
            // resets DATA_AVAILABLE before it runs (see
            // DataReaderImpl.dispatchDataAvailable), and one with nothing
            // left to claim doesn't run.
            if (resolution.cb != null and !r.claimDataAvailable()) {
                resolution.release();
                return;
            }
            listener_snaps.appendAssumeCapacity(.{
                .dr = r.toDDSDataReader(),
                .resolution = resolution,
            });
        }
    }

    const GroupSetKey = struct { publisher: proto.Guid, id: proto.SequenceNumber };
    const GroupSetVerdict = enum { wait, deliver, discard };

    /// GROUP-scope begin_access (RTPS 2.5 §8.7.6): expose whole group coherent
    /// sets, each assembled from the parts its publisher's writers sent to this
    /// subscriber's readers.  A group set is ready once every such writer is
    /// done with it, and is discarded if any part is incomplete.  Exposes at
    /// most one set per publisher, its oldest.  Called with `mu` held.
    fn beginGroupCoherentAccessLocked(self: *Self, now_ns: i64, listener_snaps: *ListenerSnaps) void {
        const exposed = self.alloc.alloc(bool, self.readers.items.len) catch return;
        defer self.alloc.free(exposed);
        @memset(exposed, false);

        var settled: std.ArrayListUnmanaged(proto.Guid) = .empty;
        defer settled.deinit(self.alloc);
        while (self.oldestGroupSetLocked(settled.items)) |key| {
            switch (self.groupSetVerdictLocked(key, now_ns)) {
                .wait => settled.append(self.alloc, key.publisher) catch break,
                .discard => self.takeGroupSetLocked(key, false, exposed),
                .deliver => {
                    self.takeGroupSetLocked(key, true, exposed);
                    settled.append(self.alloc, key.publisher) catch break;
                },
            }
        }
        self.beginPositionalCoherentAccessLocked(now_ns, exposed);
        self.pruneGroupSetsDoneLocked();

        for (self.readers.items, exposed) |r, e| {
            if (!e) continue;
            r.mu.lock();
            self.notifyExposedUnlock(r, listener_snaps);
        }
    }

    /// Drop `group_sets_done` entries for publishers no reader has a matched
    /// writer or a queued part from.
    fn pruneGroupSetsDoneLocked(self: *Self) void {
        var i: usize = 0;
        while (i < self.group_sets_done.count()) {
            const publisher = self.group_sets_done.keys()[i];
            const heard = for (self.readers.items) |r| {
                if (hearsFromPublisher(r, publisher)) break true;
            } else false;
            if (heard) {
                i += 1;
            } else {
                self.group_sets_done.swapRemoveAt(i);
            }
        }
    }

    fn hearsFromPublisher(r: *reader_mod.DataReaderImpl, publisher: proto.Guid) bool {
        r.mu.lock();
        defer r.mu.unlock();
        var it = r.coherent_writers.valueIterator();
        while (it.next()) |cw| {
            if (cw.publisher.eql(publisher)) return true;
        }
        for (r.coherent_committed.items) |part| {
            if (part.publisher.eql(publisher)) return true;
        }
        return false;
    }

    /// The oldest queued group set of a publisher not in `skip`.
    fn oldestGroupSetLocked(self: *Self, skip: []const proto.Guid) ?GroupSetKey {
        var best: ?GroupSetKey = null;
        for (self.readers.items) |r| {
            r.mu.lock();
            defer r.mu.unlock();
            for (r.coherent_committed.items) |part| {
                const id = part.group_cs orelse continue;
                if (best) |b| {
                    if (part.publisher.eql(b.publisher) and id < b.id) best.?.id = id;
                    continue;
                }
                const skipped = for (skip) |p| {
                    if (p.eql(part.publisher)) break true;
                } else false;
                if (!skipped) best = .{ .publisher = part.publisher, .id = id };
            }
        }
        return best;
    }

    fn groupSetVerdictLocked(self: *Self, key: GroupSetKey, now_ns: i64) GroupSetVerdict {
        if (self.group_sets_done.get(key.publisher)) |done| {
            if (key.id <= done) return .discard;
        }
        var verdict: GroupSetVerdict = .deliver;
        for (self.readers.items) |r| {
            r.mu.lock();
            defer r.mu.unlock();
            for (r.coherent_committed.items) |part| {
                if (part.group_cs == key.id and part.publisher.eql(key.publisher) and !part.complete)
                    return .discard;
            }
            var it = r.coherent_writers.iterator();
            while (it.next()) |e| {
                const cw = e.value_ptr;
                // Until its match completes, a writer's parts may belong to any
                // publisher's sets.
                if (!cw.publisher_known) {
                    verdict = .wait;
                    continue;
                }
                if (!cw.publisher.eql(key.publisher)) continue;
                if (cw.group_ids == false) continue;
                // The writer may have had a part of this set the reader never got.
                if (cw.complete_from > key.id) return .discard;
                if (if (cw.done_through) |d| d >= key.id else false) continue;
                // A part of this set, or of an earlier one, is on its way: wait
                // for it however long it takes; unmatching the writer ends the
                // wait.  A writer with nothing in progress stops holding the
                // set back once idle past the gate.
                const in_progress = if (r.coherent_wip.get(e.key_ptr.*)) |w|
                    (if (w.group_cs) |g| g <= key.id else false)
                else
                    false;
                if (in_progress or now_ns - cw.last_progress_ns < coherent_idle_gate_ns) verdict = .wait;
            }
        }
        return verdict;
    }

    /// Expose (`deliver`) or drop every reader's parts of group set `key`.
    fn takeGroupSetLocked(self: *Self, key: GroupSetKey, deliver: bool, exposed: []bool) void {
        const gop = self.group_sets_done.getOrPut(self.alloc, key.publisher) catch null;
        if (gop) |g| g.value_ptr.* = if (g.found_existing) @max(g.value_ptr.*, key.id) else key.id;
        for (self.readers.items, exposed) |r, *e| {
            r.mu.lock();
            defer r.mu.unlock();
            var i: usize = 0;
            while (i < r.coherent_committed.items.len) {
                const part = r.coherent_committed.items[i];
                if (part.group_cs != key.id or !part.publisher.eql(key.publisher)) {
                    i += 1;
                    continue;
                }
                if (deliver) {
                    r.promoteCommittedSetLocked(i);
                    e.* = true;
                } else {
                    r.discardCommittedSetLocked(i);
                }
            }
        }
    }

    /// GROUP-scope sets from writers that send no group set id (no
    /// PID_GROUP_COHERENT_SET): with nothing to tell which parts belong
    /// together, take the oldest from each reader once every reader with such
    /// a writer has one or nothing in flight, and discard them all if any is
    /// incomplete.
    fn beginPositionalCoherentAccessLocked(self: *Self, now_ns: i64, exposed: []bool) void {
        var any = false;
        for (self.readers.items) |r| {
            r.mu.lock();
            defer r.mu.unlock();
            if (firstIdlessPart(r) != null) {
                any = true;
                continue;
            }
            if (r.sub_matched_current == 0) continue;
            var wip_it = r.coherent_wip.valueIterator();
            const set_in_flight = while (wip_it.next()) |w| {
                if (w.group_cs == null) break true;
            } else false;
            // A writer's next set may be about to arrive (its writers end their
            // sets one after another); an idle writer stops holding it back.
            var cw_it = r.coherent_writers.valueIterator();
            const idless_writer = while (cw_it.next()) |cw| {
                if (cw.group_ids != true) break true;
            } else false;
            const next_set_due = idless_writer and r.pending.items.len == 0 and
                now_ns - r.last_coherent_wip_start_ns < coherent_idle_gate_ns;
            if (set_in_flight or next_set_due) return;
        }
        if (!any) return;
        var complete = true;
        for (self.readers.items) |r| {
            r.mu.lock();
            defer r.mu.unlock();
            if (firstIdlessPart(r)) |i| {
                if (!r.coherent_committed.items[i].complete) complete = false;
            }
        }
        for (self.readers.items, exposed) |r, *e| {
            r.mu.lock();
            defer r.mu.unlock();
            const i = firstIdlessPart(r) orelse continue;
            if (complete) {
                r.promoteCommittedSetLocked(i);
                e.* = true;
            } else {
                r.discardCommittedSetLocked(i);
            }
        }
    }

    fn firstIdlessPart(r: *reader_mod.DataReaderImpl) ?usize {
        for (r.coherent_committed.items, 0..) |part, i| {
            if (part.group_cs == null) return i;
        }
        return null;
    }

    fn vtBeginAccess(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        const pres = self.presentationQos();
        if (!pres.coherent_access and !pres.ordered_access) return DDS.RETCODE_OK;

        // Snapshot of listener state for readers that received a coherent commit.
        // Captured under subscriber.mu so we can fire callbacks safely after the
        // lock is released.  Avoids use-after-free from a concurrent delete_datareader:
        // delete_datareader must acquire subscriber.mu, so it cannot free a reader
        // while we are still accessing its fields inside the lock.
        //
        // `resolution` is already the outcome of the full DDS 1.4 §2.2.4.1.5
        // reader -> subscriber -> participant fallback walk (see
        // `resolveDataAvailableFallback`), not just the reader's own box —
        // resolved eagerly here (cheap: mutex + refcount bump per level, no
        // user code runs) so the walk itself, like the reader-only box
        // acquire it replaces, doesn't need to touch `r`/`self`/the
        // participant again after the lock below is released.
        var listener_snaps: ListenerSnaps = .empty;
        // Each entry's acquired box reference is released by the dispatch
        // loop below (the normal path) or, if this function returns before
        // reaching it, by this defer instead — never both: the dispatch
        // loop clears the list after releasing, so this is a no-op then.
        defer {
            for (listener_snaps.items) |snap| snap.resolution.release();
            listener_snaps.deinit(self.alloc);
        }

        // Snapshot time before acquiring any lock — nanoTimestamp() is a vDSO call
        // but still avoids holding the lock longer than necessary.  All readers in
        // the loop are evaluated against the same instant, which is more consistent.
        const now_ns = time_mod.nanoTimestamp();

        self.mu.lock();

        // COHERENT ACCESS: expose complete coherent sets so the application sees a
        // consistent view.  Per DDS PRESENTATION QoS (§2.2.3.6), cross-reader
        // synchronization is only required for GROUP_PRESENTATION.  For
        // INSTANCE/TOPIC scope, each DataReader's coherent sets are independent:
        // expose its oldest complete one without waiting on sibling readers
        // (which may be matched to entirely different, independently-paced
        // remote writers).
        if (pres.coherent_access) {
            if (pres.access_scope == .GROUP_PRESENTATION_QOS) {
                self.beginGroupCoherentAccessLocked(now_ns, &listener_snaps);
            } else {
                for (self.readers.items) |r| {
                    r.mu.lock();
                    r.commitCoherentPendingLocked();
                    self.notifyExposedUnlock(r, &listener_snaps);
                }
            }
        }

        // ORDERED ACCESS: sort each reader's pending queue so that take() returns
        // samples in presentation order.  Must happen after coherent commit so
        // newly committed samples are included.
        if (pres.ordered_access) {
            for (self.readers.items) |r| {
                r.mu.lock();
                switch (pres.access_scope) {
                    // INSTANCE: group samples by instance handle so all samples of
                    // instance X are consecutive; break ties with group_seq_num.
                    .INSTANCE_PRESENTATION_QOS => std.mem.sort(
                        *reader_mod.PendingChange,
                        r.pending.items,
                        {},
                        pendingInstanceLessThan,
                    ),
                    // TOPIC / GROUP: preserve publisher write order across instances.
                    else => std.mem.sort(
                        *reader_mod.PendingChange,
                        r.pending.items,
                        {},
                        pendingLessThan,
                    ),
                }
                // Watermark: only serve samples present at begin_access time.
                // New samples appended by the inbound path after this sort are
                // withheld until end_access() clears the watermark, preventing
                // unsorted arrivals from breaking the presentation-order guarantee.
                r.ordered_access_watermark = r.pending.items.len;
                r.mu.unlock();
            }
        }

        self.mu.unlock();

        // Fire listener callbacks without any lock held, using pre-captured
        // snapshots — each carrying its own acquired ListenerBox reference,
        // so a concurrent replace/delete on the owning reader can't free the
        // listener's native context out from under this dispatch (see
        // listener_box.zig). Released here, then the list is cleared so the
        // top-level defer (a safety net for an early-return path) doesn't
        // double-release.
        for (listener_snaps.items) |snap| {
            if (snap.resolution.cb) |cb| {
                listener_box_mod.enterCall();
                defer listener_box_mod.leaveCall();
                cb(snap.dr.vtable.get_c_abi_handle(snap.dr.ptr), snap.resolution.listener_data);
            }
            snap.resolution.release();
        }
        listener_snaps.clearRetainingCapacity();
        return DDS.RETCODE_OK;
    }

    fn vtEndAccess(ctx: *anyopaque) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self: *Self = @ptrCast(@alignCast(ctx));
        const pres = self.presentationQos();
        if (pres.ordered_access) {
            for (self.readers.items) |r| {
                r.mu.lock();
                r.endOrderedAccessLocked();
                r.mu.unlock();
            }
        }
        return DDS.RETCODE_OK;
    }

    fn pendingLessThan(_: void, a: *reader_mod.PendingChange, b: *reader_mod.PendingChange) bool {
        const a_gsn = a.group_seq_num orelse std.math.maxInt(i64);
        const b_gsn = b.group_seq_num orelse std.math.maxInt(i64);
        return a_gsn < b_gsn;
    }

    fn pendingInstanceLessThan(_: void, a: *reader_mod.PendingChange, b: *reader_mod.PendingChange) bool {
        if (a.info.instance_handle != b.info.instance_handle)
            return a.info.instance_handle < b.info.instance_handle;
        const a_gsn = a.group_seq_num orelse std.math.maxInt(i64);
        const b_gsn = b.group_seq_num orelse std.math.maxInt(i64);
        return a_gsn < b_gsn;
    }

    // NOT gated on enabled state: a pure navigational getter, same category
    // as get_instance_handle -- see publisher.zig's identical comment.
    fn vtGetParticipant(ctx: *anyopaque) DDS.DomainParticipant {
        return cast(ctx).participant;
    }

    // NOT gated on enabled state -- see publisher.zig's vtSetDefaultDwQos/
    // vtGetDefaultDwQos comment for the empirically-confirmed reason
    // (integration-tests/zig/enable-defer).
    fn vtSetDefaultDrQos(ctx: *anyopaque, qos: *const DDS.DataReaderQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        if (!qos_change.consistent(DDS.DataReaderQos, qos)) return DDS.RETCODE_INCONSISTENT_POLICY;
        self.default_dr_qos.set(self.alloc, qos) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtGetDefaultDrQos(ctx: *anyopaque, qos: *DDS.DataReaderQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        qos.* = self.default_dr_qos.get(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtCopyFromTopicQos(ctx: *anyopaque, dr_qos: *DDS.DataReaderQos, topic_qos: *const DDS.TopicQos) DDS.ReturnCode_t {
        // Copy the subset of TopicQos fields that apply to DataReader.
        // DATA_REPRESENTATION too (DDS-XTypes 1.3 §7.6.3.1.1): a copy,
        // replacing the list `dr_qos` owned. First, so nothing changes if it
        // cannot be made.
        const alloc = cast(ctx).alloc;
        const repr = topic_qos.data_representation.value.clone(alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        dr_qos.data_representation.value.deinit(alloc);
        dr_qos.data_representation.value = repr;
        dr_qos.durability = topic_qos.durability;
        dr_qos.deadline = topic_qos.deadline;
        dr_qos.latency_budget = topic_qos.latency_budget;
        dr_qos.liveliness = topic_qos.liveliness;
        dr_qos.reliability = topic_qos.reliability;
        dr_qos.destination_order = topic_qos.destination_order;
        dr_qos.history = topic_qos.history;
        dr_qos.resource_limits = topic_qos.resource_limits;
        dr_qos.ownership = topic_qos.ownership;
        return DDS.RETCODE_OK;
    }

    fn vtDeinit(ctx: *anyopaque) void {
        cast(ctx).deinit();
    }

    fn getStatusFn(entity_ptr: *anyopaque) DDS.StatusMask {
        const self = cast(entity_ptr);
        const data_on_readers: DDS.StatusMask = if (self.data_on_readers.load(.acquire)) DDS.DATA_ON_READERS_STATUS else 0;
        self.mu.lock();
        defer self.mu.unlock();
        return self.status_changes | data_on_readers;
    }

    fn cast(ctx: *anyopaque) *Self {
        return @ptrCast(@alignCast(ctx));
    }
};
