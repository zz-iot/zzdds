//! DCPS API unit tests.
//!
//! Tests Participant/Publisher/Subscriber/DataWriter/DataReader lifecycle,
//! Topic create/delete, WaitSet + GuardCondition trigger behavior, and
//! StatusCondition.
//!
//! Uses noop discovery and MockTransport so no real UDP sockets or background
//! threads are needed.

const std = @import("std");
const test_domain = @import("test_domain");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const dcps = zzdds.dcps;
const iface = zzdds.discovery;
const mock_tr = zzdds.mock_transport;
const noop_security = zzdds.noop_security.noop_security_plugins;
const time_mod = zzdds.util.time;

const DomainParticipantFactoryImpl = dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = dcps.DomainParticipantImpl;
const DataReaderImpl = dcps.DataReaderImpl;
const WaitSetImpl = dcps.WaitSetImpl;
const GuardConditionImpl = dcps.GuardConditionImpl;
const nil = dcps;

const Callbacks = iface.Callbacks;
const WriterAnnouncement = iface.WriterAnnouncement;
const ReaderAnnouncement = iface.ReaderAnnouncement;
const Discovery = iface.Discovery;
const Guid = iface.Guid;
const GuidPrefix = zzdds.rtps.GuidPrefix;
const EntityIds = zzdds.rtps.EntityIds;
const MockNetwork = mock_tr.MockNetwork;
const MockTransport = mock_tr.MockTransport;
const Locator = mock_tr.Locator;

const testing = std.testing;

const RETCODE_OK: DDS.ReturnCode_t = DDS.RETCODE_OK;
const RETCODE_PRECONDITION: DDS.ReturnCode_t = DDS.RETCODE_PRECONDITION_NOT_MET;
const RETCODE_TIMEOUT: DDS.ReturnCode_t = DDS.RETCODE_TIMEOUT;
const DURATION_ZERO: DDS.Duration_t = .{ .sec = 0, .nanosec = 0 };

// ── Noop discovery ────────────────────────────────────────────────────────────

var noop_disc_sentinel: u8 = 0;

const noop_disc_vtable = iface.Discovery.Vtable{
    .start = noopDiscStart,
    .stop = noopDiscStop,
    .prepare_writer = noopDiscPrepareWriter,
    .announce_writer = noopDiscRetractWriter,
    .retract_writer = noopDiscRetractWriter,
    .prepare_reader = noopDiscPrepareReader,
    .announce_reader = noopDiscRetractReader,
    .retract_reader = noopDiscRetractReader,
    .deinit = noopDiscDeinit,
    .wlp_tick = noopDiscWlpTick,
};

fn noopDiscStart(_: *anyopaque, _: *const iface.ParticipantAnnouncement, _: *const Callbacks) anyerror!void {}
fn noopDiscStop(_: *anyopaque) void {}
fn noopDiscPrepareWriter(_: *anyopaque, _: *const WriterAnnouncement) anyerror!void {}
fn noopDiscRetractWriter(_: *anyopaque, _: Guid) void {}
fn noopDiscPrepareReader(_: *anyopaque, _: *const ReaderAnnouncement) anyerror!void {}
fn noopDiscRetractReader(_: *anyopaque, _: Guid) void {}
fn noopDiscDeinit(_: *anyopaque) void {}
fn noopDiscWlpTick(_: *anyopaque, _: i64, _: iface.WlpTickInfo) void {}

fn noopDiscovery() Discovery {
    return .{ .ctx = &noop_disc_sentinel, .vtable = &noop_disc_vtable };
}

// ── Factory harness ───────────────────────────────────────────────────────────

const Harness = struct {
    net: *MockNetwork,
    transport: *MockTransport,
    factory: *DomainParticipantFactoryImpl,

    fn init(pid: u8) !Harness {
        const alloc = testing.allocator;
        const net = try MockNetwork.init(alloc);
        errdefer net.deinit();
        const meta_loc = Locator.udp4(.{ 127, 0, 0, pid }, 7410 + @as(u16, pid));
        const locs = [_]Locator{meta_loc};
        const t = try MockTransport.init(alloc, net, &locs);
        errdefer t.deinit();
        const factory = try DomainParticipantFactoryImpl.init(
            alloc,
            t.transport(),
            noopDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        return .{ .net = net, .transport = t, .factory = factory };
    }

    fn deinit(self: *Harness) void {
        self.factory.deinit();
        self.transport.deinit();
        self.net.deinit();
    }
};

// ── Participant lifecycle ─────────────────────────────────────────────────────

test "DCPS: create_participant / delete_participant" {
    var h = try Harness.init(0x01);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    // ptr is *anyopaque; verify it's not the null address
    try testing.expect(@intFromPtr(dp.ptr) != 0);

    const rc = dpf.delete_participant(dp);
    try testing.expectEqual(RETCODE_OK, rc);
}

test "DCPS: delete_participant with outstanding children fails" {
    var h = try Harness.init(0x02);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    // Create a publisher without deleting it.
    _ = dp.create_publisher(.{}, null, 0);

    // delete_participant without deleting children should fail.
    const rc = dpf.delete_participant(dp);
    try testing.expectEqual(RETCODE_PRECONDITION, rc);

    // Clean up: delete_contained_entities then the participant.
    _ = dp.vtable.delete_contained_entities(dp.ptr);
    _ = dpf.delete_participant(dp);
}

// ── Publisher / Subscriber / Topic lifecycle ──────────────────────────────────

test "DCPS: create/delete Publisher and Subscriber" {
    var h = try Harness.init(0x03);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const pub_ = dp.create_publisher(.{}, null, 0);
    try testing.expect(@intFromPtr(pub_.ptr) != 0);

    const sub_ = dp.create_subscriber(.{}, null, 0);
    try testing.expect(@intFromPtr(sub_.ptr) != 0);

    try testing.expectEqual(RETCODE_OK, dp.vtable.delete_publisher(dp.ptr, pub_));
    try testing.expectEqual(RETCODE_OK, dp.vtable.delete_subscriber(dp.ptr, sub_));
}

test "DCPS: create/delete Topic" {
    var h = try Harness.init(0x04);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const topic = dp.create_topic(
        "MyTopic",
        "MyType",
        .{},
        null,
        0,
    );
    try testing.expect(@intFromPtr(topic.ptr) != 0);
    try testing.expectEqualStrings("MyTopic", topic.get_name());
    try testing.expectEqualStrings("MyType", topic.get_type_name());
    try testing.expectEqual(RETCODE_OK, dp.vtable.delete_topic(dp.ptr, topic));
}

// ── DataWriter / DataReader lifecycle ─────────────────────────────────────────

test "DCPS: create/delete DataWriter and DataReader" {
    var h = try Harness.init(0x05);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const pub_ = dp.create_publisher(.{}, null, 0);
    const sub_ = dp.create_subscriber(.{}, null, 0);
    _ = dp.create_topic("T", "TT", .{}, null, 0);
    const td = dp.vtable.lookup_topicdescription(dp.ptr, "T");

    const dw = pub_.create_datawriter(
        dp.create_topic("T2", "TT", .{}, null, 0),
        .{},
        null,
        0,
    );
    try testing.expect(@intFromPtr(dw.ptr) != 0);

    const dr = sub_.create_datareader(td, .{}, null, 0);
    try testing.expect(@intFromPtr(dr.ptr) != 0);

    try testing.expectEqual(RETCODE_OK, dp.vtable.delete_contained_entities(dp.ptr));
}

test "DCPS: delete_contained_entities removes all children" {
    var h = try Harness.init(0x06);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);

    const pub_ = dp.create_publisher(.{}, null, 0);
    const sub_ = dp.create_subscriber(.{}, null, 0);
    _ = dp.create_topic("T", "TT", .{}, null, 0);
    const td = dp.vtable.lookup_topicdescription(dp.ptr, "T");
    _ = pub_.create_datawriter(
        dp.create_topic("T2", "TT", .{}, null, 0),
        .{},
        null,
        0,
    );
    _ = sub_.create_datareader(td, .{}, null, 0);

    try testing.expectEqual(RETCODE_OK, dp.vtable.delete_contained_entities(dp.ptr));
    try testing.expectEqual(RETCODE_OK, dpf.delete_participant(dp));
}

// ── WaitSet + GuardCondition ──────────────────────────────────────────────────

test "DCPS: GuardCondition set/get trigger" {
    const gc = try GuardConditionImpl.init(testing.allocator);
    defer gc.deinit();

    const cond = gc.toDDSGuardCondition();
    try testing.expectEqual(false, cond.vtable.get_trigger_value(cond.ptr));

    _ = cond.vtable.set_trigger_value(cond.ptr, true);
    try testing.expectEqual(true, cond.vtable.get_trigger_value(cond.ptr));

    _ = cond.vtable.set_trigger_value(cond.ptr, false);
    try testing.expectEqual(false, cond.vtable.get_trigger_value(cond.ptr));
}

test "DCPS: WaitSet.wait returns already-triggered GuardCondition immediately" {
    const gc = try GuardConditionImpl.init(testing.allocator);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(testing.allocator);
    defer ws.deinit();

    const dds_ws = ws.toDDSWaitSet();
    const dds_gc = gc.toDDSGuardCondition();

    _ = dds_gc.vtable.set_trigger_value(dds_gc.ptr, true);
    _ = dds_ws.vtable.attach_condition(dds_ws.ptr, gc.toCondition());

    var triggered: DDS.ConditionSeq = .{};
    defer if (triggered._release) {
        if (triggered._buffer) |_b| testing.allocator.free(_b[0..triggered._length]);
    };
    const rc = dds_ws.vtable.wait(dds_ws.ptr, &triggered, &DURATION_ZERO);
    try testing.expectEqual(RETCODE_OK, rc);
    try testing.expectEqual(@as(usize, 1), triggered._length);
    try testing.expect(triggered._buffer.?[0].ptr == dds_gc.ptr);
}

test "DCPS: WaitSet.wait times out when no condition is triggered" {
    const gc = try GuardConditionImpl.init(testing.allocator);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(testing.allocator);
    defer ws.deinit();

    const dds_ws = ws.toDDSWaitSet();
    _ = dds_ws.vtable.attach_condition(dds_ws.ptr, gc.toCondition());

    var triggered: DDS.ConditionSeq = .{};
    defer if (triggered._release) {
        if (triggered._buffer) |_b| testing.allocator.free(_b[0..triggered._length]);
    };
    const rc = dds_ws.vtable.wait(dds_ws.ptr, &triggered, &DURATION_ZERO);
    try testing.expectEqual(RETCODE_TIMEOUT, rc);
    try testing.expectEqual(@as(usize, 0), triggered._length);
}

test "DCPS: WaitSet.wait woken by GuardCondition triggered from another thread" {
    const gc = try GuardConditionImpl.init(testing.allocator);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(testing.allocator);
    defer ws.deinit();

    const dds_ws = ws.toDDSWaitSet();
    const dds_gc = gc.toDDSGuardCondition();
    _ = dds_ws.vtable.attach_condition(dds_ws.ptr, gc.toCondition());

    const Trigger = struct {
        fn run(cond: DDS.GuardCondition) void {
            time_mod.sleepNs(20 * std.time.ns_per_ms);
            _ = cond.vtable.set_trigger_value(cond.ptr, true);
        }
    };
    const thr = try std.Thread.spawn(.{}, Trigger.run, .{dds_gc});
    defer thr.join();

    var triggered: DDS.ConditionSeq = .{};
    defer if (triggered._release) {
        if (triggered._buffer) |_b| testing.allocator.free(_b[0..triggered._length]);
    };
    const timeout = DDS.Duration_t{ .sec = 2, .nanosec = 0 };
    const rc = dds_ws.vtable.wait(dds_ws.ptr, &triggered, &timeout);
    try testing.expectEqual(RETCODE_OK, rc);
    try testing.expectEqual(@as(usize, 1), triggered._length);
}

// ── StatusCondition ───────────────────────────────────────────────────────────

test "DCPS: get_statuscondition on participant returns bound condition" {
    var h = try Harness.init(0x07);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const sc = dp.vtable.get_statuscondition(dp.ptr);
    try testing.expect(@intFromPtr(sc.ptr) != 0);
    // Default: no status change has occurred, trigger is false.
    try testing.expectEqual(false, sc.vtable.get_trigger_value(sc.ptr));
}

test "DCPS: get_statuscondition on DataWriter returns non-null condition" {
    var h = try Harness.init(0x08);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const pub_ = dp.create_publisher(.{}, null, 0);
    const topic = dp.create_topic("T", "TT", .{}, null, 0);
    const dw = pub_.create_datawriter(topic, .{}, null, 0);

    const sc = dw.vtable.get_statuscondition(dw.ptr);
    try testing.expect(@intFromPtr(sc.ptr) != 0);

    _ = dp.vtable.delete_contained_entities(dp.ptr);
}

// ── DCPSTopic / get_discovered_topics / contains_entity ──────────────────────
//
// Injects synthetic discovery events via dp_impl.disc_callbacks directly,
// matching the pattern used in ignore_test.zig.

fn fireRemoteWriter(dp_impl: *DomainParticipantImpl, topic: []const u8, type_name: []const u8) void {
    const pfx = GuidPrefix{ .bytes = .{ 0xAA, 0xBB, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    var q = iface.DiscoveredWriterData{
        .reliability = .{ .kind = 2, .max_blocking_time = .{} },
        .durabilityKind = 1,
        .history = .{ .kind = 0, .depth = 1 },
    };
    const data = iface.WriterData{
        .guid = .{ .prefix = pfx, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
        .participant_guid = .{ .prefix = pfx, .entity_id = EntityIds.participant },
        .topic_name = topic,
        .type_name = type_name,
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .type_object = &.{},
    };
    dp_impl.disc_callbacks.on_writer_discovered(dp_impl.disc_callbacks.ctx, &data);
}

fn fireRemoteReader(dp_impl: *DomainParticipantImpl, topic: []const u8, type_name: []const u8) void {
    const pfx = GuidPrefix{ .bytes = .{ 0xCC, 0xDD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    var q = iface.DiscoveredReaderData{
        .reliability = .{ .kind = 2, .max_blocking_time = .{} },
    };
    const data = iface.ReaderData{
        .guid = .{ .prefix = pfx, .entity_id = .{ .entity_key = .{ 0, 0, 4 }, .entity_kind = 0x07 } },
        .participant_guid = .{ .prefix = pfx, .entity_id = EntityIds.participant },
        .topic_name = topic,
        .type_name = type_name,
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
    };
    dp_impl.disc_callbacks.on_reader_discovered(dp_impl.disc_callbacks.ctx, &data);
}

/// A topic `fire` discovers first, through a remote endpoint announcing
/// `type_information`, has it in its DCPSTopic sample and `get_discovered_topic_data`.
fn expectRemoteTopicTypeInformation(dp: anytype, dp_impl: *DomainParticipantImpl, fire: enum { writer, reader }, topic: []const u8, type_information: []const u8, key: zzdds.xtypes.TypeKey) !void {
    const alloc = testing.allocator;
    const pfx = GuidPrefix{ .bytes = .{ 0xE1, @backingInt(fire), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    switch (fire) {
        .writer => {
            var q = iface.DiscoveredWriterData{ .reliability = .{ .kind = 2, .max_blocking_time = .{} }, .durabilityKind = 1, .history = .{ .kind = 0, .depth = 1 } };
            const data = iface.WriterData{
                .guid = .{ .prefix = pfx, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
                .participant_guid = .{ .prefix = pfx, .entity_id = EntityIds.participant },
                .topic_name = topic,
                .type_name = "TIType",
                .qos = &q,
                .unicast_locators = &.{},
                .multicast_locators = &.{},
                .type_object = type_information,
            };
            dp_impl.disc_callbacks.on_writer_discovered(dp_impl.disc_callbacks.ctx, &data);
        },
        .reader => {
            var q = iface.DiscoveredReaderData{ .reliability = .{ .kind = 2, .max_blocking_time = .{} } };
            const data = iface.ReaderData{
                .guid = .{ .prefix = pfx, .entity_id = .{ .entity_key = .{ 0, 0, 4 }, .entity_kind = 0x07 } },
                .participant_guid = .{ .prefix = pfx, .entity_id = EntityIds.participant },
                .topic_name = topic,
                .type_name = "TIType",
                .qos = &q,
                .unicast_locators = &.{},
                .multicast_locators = &.{},
                .type_object = type_information,
            };
            dp_impl.disc_callbacks.on_reader_discovered(dp_impl.disc_callbacks.ctx, &data);
        },
    }
    const Expect = struct {
        fn info(v: ?DDS.XTypes.TypeInformation, k: zzdds.xtypes.TypeKey) !void {
            const ti = v orelse return error.NoTypeInformation;
            const id = ti.minimal.typeid_with_size.type_id;
            try testing.expectEqual(zzdds.xtypes.wire.EK_MINIMAL, id._d);
            try testing.expectEqualSlices(u8, k.hash[1..], &id._u.equivalence_hash);
        }
    };

    const sample = dp_impl.builtin_sub.?.topic_dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(sample.data);
    var cdr = try zzdds.zidl_cdr.CdrReader.init(sample.data);
    var seen: DDS.TopicBuiltinTopicData = .{};
    defer seen.deinit(alloc);
    try DDS.TopicBuiltinTopicData.deserializeInto(&seen, &cdr, alloc);
    try testing.expectEqualStrings(topic, seen.name);
    try Expect.info(seen.type_information, key);

    var data = DDS.TopicBuiltinTopicData{};
    defer data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topic_data(dp.ptr, &data, sample.info.instance_handle));
    try testing.expectEqualStrings(topic, data.name);
    try Expect.info(data.type_information, key);
}

test "DCPS: a topic discovered first through a remote writer or reader has the TypeInformation it announced" {
    if (comptime !@hasField(DDS.TopicBuiltinTopicData, "type_information")) return error.SkipZigTest;
    var h = try Harness.init(0x1E);
    defer h.deinit();

    const alloc = testing.allocator;
    const xtypes = zzdds.xtypes;
    const minimal = xtypes.metadata.testHash(xtypes.wire.EK_MINIMAL, 7);
    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = minimal, .object = "topic type" },
    }, &.{.{ .key = xtypes.metadata.testHash(xtypes.wire.EK_COMPLETE, 7), .object = "complete" }});
    defer md.deinit(alloc);

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    try expectRemoteTopicTypeInformation(dp, dp_impl, .writer, "TIWriterTopic", md.type_information, minimal);
    try expectRemoteTopicTypeInformation(dp, dp_impl, .reader, "TIReaderTopic", md.type_information, minimal);
}

test "DCPS: get_discovered_topics returns handle for a SEDP-discovered reader's topic" {
    // Mirrors the writer-side test above, but the topic is *first* established
    // by a discovered reader — covers onReaderDiscovered's own "register
    // newly-seen topic" path (participant.zig), which the writer-first test
    // above never reaches.
    var h = try Harness.init(0x10);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    fireRemoteReader(dp_impl, "RemoteReaderTopic", "RemoteReaderType");

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 1), handles._length);
    try testing.expect(handles._buffer.?[0] != 0);
}

test "DCPS: DCPSTopic reader receives a sample when a topic is created" {
    var h = try Harness.init(0x0A);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const bs_sub = dp.vtable.get_builtin_subscriber(dp.ptr);
    try testing.expect(@intFromPtr(bs_sub.ptr) != 0);

    _ = dp.create_topic("MyTopic", "MyType", .{}, null, 0);

    // The builtin DCPSTopic DataReader should now have one pending sample.
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const topic_dr = dp_impl.builtin_sub.?.topic_dr;
    const sample = topic_dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(sample.data);
    try testing.expect(sample.data.len > 0);
}

test "DCPS: DCPSPublication reports endpoint identity and disposal" {
    var h = try Harness.init(0x7A);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    fireRemoteWriter(dp_impl, "RemoteTopic", "RemoteType");
    const publication_dr = dp_impl.builtin_sub.?.pub_dr;
    const alive = publication_dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(alive.data);
    try testing.expect(alive.info.valid_data);
    try testing.expectEqual(DDS.ALIVE_INSTANCE_STATE, alive.info.instance_state);
    try testing.expect(alive.data.len > 0);

    const guid = Guid{
        .prefix = .{ .bytes = .{ 0xAA, 0xBB, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
    };
    try testing.expect(alive.info.instance_handle != DDS.HANDLE_NIL);

    dp_impl.disc_callbacks.on_writer_lost(dp_impl.disc_callbacks.ctx, guid);
    const disposed = publication_dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(disposed.data);
    try testing.expect(!disposed.info.valid_data);
    try testing.expectEqual(DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, disposed.info.instance_state);
    try testing.expectEqual(alive.info.instance_handle, disposed.info.instance_handle);
}

/// Announces the remote keyed writer `guid` on `topic`, with QoS a reliable
/// local DataReader of the default data representation matches.
fn fireMatchableWriter(dp_impl: *DomainParticipantImpl, guid: Guid, topic: []const u8, type_name: []const u8) void {
    var repr = [_]i16{2}; // XCDR2, which a default reader accepts
    var q = iface.DiscoveredWriterData{
        .reliability = .{ .kind = 2, .max_blocking_time = .{} },
        .history = .{ .kind = 0, .depth = 1 },
        .dataRepresentation = .{ ._maximum = 1, ._length = 1, ._buffer = &repr, ._release = false },
    };
    const data = iface.WriterData{
        .guid = guid,
        .participant_guid = .{ .prefix = guid.prefix, .entity_id = EntityIds.participant },
        .topic_name = topic,
        .type_name = type_name,
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .type_object = &.{},
    };
    dp_impl.disc_callbacks.on_writer_discovered(dp_impl.disc_callbacks.ctx, &data);
}

test "DCPS: a discovered writer has one handle in DCPSPublication and get_matched_publications, and a new one once found again" {
    var h = try Harness.init(0x7C);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    const sub = dp.create_subscriber(.{}, null, 0);
    _ = dp.create_topic("HandleTopic", "HandleType", .{}, null, 0);
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = sub.create_datareader(dp.vtable.lookup_topicdescription(dp.ptr, "HandleTopic"), dr_qos, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);

    const guid = Guid{
        .prefix = .{ .bytes = .{ 0xAB, 0xCD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
    };
    fireMatchableWriter(dp_impl, guid, "HandleTopic", "HandleType");
    const publication_dr = dp_impl.builtin_sub.?.pub_dr;
    const first = publication_dr.takeRaw() orelse return error.NoSample;
    alloc.free(first.data);

    var matched = DDS.InstanceHandleSeq{};
    defer if (matched._buffer) |b| alloc.free(b[0..matched._maximum]);
    try testing.expectEqual(RETCODE_OK, dr.vtable.get_matched_publications(dr.ptr, &matched));
    try testing.expectEqual(@as(u32, 1), matched._length);
    try testing.expectEqual(first.info.instance_handle, matched._buffer.?[0]);

    // Lost, its handle names nothing; found again, it has a new one.
    dp_impl.disc_callbacks.on_writer_lost(dp_impl.disc_callbacks.ctx, guid);
    const disposed = publication_dr.takeRaw() orelse return error.NoSample;
    alloc.free(disposed.data);
    try testing.expectEqual(first.info.instance_handle, disposed.info.instance_handle);
    var data = DDS.PublicationBuiltinTopicData{};
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dr.vtable.get_matched_publication_data(dr.ptr, &data, first.info.instance_handle));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dp.vtable.ignore_publication(dp.ptr, first.info.instance_handle));

    fireMatchableWriter(dp_impl, guid, "HandleTopic", "HandleType");
    const again = publication_dr.takeRaw() orelse return error.NoSample;
    alloc.free(again.data);
    try testing.expect(again.info.instance_handle != first.info.instance_handle);
    try testing.expectEqual(RETCODE_OK, dr.vtable.get_matched_publications(dr.ptr, &matched));
    try testing.expectEqual(@as(u32, 1), matched._length);
    try testing.expectEqual(again.info.instance_handle, matched._buffer.?[0]);
}

test "DCPS: a Topic's handle is its DCPSTopic sample's and get_discovered_topics'" {
    var h = try Harness.init(0x7D);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const topic_dr = dp_impl.builtin_sub.?.topic_dr;

    // Discovered first, the topic keeps its handle once created here.
    fireRemoteReader(dp_impl, "SharedTopic", "SharedType");
    const discovered = topic_dr.takeRaw() orelse return error.NoSample;
    alloc.free(discovered.data);
    const shared = dp.create_topic("SharedTopic", "SharedType", .{}, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const shared_handle = shared.vtable.get_instance_handle(shared.ptr);
    try testing.expectEqual(discovered.info.instance_handle, shared_handle);
    const created = topic_dr.takeRaw() orelse return error.NoSample;
    alloc.free(created.data);
    try testing.expectEqual(shared_handle, created.info.instance_handle);

    // Created first, likewise.
    const local = dp.create_topic("LocalTopic", "LocalType", .{}, null, 0);
    const local_handle = local.vtable.get_instance_handle(local.ptr);
    const local_sample = topic_dr.takeRaw() orelse return error.NoSample;
    alloc.free(local_sample.data);
    try testing.expectEqual(local_handle, local_sample.info.instance_handle);

    // No two entities of the participant share a handle.
    try testing.expect(shared_handle != local_handle);
    try testing.expect(shared_handle != dp.vtable.get_instance_handle(dp.ptr));
    try testing.expect(local_handle != dp.vtable.get_instance_handle(dp.ptr));

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 2), handles._length);
    const listed = handles._buffer.?[0..2];
    try testing.expect(std.mem.indexOfScalar(DDS.InstanceHandle_t, listed, shared_handle) != null);
    try testing.expect(std.mem.indexOfScalar(DDS.InstanceHandle_t, listed, local_handle) != null);
}

test "DCPS: DCPSParticipant gives each discovered participant its own instance, under its discovered handle" {
    var h = try Harness.init(0x7B);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const part_dr = dp_impl.builtin_sub.?.part_dr;
    while (part_dr.takeRaw()) |s| alloc.free(s.data);

    for ([_]u8{ 0xA1, 0xA2 }) |b| {
        const data = iface.ParticipantData{
            .guid = .{ .prefix = .{ .bytes = .{ b, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } }, .entity_id = EntityIds.participant },
            .domain_id = 0,
            .name = "",
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &.{},
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
            .vendor_id = .{ .bytes = .{ 0x00, 0x00 } },
        };
        dp_impl.disc_callbacks.on_participant_discovered(dp_impl.disc_callbacks.ctx, &data);
    }

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_participants(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 2), handles._length);
    const discovered = handles._buffer.?[0..2];

    var seen: [2]DDS.InstanceHandle_t = undefined;
    for (&seen) |*ih| {
        const s = part_dr.takeRaw() orelse return error.NoSample;
        defer alloc.free(s.data);
        try testing.expectEqual(DDS.NEW_VIEW_STATE, s.info.view_state);
        ih.* = s.info.instance_handle;
        try testing.expect(std.mem.indexOfScalar(DDS.InstanceHandle_t, discovered, ih.*) != null);
    }
    try testing.expect(seen[0] != seen[1]);
}

test "DCPS: onParticipantLost disposes the lost participant on DCPSParticipant" {
    var h = try Harness.init(0x7C);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const part_dr = dp_impl.builtin_sub.?.part_dr;
    while (part_dr.takeRaw()) |s| alloc.free(s.data);

    const peer_guid: iface.Guid = .{
        .prefix = .{ .bytes = .{ 0xB1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
        .entity_id = EntityIds.participant,
    };
    const data = iface.ParticipantData{
        .guid = peer_guid,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .vendor_id = .{ .bytes = .{ 0x00, 0x00 } },
    };
    dp_impl.disc_callbacks.on_participant_discovered(dp_impl.disc_callbacks.ctx, &data);

    const alive = part_dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(alive.data);
    try testing.expectEqual(DDS.ALIVE_INSTANCE_STATE, alive.info.instance_state);
    try testing.expect(alive.info.valid_data);
    const peer_handle = alive.info.instance_handle;

    dp_impl.disc_callbacks.on_participant_lost(dp_impl.disc_callbacks.ctx, peer_guid);

    const disposed = part_dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(disposed.data);
    try testing.expectEqual(DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, disposed.info.instance_state);
    try testing.expect(!disposed.info.valid_data);
    try testing.expectEqual(peer_handle, disposed.info.instance_handle);

    // A duplicate/unknown loss must not emit another disposal sample.
    dp_impl.disc_callbacks.on_participant_lost(dp_impl.disc_callbacks.ctx, peer_guid);
    try testing.expect(part_dr.takeRaw() == null);
}

test "DCPS: get_discovered_topics returns handle for a SEDP-discovered writer's topic" {
    var h = try Harness.init(0x0B);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    fireRemoteWriter(dp_impl, "RemoteTopic", "RemoteType");

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 1), handles._length);
    try testing.expect(handles._buffer.?[0] != 0);
}

test "DCPS: get_discovered_topic_data returns name and type_name for discovered topic" {
    var h = try Harness.init(0x0C);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    fireRemoteWriter(dp_impl, "DiscTopic", "DiscType");

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_topics(dp.ptr, &handles);
    try testing.expectEqual(@as(u32, 1), handles._length);

    var data = DDS.TopicBuiltinTopicData{};
    defer data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topic_data(dp.ptr, &data, handles._buffer.?[0]));
    try testing.expectEqualStrings("DiscTopic", data.name);
    try testing.expectEqualStrings("DiscType", data.type_name);

    // Unknown handle returns BAD_PARAMETER.
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dp.vtable.get_discovered_topic_data(dp.ptr, &data, 0xDEAD));
}

test "DCPS: get_discovered_topic_data has a topic's QoS: a discovered one's as its first endpoint's, a local one's as its own" {
    var h = try Harness.init(0x1C);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    const pfx = GuidPrefix{ .bytes = .{ 0xAB, 0xBC, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    var repr = [_]i16{2};
    var td = [_]u8{ 't', 'd' };
    var q = iface.DiscoveredWriterData{
        .reliability = .{ .kind = 2, .max_blocking_time = .{ .seconds = 1, .fraction = 0 } },
        .durabilityKind = 1,
        .deadline = .{ .seconds = 4, .fraction = 0 },
        .lifespan = .{ .seconds = 6, .fraction = 0 },
        .ownershipKind = 1,
        .history = .{ .kind = 0, .depth = 5 },
        .durabilityService = .{ .service_cleanup_delay = .{}, .history_kind = 0, .history_depth = 2, .max_samples = 8, .max_instances = 1, .max_samples_per_instance = 8 },
        .dataRepresentation = .{ ._maximum = 1, ._length = 1, ._buffer = &repr, ._release = false },
        .topicData = .{ ._maximum = 2, ._length = 2, ._buffer = &td, ._release = false },
    };
    const w = iface.WriterData{
        .guid = .{ .prefix = pfx, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
        .participant_guid = .{ .prefix = pfx, .entity_id = EntityIds.participant },
        .topic_name = "RemoteQosTopic",
        .type_name = "RemoteQosType",
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
    };
    dp_impl.disc_callbacks.on_writer_discovered(dp_impl.disc_callbacks.ctx, &w);

    var tq = DDS.TopicQos{};
    tq.deadline.period = .{ .sec = 9, .nanosec = 0 };
    tq.transport_priority.value = 3;
    tq.resource_limits = .{ .max_samples = 100, .max_instances = 10, .max_samples_per_instance = 10 };
    tq.topic_data.value = .{ ._maximum = 2, ._length = 2, ._buffer = &td, ._release = false };
    if (comptime @hasField(DDS.TopicQos, "data_representation")) {
        tq.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &repr, ._release = false };
    }
    _ = dp.create_topic("LocalQosTopic", "LocalQosType", tq, null, 0);

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 2), handles._length);
    var seen: u32 = 0;
    for (handles._buffer.?[0..handles._length]) |handle| {
        var data = DDS.TopicBuiltinTopicData{};
        defer data.deinit(std.heap.c_allocator);
        try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topic_data(dp.ptr, &data, handle));
        const topic_data: []const u8 = if (data.topic_data.value._buffer) |b| b[0..data.topic_data.value._length] else &.{};
        try testing.expectEqualSlices(u8, "td", topic_data);
        if (comptime @hasField(DDS.TopicBuiltinTopicData, "representation")) {
            const r = data.representation.value;
            try testing.expectEqualSlices(i16, &.{2}, if (r._buffer) |b| b[0..r._length] else &.{});
        }
        if (std.mem.eql(u8, data.name, "RemoteQosTopic")) {
            seen |= 1;
            try testing.expectEqualStrings("RemoteQosType", data.type_name);
            try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, data.reliability.kind);
            try testing.expectEqual(DDS.Duration_t{ .sec = 1, .nanosec = 0 }, data.reliability.max_blocking_time);
            try testing.expectEqual(DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS, data.durability.kind);
            try testing.expectEqual(DDS.Duration_t{ .sec = 4, .nanosec = 0 }, data.deadline.period);
            try testing.expectEqual(DDS.Duration_t{ .sec = 6, .nanosec = 0 }, data.lifespan.duration);
            try testing.expectEqual(DDS.OwnershipQosPolicyKind.EXCLUSIVE_OWNERSHIP_QOS, data.ownership.kind);
            try testing.expectEqual(@as(i32, 5), data.history.depth);
            try testing.expectEqual(@as(i32, 8), data.durability_service.max_samples);
        } else {
            seen |= 2;
            try testing.expectEqualStrings("LocalQosTopic", data.name);
            try testing.expectEqual(DDS.Duration_t{ .sec = 9, .nanosec = 0 }, data.deadline.period);
            try testing.expectEqual(@as(i32, 3), data.transport_priority.value);
            try testing.expectEqual(@as(i32, 100), data.resource_limits.max_samples);
        }
    }
    try testing.expectEqual(@as(u32, 3), seen);
}

/// The next DCPSTopic sample `dr` holds, decoded and owned.
fn takeTopicSample(alloc: std.mem.Allocator, dr: anytype) !DDS.TopicBuiltinTopicData {
    const sample = dr.takeRaw() orelse return error.NoSample;
    defer alloc.free(sample.data);
    var cdr = try zzdds.zidl_cdr.CdrReader.init(sample.data);
    var v: DDS.TopicBuiltinTopicData = .{};
    errdefer v.deinit(alloc);
    try DDS.TopicBuiltinTopicData.deserializeInto(&v, &cdr, alloc);
    return v;
}

test "DCPS: a topic discovered before its local Topic is created has the local Topic's policies, under the same handle" {
    var h = try Harness.init(0x1D);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    fireRemoteWriter(dp_impl, "LaterTopic", "LaterType");
    const topic_dr = dp_impl.builtin_sub.?.topic_dr;
    {
        // Its DCPSTopic sample has the writer's policies.
        var sample = try takeTopicSample(alloc, topic_dr);
        defer sample.deinit(alloc);
        try testing.expectEqualStrings("LaterTopic", sample.name);
        try testing.expectEqual(DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS, sample.durability.kind);
    }
    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 1), handles._length);
    const handle = handles._buffer.?[0];

    var tq = DDS.TopicQos{};
    tq.deadline.period = .{ .sec = 9, .nanosec = 0 };
    tq.transport_priority.value = 3;
    const topic = dp.create_topic("LaterTopic", "LaterType", tq, null, 0);
    try testing.expectEqual(handle, topic.vtable.get_instance_handle(topic.ptr));
    {
        var sample = try takeTopicSample(alloc, topic_dr);
        defer sample.deinit(alloc);
        try testing.expectEqual(DDS.Duration_t{ .sec = 9, .nanosec = 0 }, sample.deadline.period);
    }

    var data = DDS.TopicBuiltinTopicData{};
    defer data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topic_data(dp.ptr, &data, handle));
    try testing.expectEqualStrings("LaterTopic", data.name);
    try testing.expectEqualStrings("LaterType", data.type_name);
    try testing.expectEqual(DDS.Duration_t{ .sec = 9, .nanosec = 0 }, data.deadline.period);
    try testing.expectEqual(@as(i32, 3), data.transport_priority.value);
    // The remote writer's TRANSIENT_LOCAL is replaced too.
    try testing.expectEqual(DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS, data.durability.kind);

    // Still one topic, found by its name and type.
    var again = DDS.InstanceHandleSeq{};
    defer if (again._release) {
        if (again._buffer) |b| alloc.free(b[0..again._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &again));
    try testing.expectEqual(@as(u32, 1), again._length);
    fireRemoteWriter(dp_impl, "LaterTopic", "LaterType");
    var after = DDS.TopicBuiltinTopicData{};
    defer after.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topic_data(dp.ptr, &after, handle));
    try testing.expectEqual(DDS.Duration_t{ .sec = 9, .nanosec = 0 }, after.deadline.period);
}

test "DCPS: get_discovered_topics deduplicates same topic from multiple writers" {
    var h = try Harness.init(0x0D);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    // Inject two writers for the same topic.
    fireRemoteWriter(dp_impl, "SharedTopic", "SharedType");
    fireRemoteWriter(dp_impl, "SharedTopic", "SharedType");

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_topics(dp.ptr, &handles);
    try testing.expectEqual(@as(u32, 1), handles._length);
}

test "DCPS: contains_entity returns true for participant, topic, publisher, writer" {
    var h = try Harness.init(0x09);
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_handle = dp.vtable.get_instance_handle(dp.ptr);
    try testing.expect(dp.vtable.contains_entity(dp.ptr, dp_handle));

    const topic = dp.create_topic("T", "TT", .{}, null, 0);
    const topic_handle = topic.vtable.get_instance_handle(topic.ptr);
    try testing.expect(dp.vtable.contains_entity(dp.ptr, topic_handle));

    const pub_ = dp.create_publisher(.{}, null, 0);
    const pub_handle = pub_.vtable.get_instance_handle(pub_.ptr);
    try testing.expect(dp.vtable.contains_entity(dp.ptr, pub_handle));

    const dw = pub_.create_datawriter(topic, .{}, null, 0);
    const dw_handle = dw.vtable.get_instance_handle(dw.ptr);
    try testing.expect(dp.vtable.contains_entity(dp.ptr, dw_handle));

    // Unknown handle.
    try testing.expect(!dp.vtable.contains_entity(dp.ptr, 0x7EAD_BEEF));

    _ = dp.vtable.delete_contained_entities(dp.ptr);
}

test "DCPS: get_discovered_topics and get_discovered_topic_data work for locally-created topics" {
    var h = try Harness.init(0x0E);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    _ = dp.create_topic("LocalTopic", "LocalType", .{}, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topics(dp.ptr, &handles));
    try testing.expectEqual(@as(u32, 1), handles._length);

    var data = DDS.TopicBuiltinTopicData{};
    defer data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.get_discovered_topic_data(dp.ptr, &data, handles._buffer.?[0]));
    try testing.expectEqualStrings("LocalTopic", data.name);
    try testing.expectEqualStrings("LocalType", data.type_name);
}

test "DCPS: SEDP announcement for a locally-created topic does not produce a duplicate" {
    var h = try Harness.init(0x0F);
    defer h.deinit();

    const alloc = testing.allocator;
    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    _ = dp.create_topic("DupTopic", "DupType", .{}, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);

    // Simulate SEDP discovering a writer on the same topic.
    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    fireRemoteWriter(dp_impl, "DupTopic", "DupType");

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_topics(dp.ptr, &handles);

    // Should still be exactly one entry, not two.
    try testing.expectEqual(@as(u32, 1), handles._length);
}
