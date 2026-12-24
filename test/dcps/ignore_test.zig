//! Unit tests for DDS §2.2.2.2.1.28 ignore_participant() and related stubs.
//!
//! Tests inject discovery events directly via disc_callbacks so no real UDP
//! sockets or background threads are needed.

const std = @import("std");
const test_domain = @import("test_domain");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const dcps = zzdds.dcps;
const iface = zzdds.discovery;
const mock_tr = zzdds.mock_transport;
const noop_security = zzdds.noop_security.noop_security_plugins;

const DomainParticipantFactoryImpl = dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = dcps.DomainParticipantImpl;
const DataReaderImpl = dcps.DataReaderImpl;
const TopicImpl = dcps.TopicImpl;
const nil = dcps;

const Discovery = iface.Discovery;
const Callbacks = iface.Callbacks;
const Guid = iface.Guid;
const GuidPrefix = zzdds.rtps.GuidPrefix;
const EntityIds = zzdds.rtps.EntityIds;
const Locator = mock_tr.Locator;
const MockNetwork = mock_tr.MockNetwork;
const MockTransport = mock_tr.MockTransport;

const testing = std.testing;

// ── Noop discovery that captures its Callbacks pointer ───────────────────────

const CapturingDisc = struct {
    callbacks: ?*const Callbacks = null,

    const vtable = Discovery.Vtable{
        .start = start,
        .stop = stop,
        .prepare_writer = noopAW,
        .announce_writer = noopRW,
        .retract_writer = noopRW,
        .prepare_reader = noopAR,
        .announce_reader = noopRR,
        .retract_reader = noopRR,
        .deinit = noopDeinit,
        .wlp_tick = noopWlpTick,
    };

    fn start(ctx: *anyopaque, _: *const iface.ParticipantAnnouncement, cbs: *const Callbacks) anyerror!void {
        const self: *CapturingDisc = @ptrCast(@alignCast(ctx));
        self.callbacks = cbs;
    }
    fn stop(_: *anyopaque) void {}
    fn noopAW(_: *anyopaque, _: *const iface.WriterAnnouncement) anyerror!void {}
    fn noopRW(_: *anyopaque, _: Guid) void {}
    fn noopAR(_: *anyopaque, _: *const iface.ReaderAnnouncement) anyerror!void {}
    fn noopRR(_: *anyopaque, _: Guid) void {}
    fn noopDeinit(_: *anyopaque) void {}
    fn noopWlpTick(_: *anyopaque, _: i64, _: iface.WlpTickInfo) void {}

    fn toDiscovery(self: *CapturingDisc) Discovery {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

// ── Harness ───────────────────────────────────────────────────────────────────

const Harness = struct {
    net: *MockNetwork,
    transport: *MockTransport,
    factory: *DomainParticipantFactoryImpl,
    /// On the heap: the factory keeps a pointer to it, and `init` returns
    /// the Harness by value.
    disc: *CapturingDisc,

    fn init() !Harness {
        var h: Harness = undefined;
        const alloc = testing.allocator;
        h.disc = try alloc.create(CapturingDisc);
        errdefer alloc.destroy(h.disc);
        h.disc.* = .{};
        h.net = try MockNetwork.init(alloc);
        errdefer h.net.deinit();
        h.transport = try MockTransport.init(alloc, h.net, &.{Locator.udp4(.{ 127, 0, 0, 1 }, 7410)});
        errdefer h.transport.deinit();
        h.factory = try DomainParticipantFactoryImpl.init(
            alloc,
            h.transport.transport(),
            h.disc.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        return h;
    }

    fn deinit(self: *Harness) void {
        self.factory.deinit();
        self.transport.deinit();
        self.net.deinit();
        testing.allocator.destroy(self.disc);
    }

    /// Fire on_participant_discovered for a fake remote participant with the
    /// given GUID prefix.
    fn fireParticipantDiscovered(_: *Harness, dp_impl: *DomainParticipantImpl, prefix: GuidPrefix) void {
        const remote_guid = Guid{ .prefix = prefix, .entity_id = EntityIds.participant };
        const data = iface.ParticipantData{
            .guid = remote_guid,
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

    /// Fire on_writer_discovered for a fake remote writer with the given GUID prefix.
    fn fireWriterDiscovered(
        _: *Harness,
        dp_impl: *DomainParticipantImpl,
        prefix: GuidPrefix,
        topic: []const u8,
        type_name: []const u8,
    ) void {
        const writer_guid = Guid{
            .prefix = prefix,
            .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
        };
        var repr = [_]i16{2}; // XCDR2 -- a default reader accepts it, so a genuine match can occur
        var q = iface.DiscoveredWriterData{
            .reliability = .{ .kind = 2, .max_blocking_time = .{} },
            .history = .{ .kind = 0, .depth = 1 },
            .dataRepresentation = .{ ._maximum = 1, ._length = 1, ._buffer = &repr, ._release = false },
        };
        const data = iface.WriterData{
            .guid = writer_guid,
            .participant_guid = Guid{ .prefix = prefix, .entity_id = EntityIds.participant },
            .topic_name = topic,
            .type_name = type_name,
            .qos = &q,
            .unicast_locators = &.{},
            .multicast_locators = &.{},
            .type_object = &.{},
        };
        dp_impl.disc_callbacks.on_writer_discovered(dp_impl.disc_callbacks.ctx, &data);
    }

    /// Fire on_reader_discovered for a fake remote reader with the given GUID prefix.
    fn fireReaderDiscovered(
        _: *Harness,
        dp_impl: *DomainParticipantImpl,
        prefix: GuidPrefix,
        topic: []const u8,
        type_name: []const u8,
    ) void {
        const reader_guid = Guid{
            .prefix = prefix,
            .entity_id = .{ .entity_key = .{ 0, 0, 4 }, .entity_kind = 0x07 },
        };
        var repr = [_]i16{ 2, 0 }; // what a default reader accepts, so a genuine match can occur
        var q = iface.DiscoveredReaderData{
            .reliability = .{ .kind = 2, .max_blocking_time = .{} },
            .dataRepresentation = .{ ._maximum = 2, ._length = 2, ._buffer = &repr, ._release = false },
        };
        const data = iface.ReaderData{
            .guid = reader_guid,
            .participant_guid = Guid{ .prefix = prefix, .entity_id = EntityIds.participant },
            .topic_name = topic,
            .type_name = type_name,
            .qos = &q,
            .unicast_locators = &.{},
            .multicast_locators = &.{},
        };
        dp_impl.disc_callbacks.on_reader_discovered(dp_impl.disc_callbacks.ctx, &data);
    }
};

fn makePrefix(seed: u8) GuidPrefix {
    return .{ .bytes = @splat(seed) };
}

// ── Tests ─────────────────────────────────────────────────────────────────────

test "ignore_participant: removes from discovered cache" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const prefix = makePrefix(0xAA);

    // Discover the remote participant.
    h.fireParticipantDiscovered(dp_impl, prefix);

    // Should appear in the cache.
    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| testing.allocator.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_participants(dp.ptr, &handles);
    try testing.expectEqual(@as(u32, 1), handles._length);
    const handle = handles._buffer.?[0];

    // Ignoring it must remove it and return OK.
    const rc = dp.vtable.ignore_participant(dp.ptr, handle);
    try testing.expectEqual(DDS.RETCODE_OK, rc);

    // Cache should be empty now.
    if (handles._release) {
        if (handles._buffer) |b| testing.allocator.free(b[0..handles._length]);
    }
    handles = .{};
    _ = dp.vtable.get_discovered_participants(dp.ptr, &handles);
    try testing.expectEqual(@as(u32, 0), handles._length);
}

test "ignore_participant: blocks future announcements from same prefix" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const prefix = makePrefix(0xBB);

    // Discover, ignore.
    h.fireParticipantDiscovered(dp_impl, prefix);
    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| testing.allocator.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_participants(dp.ptr, &handles);
    _ = dp.vtable.ignore_participant(dp.ptr, handles._buffer.?[0]);

    // Re-announce from the same prefix — must stay out of the cache.
    h.fireParticipantDiscovered(dp_impl, prefix);
    if (handles._release) {
        if (handles._buffer) |b| testing.allocator.free(b[0..handles._length]);
    }
    handles = .{};
    _ = dp.vtable.get_discovered_participants(dp.ptr, &handles);
    try testing.expectEqual(@as(u32, 0), handles._length);
}

test "ignore_participant: bad handle returns RETCODE_BAD_PARAMETER" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const rc = dp.vtable.ignore_participant(dp.ptr, 0x7FFF_FFFF);
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, rc);
}

test "ignore_participant: writer from ignored prefix not matched" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    // Create a DataReader for "TestTopic".
    const sub = dp.create_subscriber(.{}, null, 0);
    const topic = dp.create_topic("TestTopic", "TestType", .{}, null, 0);
    const topic_desc = @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = sub.create_datareader(topic_desc, dr_qos, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dr_impl: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));

    const prefix = makePrefix(0xCC);

    // Discover and ignore the participant.
    h.fireParticipantDiscovered(dp_impl, prefix);
    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| testing.allocator.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_participants(dp.ptr, &handles);
    _ = dp.vtable.ignore_participant(dp.ptr, handles._buffer.?[0]);

    // Fire on_writer_discovered for an endpoint from the ignored prefix.
    h.fireWriterDiscovered(dp_impl, prefix, "TestTopic", "TestType");

    // The reader must have zero matched writers.
    try testing.expectEqual(@as(usize, 0), dr_impl.matchedWriterCount());
}

test "ignore_participant: reader from ignored prefix not matched to writer" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    // Create a DataWriter for "TestTopic".
    const pub_ = dp.create_publisher(.{}, null, 0);
    const topic = dp.create_topic("TestTopic", "TestType", .{}, null, 0);
    var dw_qos = DDS.DataWriterQos{};
    dw_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dw = pub_.create_datawriter(topic, dw_qos, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dw_impl: *dcps.DataWriterImpl = @ptrCast(@alignCast(dw.ptr));

    const prefix = makePrefix(0xDD);

    // Discover and ignore the participant.
    h.fireParticipantDiscovered(dp_impl, prefix);
    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| testing.allocator.free(b[0..handles._length]);
    };
    _ = dp.vtable.get_discovered_participants(dp.ptr, &handles);
    _ = dp.vtable.ignore_participant(dp.ptr, handles._buffer.?[0]);

    // Fire on_reader_discovered for an endpoint from the ignored prefix.
    h.fireReaderDiscovered(dp_impl, prefix, "TestTopic", "TestType");

    // The writer must have zero matched readers.
    try testing.expectEqual(@as(usize, 0), dw_impl.matchedReaderCount());
}

test "ignore_topic: bad handle returns BAD_PARAMETER" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dp.vtable.ignore_topic(dp.ptr, 0x7FFF_FFFF));
}

test "ignore_topic: writer for ignored topic not matched to reader" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    const sub = dp.create_subscriber(.{}, null, 0);
    const topic = dp.create_topic("IgnoredTopic", "T", .{}, null, 0);
    const topic_handle = topic.vtable.get_instance_handle(topic.ptr);
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = sub.create_datareader(
        @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription(),
        dr_qos,
        null,
        0,
    );
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dr_impl: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));

    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_topic(dp.ptr, topic_handle));
    h.fireWriterDiscovered(dp_impl, makePrefix(0xE0), "IgnoredTopic", "T");
    try testing.expectEqual(@as(usize, 0), dr_impl.matchedWriterCount());
}

test "ignore_topic: reader for ignored topic not matched to writer" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    const pub_ = dp.create_publisher(.{}, null, 0);
    const topic = dp.create_topic("IgnoredTopic", "T", .{}, null, 0);
    const topic_handle = topic.vtable.get_instance_handle(topic.ptr);
    var dw_qos = DDS.DataWriterQos{};
    dw_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dw = pub_.create_datawriter(topic, dw_qos, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dw_impl: *dcps.DataWriterImpl = @ptrCast(@alignCast(dw.ptr));

    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_topic(dp.ptr, topic_handle));
    h.fireReaderDiscovered(dp_impl, makePrefix(0xE1), "IgnoredTopic", "T");
    try testing.expectEqual(@as(usize, 0), dw_impl.matchedReaderCount());
}

test "ignore_publication: ignored writer not matched to reader" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    // Discovered before any reader, so nothing matches it yet. Its handle is
    // the one its DCPSPublication sample carries.
    const prefix = makePrefix(0xE2);
    h.fireWriterDiscovered(dp_impl, prefix, "PubTopic", "T");
    const announced = dp_impl.builtin_sub.?.pub_dr.takeRaw() orelse return error.NoSample;
    testing.allocator.free(announced.data);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_publication(dp.ptr, announced.info.instance_handle));

    const sub = dp.create_subscriber(.{}, null, 0);
    const topic = dp.create_topic("PubTopic", "T", .{}, null, 0);
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = sub.create_datareader(
        @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription(),
        dr_qos,
        null,
        0,
    );
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dr_impl: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));

    // Neither the reader's creation nor the writer's next announcement
    // matches it.
    try testing.expectEqual(@as(usize, 0), dr_impl.matchedWriterCount());
    h.fireWriterDiscovered(dp_impl, prefix, "PubTopic", "T");
    try testing.expectEqual(@as(usize, 0), dr_impl.matchedWriterCount());
}

test "ignore_subscription: ignored reader not matched to writer" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    // As for ignore_publication, with the DCPSSubscription sample.
    const prefix = makePrefix(0xE3);
    h.fireReaderDiscovered(dp_impl, prefix, "SubTopic", "T");
    const announced = dp_impl.builtin_sub.?.sub_dr.takeRaw() orelse return error.NoSample;
    testing.allocator.free(announced.data);
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_subscription(dp.ptr, announced.info.instance_handle));

    const pub_ = dp.create_publisher(.{}, null, 0);
    const topic = dp.create_topic("SubTopic", "T", .{}, null, 0);
    var dw_qos = DDS.DataWriterQos{};
    dw_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dw = pub_.create_datawriter(topic, dw_qos, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dw_impl: *dcps.DataWriterImpl = @ptrCast(@alignCast(dw.ptr));

    try testing.expectEqual(@as(usize, 0), dw_impl.matchedReaderCount());
    h.fireReaderDiscovered(dp_impl, prefix, "SubTopic", "T");
    try testing.expectEqual(@as(usize, 0), dw_impl.matchedReaderCount());
}

test "ignore_publication and ignore_subscription refuse a handle that names no such endpoint" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    h.fireReaderDiscovered(dp_impl, makePrefix(0xE4), "SomeTopic", "T");
    const reader = dp_impl.builtin_sub.?.sub_dr.takeRaw() orelse return error.NoSample;
    testing.allocator.free(reader.data);

    // A reader is not a publication, nor the participant a subscription.
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dp.vtable.ignore_publication(dp.ptr, reader.info.instance_handle));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dp.vtable.ignore_subscription(dp.ptr, dp.vtable.get_instance_handle(dp.ptr)));
    // Nor is a handle never given.
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dp.vtable.ignore_publication(dp.ptr, 0x7FFF_0000));
}

// ── Retroactive-match scan vs. an ignore applied after discovery ────────────
//
// Every test above ignores first, then discovers -- covering the "normal"
// order onWriterDiscovered/onReaderDiscovered's own ignore-list guards
// handle. There's a second, symmetric path: pubAnnounceProtoWriter/
// subAnnounceProtoReader's own retroactive-match scan, run when a *local*
// writer/reader is created (or a previously-disabled one is enabled) after
// some remote counterpart was already discovered. ignore_*() never
// retroactively purges the discovery cache (self.discovered_readers/
// self.discovered_writers), so a counterpart discovered *before* an ignore
// call still sits there when this scan runs -- these two tests reverse the
// order (discover, then ignore, then create-and-enable the local entity) to
// prove that scan's own ignore-list guards (participant.zig, found building
// integration-tests/ignore-entities) hold too. No test exercised this order
// before (found via a kcov/PR-diff coverage-gap comparison).

test "ignore_topic: retroactive writer-creation scan skips a reader ignored after it was discovered" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    const topic = dp.create_topic("RetroTopic", "T", .{}, null, 0);
    const topic_handle = topic.vtable.get_instance_handle(topic.ptr);

    // Discovered first, before anything is ignored -- lands in
    // self.discovered_readers.
    h.fireReaderDiscovered(dp_impl, makePrefix(0xF0), "RetroTopic", "T");

    // Ignored second. Doesn't purge the entry fired above.
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_topic(dp.ptr, topic_handle));

    // Creating (and enabling, the default) a writer on the same topic third
    // triggers announceDataWriter()'s retroactive scan over
    // self.discovered_readers -- must still skip the reader above despite
    // predating the ignore.
    const pub_ = dp.create_publisher(.{}, null, 0);
    var dw_qos = DDS.DataWriterQos{};
    dw_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dw = pub_.create_datawriter(topic, dw_qos, null, 0);
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dw_impl: *dcps.DataWriterImpl = @ptrCast(@alignCast(dw.ptr));

    try testing.expectEqual(@as(usize, 0), dw_impl.matchedReaderCount());
}

test "ignore_topic: retroactive reader-creation scan skips a writer ignored after it was discovered" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));

    const topic = dp.create_topic("RetroTopic2", "T", .{}, null, 0);
    const topic_handle = topic.vtable.get_instance_handle(topic.ptr);

    // Discovered first, before anything is ignored -- lands in
    // self.discovered_writers.
    h.fireWriterDiscovered(dp_impl, makePrefix(0xF1), "RetroTopic2", "T");

    // Ignored second. Doesn't purge the entry fired above.
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_topic(dp.ptr, topic_handle));

    // Creating (and enabling, the default) a reader on the same topic third
    // triggers announceDataReader()'s retroactive scan over
    // self.discovered_writers -- must still skip the writer above despite
    // predating the ignore.
    const sub = dp.create_subscriber(.{}, null, 0);
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = sub.create_datareader(
        @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription(),
        dr_qos,
        null,
        0,
    );
    defer _ = dp.vtable.delete_contained_entities(dp.ptr);
    const dr_impl: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));

    try testing.expectEqual(@as(usize, 0), dr_impl.matchedWriterCount());
}

test "ignore_publication/subscription: duplicate call is idempotent" {
    var h = try Harness.init();
    defer h.deinit();

    const dpf = h.factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    h.fireWriterDiscovered(dp_impl, makePrefix(0xE5), "SomeTopic", "T");
    h.fireReaderDiscovered(dp_impl, makePrefix(0xE6), "SomeTopic", "T");
    const writer = dp_impl.builtin_sub.?.pub_dr.takeRaw() orelse return error.NoSample;
    testing.allocator.free(writer.data);
    const reader = dp_impl.builtin_sub.?.sub_dr.takeRaw() orelse return error.NoSample;
    testing.allocator.free(reader.data);

    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_publication(dp.ptr, writer.info.instance_handle));
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_publication(dp.ptr, writer.info.instance_handle));
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_subscription(dp.ptr, reader.info.instance_handle));
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.ignore_subscription(dp.ptr, reader.info.instance_handle));
    try testing.expectEqual(@as(usize, 1), dp_impl.ignored_publications.items.len);
    try testing.expectEqual(@as(usize, 1), dp_impl.ignored_subscriptions.items.len);
}
