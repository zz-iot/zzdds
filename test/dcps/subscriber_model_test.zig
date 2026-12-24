//! Subscriber presentation/read-side model tests.
//!
//! These tests bypass discovery, transport, and timers.  They populate
//! DataReaderImpl presentation buffers directly, then drive the real
//! Subscriber.begin_access() state machine beside a small independent model.

const std = @import("std");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const dcps = zzdds.dcps;
const filter_mod = dcps.filter;
const proto = zzdds.protocol;
const time_mod = zzdds.util.time;
const rtps = zzdds.rtps;

const testing = std.testing;

const DataReaderImpl = dcps.DataReaderImpl;
const PendingChange = dcps.PendingChange;
const CoherentWipEntry = dcps.CoherentWipEntry;
const SubscriberImpl = dcps.SubscriberImpl;

const GUID_A = proto.Guid{
    .prefix = .{ .bytes = @as([12]u8, @splat(0xA1)) },
    .entity_id = rtps.EntityIds.sedp_builtin_publications_writer,
};

const ModelChange = struct {
    id: u8,
    instance: DDS.InstanceHandle_t,
    group_seq_num: ?i64 = null,
};

const ModelReader = struct {
    pending: std.ArrayListUnmanaged(ModelChange) = .empty,
    committed: std.ArrayListUnmanaged(std.ArrayListUnmanaged(ModelChange)) = .empty,

    fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        self.pending.deinit(alloc);
        for (self.committed.items) |*set| set.deinit(alloc);
        self.committed.deinit(alloc);
    }

    fn addPending(self: *@This(), alloc: std.mem.Allocator, ch: ModelChange) !void {
        try self.pending.append(alloc, ch);
    }

    fn addCommitted(self: *@This(), alloc: std.mem.Allocator, changes: []const ModelChange) !void {
        var set: std.ArrayListUnmanaged(ModelChange) = .empty;
        errdefer set.deinit(alloc);
        try set.appendSlice(alloc, changes);
        try self.committed.append(alloc, set);
    }
};

const Harness = struct {
    alloc: std.mem.Allocator,
    clock: *time_mod.ManualClock,
    sub: *SubscriberImpl,
    next_handle: DDS.InstanceHandle_t = 1,

    fn init(alloc: std.mem.Allocator, presentation: DDS.PresentationQosPolicy) !Harness {
        const clock = try alloc.create(time_mod.ManualClock);
        errdefer alloc.destroy(clock);
        clock.* = time_mod.ManualClock.init(0);
        var qos = DDS.SubscriberQos{};
        qos.presentation = presentation;
        const cbs = dcps.SubscriberParticipantCbs{
            .ctx = undefined,
            .is_participant_enabled = struct {
                fn f(_: *anyopaque) bool {
                    return true;
                }
            }.f,
            .retain_topic = struct {
                fn f(_: *anyopaque, _: *anyopaque) ?zzdds.dcps.TopicUse {
                    return .none;
                }
            }.f,
            .create_proto_reader = createProtoReader,
            .destroy_proto_reader = destroyProtoReader,
            .register_incompat_qos = registerIncompatQos,
            .register_matched_notify = registerMatchedNotify,
            .prepare_readers = prepareReaders,
            .prepare_reader_qos = prepareReaderQos,
            .announce_reader = announceReader,
            .timer_clock = clock.clock(),
            .register_timer_notify = registerTimerNotify,
            .register_get_field_refresh = registerGetFieldRefresh,
            .register_wlp_alive_notify = registerWlpAliveNotify,
        };
        const sub = try SubscriberImpl.init(
            alloc,
            dcps.nil_participant,
            cbs,
            .{},
            qos,
            dcps.nil_sub_listener,
            0,
            1,
        );
        return .{ .alloc = alloc, .clock = clock, .sub = sub };
    }

    fn deinit(self: *@This()) void {
        self.sub.deinit();
        self.alloc.destroy(self.clock);
    }

    fn makeReader(self: *@This()) !*DataReaderImpl {
        const handle = self.next_handle;
        self.next_handle += 1;
        const dr = try self.alloc.create(DataReaderImpl);
        dr.* = .{
            .alloc = self.alloc,
            .topic_desc = dcps.nil_topic_description,
            .subscriber = self.sub.toDDSSubscriber(),
            .proto_reader = undefined,
            .qos = .{},
            .listener_ex_box = try zzdds.util.listener_box.ListenerBox(zzdds.ZZDDS.DataReaderListenerEx).create(self.alloc, zzdds.ZZDDS.noop_DataReaderListenerEx),
            .listener_mask = 0,
            .instance_handle = handle,
            .status_changes = 0,
            .status_cond = null,
            .timer_clock = self.clock.clock(),
            .last_received_ns = .init(self.clock.clock().nowNs()),
            .data_notifiers = .empty,
            .read_conditions = .empty,
            .pending = .empty,
            .coherent_wip = .{},
            .coherent_committed = .empty,
            .coherent_committed_ready = false,
            .mu = .{},
            .subscriber_presentation = self.sub.qos.presentation,
        };
        try self.sub.readers.append(self.alloc, dr);
        return dr;
    }

    fn beginAccess(self: *@This()) !void {
        const dds_sub = self.sub.toDDSSubscriber();
        try testing.expectEqual(DDS.RETCODE_OK, dds_sub.vtable.begin_access(dds_sub.ptr));
    }

    fn createProtoReader(
        _: *anyopaque,
        _: ?*zzdds.dcps.TopicImpl,
        _: []const u8,
        _: []const u8,
        _: DDS.DataReaderQos,
        _: DDS.PresentationQosPolicy,
        _: *DDS.InstanceHandle_t,
        _: *proto.Guid,
    ) anyerror!proto.ProtocolReader {
        return error.Unused;
    }

    fn destroyProtoReader(_: *anyopaque, _: DDS.InstanceHandle_t) void {}
    fn registerIncompatQos(_: *anyopaque, _: DDS.InstanceHandle_t, _: *anyopaque, _: *const fn (*anyopaque, i32) void) void {}
    fn registerMatchedNotify(_: *anyopaque, _: DDS.InstanceHandle_t, _: *anyopaque, _: *const fn (*anyopaque) void) void {}
    fn prepareReaders(_: *anyopaque, _: []const DDS.InstanceHandle_t, _: []const []const u8, _: []const u8, _: DDS.PresentationQosPolicy) anyerror!void {}
    fn prepareReaderQos(_: *anyopaque, _: DDS.InstanceHandle_t, _: *const DDS.DataReaderQos) anyerror!void {}
    fn announceReader(_: *anyopaque, _: DDS.InstanceHandle_t) void {}
    fn registerTimerNotify(_: *anyopaque, _: DDS.InstanceHandle_t, _: *anyopaque, _: *const fn (*anyopaque, i64) void, _: *const fn (*anyopaque) ?i64, _: *const fn (*anyopaque) bool, _: *const fn (*anyopaque) void) void {}
    fn registerGetFieldRefresh(_: *anyopaque, _: DDS.InstanceHandle_t, _: []const u8, _: *anyopaque, _: *const fn (*anyopaque, ?filter_mod.CdrFieldGetter, zzdds.rtps.history.KeyHashers) void) void {
        // unchanged: no field lookups exercised by these tests
    }
    fn registerWlpAliveNotify(_: *anyopaque, _: DDS.InstanceHandle_t, _: *anyopaque, _: *const fn (*anyopaque, zzdds.protocol.GuidPrefix, u8) void) void {}
};

fn modelBeginAccess(
    alloc: std.mem.Allocator,
    presentation: DDS.PresentationQosPolicy,
    readers: []const *ModelReader,
) !void {
    if (presentation.coherent_access) {
        var all_ready = true;
        var any_committed = false;
        for (readers) |r| {
            if (r.committed.items.len > 0) any_committed = true;
        }
        if (!any_committed) all_ready = false;
        if (all_ready and readers.len > 0) {
            for (readers) |r| {
                if (r.committed.items.len == 0) continue;
                var first = r.committed.orderedRemove(0);
                defer first.deinit(alloc);
                try r.pending.appendSlice(alloc, first.items);
            }
        }
    }

    if (presentation.ordered_access) {
        for (readers) |r| {
            switch (presentation.access_scope) {
                .INSTANCE_PRESENTATION_QOS => std.mem.sort(ModelChange, r.pending.items, {}, modelInstanceLessThan),
                else => std.mem.sort(ModelChange, r.pending.items, {}, modelLessThan),
            }
        }
    }
}

fn modelLessThan(_: void, a: ModelChange, b: ModelChange) bool {
    return gsnOrMax(a) < gsnOrMax(b);
}

fn modelInstanceLessThan(_: void, a: ModelChange, b: ModelChange) bool {
    if (a.instance != b.instance) return a.instance < b.instance;
    return gsnOrMax(a) < gsnOrMax(b);
}

fn gsnOrMax(ch: ModelChange) i64 {
    return ch.group_seq_num orelse std.math.maxInt(i64);
}

fn sampleInfo(instance: DDS.InstanceHandle_t) DDS.SampleInfo {
    return .{
        .sample_state = DDS.NOT_READ_SAMPLE_STATE,
        .view_state = DDS.NEW_VIEW_STATE,
        .instance_state = DDS.ALIVE_INSTANCE_STATE,
        .instance_handle = instance,
        .valid_data = true,
    };
}

fn makePending(alloc: std.mem.Allocator, ch: ModelChange) !PendingChange {
    const data = try alloc.dupe(u8, &.{ch.id});
    return .{
        .data = data,
        .alloc = alloc,
        .info = sampleInfo(ch.instance),
        .group_seq_num = ch.group_seq_num,
    };
}

fn addPending(alloc: std.mem.Allocator, dr: *DataReaderImpl, ch: ModelChange) !void {
    const pc = try alloc.create(PendingChange);
    errdefer alloc.destroy(pc);
    pc.* = try makePending(alloc, ch);
    try dr.pending.append(alloc, pc);
}

fn addCommitted(alloc: std.mem.Allocator, dr: *DataReaderImpl, changes: []const ModelChange) !void {
    var set: std.ArrayListUnmanaged(PendingChange) = .empty;
    errdefer {
        for (set.items) |pc| pc.deinit();
        set.deinit(alloc);
    }
    for (changes) |ch| try set.append(alloc, try makePending(alloc, ch));
    try dr.coherent_committed.append(alloc, .{
        .samples = set,
        .writer_guid = GUID_A,
        .publisher = GUID_A,
        .group_cs = null,
        .complete = true,
    });
    dr.coherent_committed_ready = true;
}

fn addWip(alloc: std.mem.Allocator, dr: *DataReaderImpl, writer_guid: proto.Guid, changes: []const ModelChange) !void {
    var entry: CoherentWipEntry = .{ .cs = 1, .intact = true };
    errdefer {
        for (entry.samples.items) |pc| pc.deinit();
        entry.samples.deinit(alloc);
    }
    for (changes) |ch| try entry.samples.append(alloc, try makePending(alloc, ch));
    try dr.coherent_wip.put(alloc, writer_guid, entry);
}

fn clearWip(alloc: std.mem.Allocator, dr: *DataReaderImpl, writer_guid: proto.Guid) void {
    if (dr.coherent_wip.fetchRemove(writer_guid)) |kv| {
        var entry = kv.value;
        for (entry.samples.items) |pc| pc.deinit();
        entry.samples.deinit(alloc);
    }
}

fn expectReaderMatchesModel(dr: *DataReaderImpl, model: *const ModelReader) !void {
    dr.mu.lock();
    defer dr.mu.unlock();
    try testing.expectEqual(model.pending.items.len, dr.pending.items.len);
    for (model.pending.items, dr.pending.items) |exp, got| {
        try testing.expectEqual(@as(usize, 1), got.data.len);
        try testing.expectEqual(exp.id, got.data[0]);
        try testing.expectEqual(exp.instance, got.info.instance_handle);
        try testing.expectEqual(exp.group_seq_num, got.group_seq_num);
    }
    try testing.expectEqual(model.committed.items.len > 0, dr.coherent_committed_ready);
}

test "vtDeleteDataReader: refuses PRECONDITION_NOT_MET while the reader has an outstanding read-loan" {
    const alloc = testing.allocator;
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    const dr = try h.makeReader();
    try addPending(alloc, dr, .{ .id = 'A', .instance = 1 });

    const pinned = try dr.pinSamplesForLoan(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);
    defer alloc.free(pinned);
    try testing.expectEqual(@as(usize, 1), pinned.len);

    const dds_sub = h.sub.toDDSSubscriber();
    const dds_dr = dr.toDDSDataReader();
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, dds_sub.vtable.delete_datareader(dds_sub.ptr, dds_dr));
    // Refused: still tracked, untouched.
    try testing.expectEqual(@as(usize, 1), h.sub.readers.items.len);

    dr.releasePinnedSamples(pinned);
    try testing.expectEqual(DDS.RETCODE_OK, dds_sub.vtable.delete_datareader(dds_sub.ptr, dds_dr));
    try testing.expectEqual(@as(usize, 0), h.sub.readers.items.len);
}

test "vtDeleteContained (Subscriber): all-or-nothing -- refuses and tears down nothing while any reader has an outstanding read-loan" {
    const alloc = testing.allocator;
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    const dr1 = try h.makeReader();
    const dr2 = try h.makeReader();
    try addPending(alloc, dr1, .{ .id = 'A', .instance = 1 });
    try addPending(alloc, dr2, .{ .id = 'B', .instance = 1 });

    // Only dr2 is loaned -- the check must still refuse the whole call and
    // leave dr1 (which has no outstanding loan) untouched too.
    const pinned = try dr2.pinSamplesForLoan(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);
    defer alloc.free(pinned);
    try testing.expectEqual(@as(usize, 1), pinned.len);

    const dds_sub = h.sub.toDDSSubscriber();
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, dds_sub.vtable.delete_contained_entities(dds_sub.ptr));
    try testing.expectEqual(@as(usize, 2), h.sub.readers.items.len);

    dr2.releasePinnedSamples(pinned);
    try testing.expectEqual(DDS.RETCODE_OK, dds_sub.vtable.delete_contained_entities(dds_sub.ptr));
    try testing.expectEqual(@as(usize, 0), h.sub.readers.items.len);
}

test "subscriber model: begin_access exposes one committed coherent set per call" {
    const alloc = testing.allocator;
    var presentation = DDS.PresentationQosPolicy{};
    presentation.coherent_access = true;
    var h = try Harness.init(alloc, presentation);
    defer h.deinit();
    const dr = try h.makeReader();
    var model = ModelReader{};
    defer model.deinit(alloc);

    try addCommitted(alloc, dr, &.{ .{ .id = 'A', .instance = 1 }, .{ .id = 'B', .instance = 1 } });
    try model.addCommitted(alloc, &.{ .{ .id = 'A', .instance = 1 }, .{ .id = 'B', .instance = 1 } });
    try addCommitted(alloc, dr, &.{.{ .id = 'C', .instance = 1 }});
    try model.addCommitted(alloc, &.{.{ .id = 'C', .instance = 1 }});

    try h.beginAccess();
    try modelBeginAccess(alloc, presentation, &.{&model});
    try expectReaderMatchesModel(dr, &model);

    try h.beginAccess();
    try modelBeginAccess(alloc, presentation, &.{&model});
    try expectReaderMatchesModel(dr, &model);
}

test "subscriber model: WIP for next set does not block committed set delivery" {
    const alloc = testing.allocator;
    var presentation = DDS.PresentationQosPolicy{};
    presentation.coherent_access = true;
    var h = try Harness.init(alloc, presentation);
    defer h.deinit();
    const dr1 = try h.makeReader();
    const dr2 = try h.makeReader();
    var m1 = ModelReader{};
    defer m1.deinit(alloc);
    var m2 = ModelReader{};
    defer m2.deinit(alloc);

    try addCommitted(alloc, dr1, &.{.{ .id = 'A', .instance = 1 }});
    try m1.addCommitted(alloc, &.{.{ .id = 'A', .instance = 1 }});
    try addCommitted(alloc, dr2, &.{.{ .id = 'B', .instance = 2 }});
    try m2.addCommitted(alloc, &.{.{ .id = 'B', .instance = 2 }});
    // dr2 also has WIP for the *next* coherent set — this must not block
    // delivery of the already-committed set on dr2 or dr1.
    try addWip(alloc, dr2, GUID_A, &.{.{ .id = 'C', .instance = 2 }});

    try h.beginAccess();
    try modelBeginAccess(alloc, presentation, &.{ &m1, &m2 });
    try expectReaderMatchesModel(dr1, &m1);
    try expectReaderMatchesModel(dr2, &m2);

    // Clearing the WIP changes nothing for the already-consumed committed sets.
    clearWip(alloc, dr2, GUID_A);
    try h.beginAccess();
    try modelBeginAccess(alloc, presentation, &.{ &m1, &m2 });
    try expectReaderMatchesModel(dr1, &m1);
    try expectReaderMatchesModel(dr2, &m2);
}

test "subscriber model: ordered access sorts pending by presentation scope" {
    const alloc = testing.allocator;

    var group_presentation = DDS.PresentationQosPolicy{};
    group_presentation.ordered_access = true;
    group_presentation.access_scope = .GROUP_PRESENTATION_QOS;
    var h_group = try Harness.init(alloc, group_presentation);
    defer h_group.deinit();
    const dr_group = try h_group.makeReader();
    var m_group = ModelReader{};
    defer m_group.deinit(alloc);

    const changes = [_]ModelChange{
        .{ .id = 'A', .instance = 1, .group_seq_num = 3 },
        .{ .id = 'B', .instance = 2, .group_seq_num = 1 },
        .{ .id = 'C', .instance = 1, .group_seq_num = 2 },
    };
    for (changes) |ch| {
        try addPending(alloc, dr_group, ch);
        try m_group.addPending(alloc, ch);
    }
    try h_group.beginAccess();
    try modelBeginAccess(alloc, group_presentation, &.{&m_group});
    try expectReaderMatchesModel(dr_group, &m_group);

    var instance_presentation = DDS.PresentationQosPolicy{};
    instance_presentation.ordered_access = true;
    instance_presentation.access_scope = .INSTANCE_PRESENTATION_QOS;
    var h_instance = try Harness.init(alloc, instance_presentation);
    defer h_instance.deinit();
    const dr_instance = try h_instance.makeReader();
    var m_instance = ModelReader{};
    defer m_instance.deinit(alloc);

    for (changes) |ch| {
        try addPending(alloc, dr_instance, ch);
        try m_instance.addPending(alloc, ch);
    }
    try h_instance.beginAccess();
    try modelBeginAccess(alloc, instance_presentation, &.{&m_instance});
    try expectReaderMatchesModel(dr_instance, &m_instance);
}

// ── A writer matched while create_datareader is still running ────────────────

const MATCHED_WRITER = proto.Guid{
    .prefix = .{ .bytes = @as([12]u8, @splat(0xB2)) },
    .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
};
const MATCHED_PUBLISHER = proto.Guid{
    .prefix = .{ .bytes = @as([12]u8, @splat(0xB2)) },
    .entity_id = .{ .entity_key = .{ 0, 0, 0x55 }, .entity_kind = 0x08 },
};

var match_on_register_ctx: u8 = 0;

/// A protocol reader whose writer is matched the moment the DataReader
/// registers for matches: SEDP discovery runs on its own thread, so a match
/// can arrive anywhere in create_datareader after the reader is registered.
const match_on_register_vtable = proto.ProtocolReader.Vtable{
    .set_data_callback = struct {
        fn f(_: *anyopaque, _: proto.DataCallback) void {}
    }.f,
    .set_writer_match_callback = struct {
        fn f(_: *anyopaque, cb: proto.WriterMatchCallback) void {
            const info = proto.MatchedWriterInfo{
                .guid = MATCHED_WRITER,
                .unicast_locators = &.{},
                .multicast_locators = &.{},
                .reliability = .reliable,
                .group_coherent = true,
                .publisher_guid = MATCHED_PUBLISHER,
            };
            cb.on_writer_matching.?(cb.ctx, &info, true);
            cb.on_writer_matched(cb.ctx, &info);
        }
    }.f,
    .add_matched_writer = struct {
        fn f(_: *anyopaque, _: *const proto.MatchedWriterInfo) anyerror!bool {
            return false;
        }
    }.f,
    .remove_matched_writer = struct {
        fn f(_: *anyopaque, _: proto.Guid) void {}
    }.f,
    .remove_matched_writer_deferred = struct {
        fn f(_: *anyopaque, _: proto.Guid) proto.DeferredUnmatchCallbacks {
            return .{};
        }
    }.f,
    .matched_writer_count = struct {
        fn f(_: *anyopaque) usize {
            return 1;
        }
    }.f,
    .list_matched_writers = struct {
        fn f(_: *anyopaque, _: std.mem.Allocator, _: *std.ArrayListUnmanaged(proto.Guid)) anyerror!void {}
    }.f,
    .handle_incoming_change = struct {
        fn f(_: *anyopaque, _: proto.Guid, _: proto.SequenceNumber, _: proto.RtpsTimestamp, _: [16]u8, _: proto.PayloadRef, _: proto.ChangeKind, _: ?proto.SequenceNumber, _: ?proto.SequenceNumber, _: ?proto.SequenceNumber, _: ?i64) void {}
    }.f,
    .handle_heartbeat = struct {
        fn f(_: *anyopaque, _: proto.Guid, _: proto.EntityId, _: proto.SequenceNumber, _: proto.SequenceNumber, _: i32, _: bool, _: bool) void {}
    }.f,
    .handle_data_frag = struct {
        fn f(_: *anyopaque, _: proto.Guid, _: proto.RtpsTimestamp, _: proto.DataFragSubmessage) void {}
    }.f,
    .handle_heartbeat_frag = struct {
        fn f(_: *anyopaque, _: proto.Guid, _: proto.SequenceNumber, _: u32, _: i32) void {}
    }.f,
    .handle_gap = struct {
        fn f(_: *anyopaque, _: proto.Guid, _: proto.SequenceNumber, _: proto.SequenceNumberSet) void {}
    }.f,
    .begin_history_wait = struct {
        fn f(_: *anyopaque, cap: *zzdds.protocol.history_wait.Capture) error{OutOfMemory}!void {
            cap.waiter.satisfied();
        }
    }.f,
    .end_history_wait = struct {
        fn f(_: *anyopaque, _: *zzdds.protocol.history_wait.Capture) void {}
    }.f,
    .deinit = struct {
        fn f(_: *anyopaque) void {}
    }.f,
    .set_protocol_ready_callback = struct {
        fn f(_: *anyopaque, _: proto.ProtocolReadyCallback) void {}
    }.f,
};

fn createMatchOnRegisterReader(
    _: *anyopaque,
    _: ?*zzdds.dcps.TopicImpl,
    _: []const u8,
    _: []const u8,
    _: DDS.DataReaderQos,
    _: DDS.PresentationQosPolicy,
    handle: *DDS.InstanceHandle_t,
    guid: *proto.Guid,
) anyerror!proto.ProtocolReader {
    handle.* = 7;
    guid.* = std.mem.zeroes(proto.Guid);
    return .{ .ctx = @ptrCast(&match_on_register_ctx), .vtable = &match_on_register_vtable };
}

test "create_datareader: a writer matched while the reader is being created joins its publisher's group sets" {
    // The reader needs the subscriber's PRESENTATION before it can match
    // anything: a GROUP coherent subscriber records each matched writer's
    // publisher, and a group set waits on a writer whose publisher it
    // doesn't know.
    const alloc = testing.allocator;
    var presentation = DDS.PresentationQosPolicy{};
    presentation.coherent_access = true;
    presentation.access_scope = .GROUP_PRESENTATION_QOS;
    var h = try Harness.init(alloc, presentation);
    defer h.deinit();
    h.sub.cbs.create_proto_reader = createMatchOnRegisterReader;

    const dr = h.sub.toDDSSubscriber().create_datareader(dcps.nil_topic_description, .{}, null, 0);
    const r: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));

    r.mu.lock();
    defer r.mu.unlock();
    const cw = r.coherent_writers.get(MATCHED_WRITER) orelse return error.WriterNotTracked;
    try testing.expect(cw.publisher_known);
    try testing.expect(cw.publisher.eql(MATCHED_PUBLISHER));
}

// ── The reader's type callbacks precede its first match ─────────────────────

var type_refreshed = false;
var refreshed_before_match: ?bool = null;
var key_hash_ctx: u8 = 0;

fn keyHashOfTest(_: *anyopaque, _: []const u8) [16]u8 {
    return @splat(0x5A);
}

fn refreshTypeCallbacks(_: *anyopaque, _: DDS.InstanceHandle_t, _: []const u8, notify_ctx: *anyopaque, refresh: *const fn (*anyopaque, ?filter_mod.CdrFieldGetter, zzdds.rtps.history.KeyHashers) void) void {
    refresh(notify_ctx, null, .{ .ctx = &key_hash_ctx, .alive = keyHashOfTest, .key_only = keyHashOfTest });
    type_refreshed = true;
}

fn noteMatchRegistration(_: *anyopaque, _: DDS.InstanceHandle_t, _: *anyopaque, _: *const fn (*anyopaque) void) void {
    refreshed_before_match = type_refreshed;
}

test "create_datareader: the reader has its key-hash functions before it can match" {
    // A writer matched as soon as the reader registers for matches can
    // replay a sample reassembled without PID_KEY_HASH, which the reader
    // hashes with them: they are installed first.
    const alloc = testing.allocator;
    var h = try Harness.init(alloc, .{});
    defer h.deinit();
    h.sub.cbs.create_proto_reader = createMatchOnRegisterReader;
    h.sub.cbs.register_get_field_refresh = refreshTypeCallbacks;
    h.sub.cbs.register_matched_notify = noteMatchRegistration;
    type_refreshed = false;
    refreshed_before_match = null;

    const dr = h.sub.toDDSSubscriber().create_datareader(dcps.nil_topic_description, .{}, null, 0);
    const r: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));
    try testing.expectEqual(@as(?bool, true), refreshed_before_match);
    r.mu.lock();
    defer r.mu.unlock();
    try testing.expect(r.key_hashers.alive != null);
}
