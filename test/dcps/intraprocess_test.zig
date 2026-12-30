//! IntraProcessDelivery DCPS integration tests.
//!
//! These tests use IntraProcessDelivery (MemoryTransport + DirectDiscovery) in
//! place of SpdpSedpDiscovery + MockTransport.  Benefits over mock_loopback_test:
//!   - No `deliverAll()` pump — data delivery is synchronous
//!   - No `sleepNs()` loops — endpoint matching is synchronous (no SPDP timer)
//!   - Tests are pure functional assertions with no timing dependencies
//!
//! These tests form the seed suite for Phase 30 (QoS runtime) and Phase 31
//! (instance lifecycle / read-take semantics).  MockTransport tests in
//! mock_loopback_test.zig are retained; they cover the RTPS protocol layer
//! (Heartbeat/AckNack, SPDP/SEDP sequences) not the DCPS API layer.
//!
//! Topology (two factories, shared IntraProcessDelivery):
//!   Writer factory: participant → publisher → DataWriter
//!   Reader factory: participant → subscriber → DataReader
//!   DirectDiscovery fires on_writer/reader_discovered synchronously.
//!   MemoryTransport delivers RTPS DATA synchronously on write().

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DataWriterImpl = zzdds.dcps.DataWriterImpl;
const DataReaderImpl = zzdds.dcps.DataReaderImpl;
const TopicImpl = zzdds.dcps.TopicImpl;
const nil = zzdds.dcps;
const noop_security = zzdds.noop_security.noop_security_plugins;
const RtpsTimestamp = zzdds.util.time.RtpsTimestamp;
const history_mod = zzdds.rtps.history;

const testing = std.testing;

// CDR_LE encapsulation header + distinguishable payload byte.
const PAYLOAD_A = [_]u8{ 0x00, 0x01, 0x00, 0x03, 0xAA, 0x00, 0x00, 0x00 };
const PAYLOAD_B = [_]u8{ 0x00, 0x01, 0x00, 0x03, 0xBB, 0x00, 0x00, 0x00 };
const PAYLOAD_C = [_]u8{ 0x00, 0x01, 0x00, 0x03, 0xCC, 0x00, 0x00, 0x00 };

// ── Test fixture ──────────────────────────────────────────────────────────────

/// Wires up two factory instances (writer side + reader side) sharing one
/// IntraProcessDelivery bundle. Endpoint matching and data delivery are both
/// synchronous — no pump or sleep required.
const Fixture = struct {
    alloc: std.mem.Allocator,
    mr: *ManualRuntime,
    delivery: IntraProcessDelivery,

    // Writer side
    t_w: *zzdds.intraprocess.MemoryTransport,
    d_w: *zzdds.intraprocess.DirectDiscovery,
    factory_w: *DomainParticipantFactoryImpl,
    dp_w: DDS.DomainParticipant,
    pub_w: DDS.Publisher,
    topic_w: DDS.Topic,

    // Reader side
    t_r: *zzdds.intraprocess.MemoryTransport,
    d_r: *zzdds.intraprocess.DirectDiscovery,
    factory_r: *DomainParticipantFactoryImpl,
    dp_r: DDS.DomainParticipant,
    sub_r: DDS.Subscriber,
    topic_r: DDS.Topic,

    fn init(
        alloc: std.mem.Allocator,
        topic_name: [:0]const u8,
        type_name: [:0]const u8,
    ) !Fixture {
        return initTyped(alloc, topic_name, type_name, &.{}, &.{});
    }

    /// As `init`, with the type's XTypes metadata registered with both
    /// participants (none when `type_information` is empty).
    fn initTyped(
        alloc: std.mem.Allocator,
        topic_name: [:0]const u8,
        type_name: [:0]const u8,
        type_information: []const u8,
        type_objects: []const u8,
    ) !Fixture {
        const mr = try std.heap.page_allocator.create(ManualRuntime);
        errdefer std.heap.page_allocator.destroy(mr);
        mr.init();
        errdefer mr.deinit();
        var delivery = try IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();

        // Writer side.
        const t_w = try delivery.newTransport();
        errdefer t_w.deinit();
        const d_w = try delivery.newDiscovery();
        errdefer d_w.deinit();
        const factory_w = try DomainParticipantFactoryImpl.init(
            alloc,
            t_w.transport(),
            d_w.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        errdefer factory_w.deinit();
        const dpf_w = factory_w.toDDSFactory();
        const dp_w = dpf_w.create_participant(test_domain.get(), .{}, null, 0);
        if (type_information.len > 0) try zzdds.raw_ops.registerTypeMetadata(dp_w, type_name, type_information, type_objects);
        const pub_w = dp_w.create_publisher(.{}, null, 0);
        const topic_w = dp_w.create_topic(
            topic_name,
            type_name,
            .{},
            null,
            0,
        );

        // Reader side.
        const t_r = try delivery.newTransport();
        errdefer t_r.deinit();
        const d_r = try delivery.newDiscovery();
        errdefer d_r.deinit();
        const factory_r = try DomainParticipantFactoryImpl.init(
            alloc,
            t_r.transport(),
            d_r.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        errdefer factory_r.deinit();
        const dpf_r = factory_r.toDDSFactory();
        const dp_r = dpf_r.create_participant(test_domain.get(), .{}, null, 0);
        if (type_information.len > 0) try zzdds.raw_ops.registerTypeMetadata(dp_r, type_name, type_information, type_objects);
        const sub_r = dp_r.create_subscriber(.{}, null, 0);
        const topic_r = dp_r.create_topic(
            topic_name,
            type_name,
            .{},
            null,
            0,
        );

        return .{
            .mr = mr,
            .alloc = alloc,
            .delivery = delivery,
            .t_w = t_w,
            .d_w = d_w,
            .factory_w = factory_w,
            .dp_w = dp_w,
            .pub_w = pub_w,
            .topic_w = topic_w,
            .t_r = t_r,
            .d_r = d_r,
            .factory_r = factory_r,
            .dp_r = dp_r,
            .sub_r = sub_r,
            .topic_r = topic_r,
        };
    }

    fn deinit(self: *Fixture) void {
        _ = self.factory_w.toDDSFactory().delete_participant(self.dp_w);
        _ = self.factory_r.toDDSFactory().delete_participant(self.dp_r);
        self.mr.settle();
        self.factory_w.deinit();
        self.factory_r.deinit();
        self.d_w.deinit();
        self.d_r.deinit();
        self.t_w.deinit();
        self.t_r.deinit();
        self.delivery.deinit();
        self.mr.deinit();
        std.heap.page_allocator.destroy(self.mr);
    }

    /// Delivers what was sent so far (a no-op on the default build).
    fn settle(self: *Fixture) void {
        self.mr.settle();
    }

    /// Create a matched writer+reader pair. Endpoint matching happens
    /// synchronously inside create_datawriter/create_datareader via
    /// DirectDiscovery — no pump needed.
    fn makeWriterReader(
        self: *Fixture,
        dw_qos: DDS.DataWriterQos,
        dr_qos: DDS.DataReaderQos,
    ) struct { dw: *DataWriterImpl, dr: *DataReaderImpl } {
        const topic_desc_r = @as(*TopicImpl, @ptrCast(@alignCast(self.topic_r.ptr))).toTopicDescription();
        const dr = self.sub_r.create_datareader(
            topic_desc_r,
            dr_qos,
            null,
            0,
        );
        const dw = self.pub_w.create_datawriter(
            self.topic_w,
            dw_qos,
            null,
            0,
        );
        // Matching runs on the runtime too.
        self.mr.settle();
        return .{
            .dw = @ptrCast(@alignCast(dw.ptr)),
            .dr = @ptrCast(@alignCast(dr.ptr)),
        };
    }
};

// ── Helpers ───────────────────────────────────────────────────────────────────

fn writeRaw(dw: *DataWriterImpl, payload: []const u8) !void {
    _ = try dw.writeRaw(
        .alive,
        RtpsTimestamp.now(),
        std.mem.zeroes([16]u8),
        payload,
    );
}

fn drainSamples(alloc: std.mem.Allocator, dr: *DataReaderImpl) ![][]u8 {
    var samples: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (samples.items) |s| alloc.free(s);
        samples.deinit(alloc);
    }
    while (dr.takeRaw()) |sample| try samples.append(alloc, sample.data);
    return samples.toOwnedSlice(alloc);
}

// ── Tests ─────────────────────────────────────────────────────────────────────

test "intraprocess: BEST_EFFORT single sample delivered synchronously" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;

    const pair = fx.makeWriterReader(dw_qos, dr_qos);

    try writeRaw(pair.dw, &PAYLOAD_A);
    fx.settle();

    // No deliverAll(), no sleep — delivery is synchronous.
    const samples = try drainSamples(alloc, pair.dr);
    defer {
        for (samples) |s| alloc.free(s);
        alloc.free(samples);
    }

    try testing.expectEqual(@as(usize, 1), samples.len);
    try testing.expectEqualSlices(u8, &PAYLOAD_A, samples[0]);
}

test "intraprocess: a Zig write loan, filled in place, delivers exactly the bytes published" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const topic_desc_r = @as(*TopicImpl, @ptrCast(@alignCast(fx.topic_r.ptr))).toTopicDescription();
    const dr = fx.sub_r.create_datareader(topic_desc_r, dr_qos, null, 0);
    const dw = fx.pub_w.create_datawriter(fx.topic_w, dw_qos, null, 0);
    fx.settle();

    // A loan larger than the sample: the bytes past the length published,
    // set to a marker, must not be delivered.
    var loan = try zzdds.loanRaw(dw, PAYLOAD_A.len + 3);
    try testing.expect(std.mem.isAligned(@intFromPtr(loan.data.ptr), 8));
    @memcpy(loan.data[0..PAYLOAD_A.len], &PAYLOAD_A);
    @memset(loan.data[PAYLOAD_A.len..], 0xEE);
    try zzdds.publishLoanRaw(dw, &loan, PAYLOAD_A.len, .alive, std.mem.zeroes([16]u8));
    try testing.expectEqual(@as(usize, 0), loan.data.len);
    fx.settle();

    const samples = try drainSamples(alloc, @ptrCast(@alignCast(dr.ptr)));
    defer {
        for (samples) |s| alloc.free(s);
        alloc.free(samples);
    }
    try testing.expectEqual(@as(usize, 1), samples.len);
    try testing.expectEqualSlices(u8, &PAYLOAD_A, samples[0]);
}

test "intraprocess: BEST_EFFORT three samples in order" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;

    const pair = fx.makeWriterReader(dw_qos, dr_qos);

    try writeRaw(pair.dw, &PAYLOAD_A);
    try writeRaw(pair.dw, &PAYLOAD_B);
    try writeRaw(pair.dw, &PAYLOAD_C);
    fx.settle();

    const samples = try drainSamples(alloc, pair.dr);
    defer {
        for (samples) |s| alloc.free(s);
        alloc.free(samples);
    }

    try testing.expectEqual(@as(usize, 3), samples.len);
    try testing.expectEqualSlices(u8, &PAYLOAD_A, samples[0]);
    try testing.expectEqualSlices(u8, &PAYLOAD_B, samples[1]);
    try testing.expectEqualSlices(u8, &PAYLOAD_C, samples[2]);
}

test "intraprocess: incompatible QoS — no delivery, incompat counter incremented" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    // BEST_EFFORT writer vs RELIABLE reader — incompatible by DDS spec.
    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;

    const pair = fx.makeWriterReader(dw_qos, dr_qos);

    try writeRaw(pair.dw, &PAYLOAD_A);
    fx.settle();

    // No sample delivered — proxies were never added due to QoS mismatch.
    const samples = try drainSamples(alloc, pair.dr);
    defer {
        for (samples) |s| alloc.free(s);
        alloc.free(samples);
    }

    try testing.expectEqual(@as(usize, 0), samples.len);
    try testing.expect(pair.dr.incompat_total.load(.acquire) > 0);
    try testing.expect(pair.dw.incompat_total.load(.acquire) > 0);
}

test "intraprocess: writer created before reader — reader gets history via TRANSIENT_LOCAL" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dw_qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;

    // Write BEFORE creating the reader.
    const topic_w = fx.topic_w;
    const dw_raw = fx.pub_w.create_datawriter(
        topic_w,
        dw_qos,
        null,
        0,
    );
    const dw: *DataWriterImpl = @ptrCast(@alignCast(dw_raw.ptr));
    try writeRaw(dw, &PAYLOAD_A);
    try writeRaw(dw, &PAYLOAD_B);
    fx.settle();

    // Now create the reader — DirectDiscovery fires on_reader_discovered,
    // which triggers history replay via addMatchedReader.
    const topic_desc_r = @as(*TopicImpl, @ptrCast(@alignCast(fx.topic_r.ptr))).toTopicDescription();
    const dr_raw = fx.sub_r.create_datareader(
        topic_desc_r,
        dr_qos,
        null,
        0,
    );
    const dr: *DataReaderImpl = @ptrCast(@alignCast(dr_raw.ptr));
    fx.settle();

    const samples = try drainSamples(alloc, dr);
    defer {
        for (samples) |s| alloc.free(s);
        alloc.free(samples);
    }

    try testing.expectEqual(@as(usize, 2), samples.len);
    try testing.expectEqualSlices(u8, &PAYLOAD_A, samples[0]);
    try testing.expectEqualSlices(u8, &PAYLOAD_B, samples[1]);
}

test "intraprocess: set_listener fires on_data_available immediately for already-buffered data" {
    // Regression for a real bug found building zzdds-examples' `catchup`
    // example: an application that creates a reader with no listener (to
    // avoid dispatching into not-yet-initialized app state -- the fix for
    // a *different* real bug, an uninitialized-listener-state race), then
    // finishes its own setup, then calls set_listener() -- exactly this
    // test's sequence. DDS status conditions/listeners are level-triggered:
    // enabling a listener for an already-active status (here,
    // DATA_AVAILABLE_STATUS, since the writer's historical batch was
    // fully delivered into the reader's cache before the reader even
    // existed) must notify immediately, not silently wait for a new
    // arrival that may never come. wait_for_historical_data() tracks
    // RTPS-level delivery, not listener dispatch, so it reports success
    // regardless -- an application relying solely on its listener to learn
    // "historical data arrived" would otherwise never find out.
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dw_qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;

    // Write BEFORE creating the reader -- the historical batch this
    // example's whole design is about.
    const topic_w = fx.topic_w;
    const dw_raw = fx.pub_w.create_datawriter(topic_w, dw_qos, null, 0);
    const dw: *DataWriterImpl = @ptrCast(@alignCast(dw_raw.ptr));
    try writeRaw(dw, &PAYLOAD_A);
    try writeRaw(dw, &PAYLOAD_B);
    fx.settle();

    // Create the reader with NO listener -- matching the real application
    // pattern this regression is about. Once the match and history replay
    // settle, PAYLOAD_A/B are sitting in the reader's cache, unnotified.
    const topic_desc_r = @as(*TopicImpl, @ptrCast(@alignCast(fx.topic_r.ptr))).toTopicDescription();
    const dr_raw = fx.sub_r.create_datareader(topic_desc_r, dr_qos, null, 0);
    fx.settle();

    var fired: i32 = 0;
    const Ctx = struct {
        fn onDataAvailable(_: *anyopaque, listener_data: ?*anyopaque) callconv(.c) void {
            @as(*i32, @ptrCast(@alignCast(listener_data.?))).* += 1;
        }
    };
    const listener = DDS.DataReaderListener{
        .listener_data = &fired,
        .on_data_available = Ctx.onDataAvailable,
    };

    // The fix under test: this must fire on_data_available for the data
    // that arrived before the listener was ever attached, with no new
    // arrival (on the shared runtime, once the dispatch it posts has run).
    try testing.expectEqual(DDS.RETCODE_OK, dr_raw.set_listener(listener, DDS.DATA_AVAILABLE_STATUS));
    fx.settle();
    try testing.expectEqual(@as(i32, 1), fired);
}

test "intraprocess: same-participant writer and reader — no self-delivery" {
    const alloc = testing.allocator;
    var delivery = try IntraProcessDelivery.init(alloc);
    defer delivery.deinit();

    // Single participant owns both writer and reader.
    const t = try delivery.newTransport();
    defer t.deinit();
    const d = try delivery.newDiscovery();
    defer d.deinit();
    var factory = try DomainParticipantFactoryImpl.init(
        alloc,
        t.transport(),
        d.toDiscovery(),
        noop_security,
        .spec_random,
        .{},
    );
    defer factory.deinit();
    const dpf = factory.toDDSFactory();
    const dp = dpf.create_participant(test_domain.get(), .{}, null, 0);
    defer _ = dpf.delete_participant(dp);

    const publisher = dp.create_publisher(.{}, null, 0);
    const subscriber = dp.create_subscriber(.{}, null, 0);
    const topic = dp.create_topic(
        "SelfTopic",
        "SelfType",
        .{},
        null,
        0,
    );
    const topic_desc = @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;

    const dr_raw = subscriber.create_datareader(topic_desc, dr_qos, null, 0);
    const dw_raw = publisher.create_datawriter(topic, dw_qos, null, 0);

    const dr: *DataReaderImpl = @ptrCast(@alignCast(dr_raw.ptr));
    const dw: *DataWriterImpl = @ptrCast(@alignCast(dw_raw.ptr));

    try writeRaw(dw, &PAYLOAD_A);

    // DDS spec: a writer does not match its own reader on the same participant.
    // DirectDiscovery does not fire on_writer_discovered for the announcing participant's
    // own callbacks, so the reader proxy is never added — no sample delivered.
    const samples = try drainSamples(alloc, dr);
    defer {
        for (samples) |s| alloc.free(s);
        alloc.free(samples);
    }

    try testing.expectEqual(@as(usize, 0), samples.len);
}

/// The GROUP_DATA of the last DCPSPublication or DCPSSubscription sample
/// `dr` holds (`T` its type), owned, after taking them all; null with none.
fn lastBuiltinGroupData(comptime T: type, alloc: std.mem.Allocator, dr: *DataReaderImpl) !?[]u8 {
    return lastBuiltinOctets(T, "group_data", alloc, dr);
}

/// `lastBuiltinGroupData`, for the policy `field` holding octets.
fn lastBuiltinOctets(comptime T: type, comptime field: []const u8, alloc: std.mem.Allocator, dr: *DataReaderImpl) !?[]u8 {
    var last: ?[]u8 = null;
    errdefer if (last) |l| alloc.free(l);
    while (dr.takeRaw()) |sample| {
        defer alloc.free(sample.data);
        if (!sample.info.valid_data) continue;
        var cdr = try zzdds.zidl_cdr.CdrReader.init(sample.data);
        var v: T = .{};
        try T.deserializeInto(&v, &cdr, alloc);
        defer v.deinit(alloc);
        const g = @field(v, field).value;
        const bytes: []const u8 = if (g._buffer) |buf| buf[0..g._length] else &.{};
        if (last) |l| alloc.free(l);
        last = null;
        last = try alloc.dupe(u8, bytes);
    }
    return last;
}

fn octets(bytes: []const u8) @FieldType(DDS.GroupDataQosPolicy, "value") {
    return .{ ._buffer = @constCast(bytes.ptr), ._length = @intCast(bytes.len), ._maximum = @intCast(bytes.len), ._release = false };
}

fn topicOctets(bytes: []const u8) @FieldType(DDS.TopicDataQosPolicy, "value") {
    return .{ ._buffer = @constCast(bytes.ptr), ._length = @intCast(bytes.len), ._maximum = @intCast(bytes.len), ._release = false };
}

test "intraprocess: a remote participant's DCPSPublication and DCPSSubscription carry the Publisher's and Subscriber's GROUP_DATA, and its change" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();
    const ParticipantImpl = zzdds.dcps.DomainParticipantImpl;
    const pub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_r.ptr))).builtin_sub.?.pub_dr;
    const sub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_w.ptr))).builtin_sub.?.sub_dr;

    var pub_qos = DDS.PublisherQos{};
    pub_qos.group_data.value = octets("pub-1");
    try testing.expectEqual(DDS.RETCODE_OK, fx.pub_w.set_qos(pub_qos));
    var sub_qos = DDS.SubscriberQos{};
    sub_qos.group_data.value = octets(&.{ 0, 0xff, 's' });
    try testing.expectEqual(DDS.RETCODE_OK, fx.sub_r.set_qos(sub_qos));
    _ = fx.makeWriterReader(.{}, .{});

    const first_pub = (try lastBuiltinGroupData(DDS.PublicationBuiltinTopicData, alloc, pub_seen)) orelse return error.NoSample;
    defer alloc.free(first_pub);
    try testing.expectEqualSlices(u8, "pub-1", first_pub);
    const first_sub = (try lastBuiltinGroupData(DDS.SubscriptionBuiltinTopicData, alloc, sub_seen)) orelse return error.NoSample;
    defer alloc.free(first_sub);
    try testing.expectEqualSlices(u8, &.{ 0, 0xff, 's' }, first_sub);

    // A change is announced again; one that changes nothing is not.
    pub_qos.group_data.value = octets("pub-2");
    try testing.expectEqual(DDS.RETCODE_OK, fx.pub_w.set_qos(pub_qos));
    sub_qos.group_data.value = .{};
    try testing.expectEqual(DDS.RETCODE_OK, fx.sub_r.set_qos(sub_qos));
    fx.settle();
    const next_pub = (try lastBuiltinGroupData(DDS.PublicationBuiltinTopicData, alloc, pub_seen)) orelse return error.NoSample;
    defer alloc.free(next_pub);
    try testing.expectEqualSlices(u8, "pub-2", next_pub);
    const next_sub = (try lastBuiltinGroupData(DDS.SubscriptionBuiltinTopicData, alloc, sub_seen)) orelse return error.NoSample;
    defer alloc.free(next_sub);
    try testing.expectEqual(@as(usize, 0), next_sub.len);

    try testing.expectEqual(DDS.RETCODE_OK, fx.pub_w.set_qos(pub_qos));
    fx.settle();
    try testing.expectEqual(@as(?[]u8, null), try lastBuiltinGroupData(DDS.PublicationBuiltinTopicData, alloc, pub_seen));
}

test "intraprocess: a remote participant's DCPSPublication and DCPSSubscription carry their Topic's TOPIC_DATA, and its change" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();
    const ParticipantImpl = zzdds.dcps.DomainParticipantImpl;
    const pub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_r.ptr))).builtin_sub.?.pub_dr;
    const sub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_w.ptr))).builtin_sub.?.sub_dr;

    // Set before its endpoints exist, and read back as set.
    var w_qos = DDS.TopicQos{};
    w_qos.topic_data.value = topicOctets("topic-1");
    try testing.expectEqual(DDS.RETCODE_OK, fx.topic_w.set_qos(w_qos));
    var got: DDS.TopicQos = .{};
    try testing.expectEqual(DDS.RETCODE_OK, fx.topic_w.get_qos(&got));
    defer got.deinit(alloc);
    try testing.expectEqualSlices(u8, "topic-1", got.topic_data.value._buffer.?[0..got.topic_data.value._length]);
    _ = fx.makeWriterReader(.{}, .{});

    const first_pub = (try lastBuiltinOctets(DDS.PublicationBuiltinTopicData, "topic_data", alloc, pub_seen)) orelse return error.NoSample;
    defer alloc.free(first_pub);
    try testing.expectEqualSlices(u8, "topic-1", first_pub);
    const first_sub = (try lastBuiltinOctets(DDS.SubscriptionBuiltinTopicData, "topic_data", alloc, sub_seen)) orelse return error.NoSample;
    defer alloc.free(first_sub);
    try testing.expectEqual(@as(usize, 0), first_sub.len);

    // A change once they are announced announces them again; one that
    // changes nothing, or changes only another policy, does not.
    w_qos.topic_data.value = topicOctets("topic-2");
    try testing.expectEqual(DDS.RETCODE_OK, fx.topic_w.set_qos(w_qos));
    var r_qos = DDS.TopicQos{};
    r_qos.topic_data.value = topicOctets(&.{ 0, 0xee });
    try testing.expectEqual(DDS.RETCODE_OK, fx.topic_r.set_qos(r_qos));
    fx.settle();
    const next_pub = (try lastBuiltinOctets(DDS.PublicationBuiltinTopicData, "topic_data", alloc, pub_seen)) orelse return error.NoSample;
    defer alloc.free(next_pub);
    try testing.expectEqualSlices(u8, "topic-2", next_pub);
    const next_sub = (try lastBuiltinOctets(DDS.SubscriptionBuiltinTopicData, "topic_data", alloc, sub_seen)) orelse return error.NoSample;
    defer alloc.free(next_sub);
    try testing.expectEqualSlices(u8, &.{ 0, 0xee }, next_sub);

    try testing.expectEqual(DDS.RETCODE_OK, fx.topic_w.set_qos(w_qos));
    w_qos.transport_priority.value = 3;
    try testing.expectEqual(DDS.RETCODE_OK, fx.topic_w.set_qos(w_qos));
    fx.settle();
    try testing.expectEqual(@as(?[]u8, null), try lastBuiltinOctets(DDS.PublicationBuiltinTopicData, "topic_data", alloc, pub_seen));

    // A reader on a ContentFilteredTopic announces its related Topic's.
    const cft = fx.dp_r.create_contentfilteredtopic("IPTopicCft", fx.topic_r, "", &DDS.StringSeq{});
    defer _ = fx.dp_r.delete_contentfilteredtopic(cft);
    const cft_impl: *zzdds.dcps.ContentFilteredTopicImpl = @ptrCast(@alignCast(cft.ptr));
    const cft_reader = fx.sub_r.create_datareader(cft_impl.toTopicDescription(), .{}, null, 0);
    try testing.expect(cft_reader.ptr != zzdds.dcps.nil_datareader.ptr);
    defer _ = fx.sub_r.delete_datareader(cft_reader);
    fx.settle();
    const cft_sub = (try lastBuiltinOctets(DDS.SubscriptionBuiltinTopicData, "topic_data", alloc, sub_seen)) orelse return error.NoSample;
    defer alloc.free(cft_sub);
    try testing.expectEqualSlices(u8, &.{ 0, 0xee }, cft_sub);
}

/// The USER_DATA of the last DCPSParticipant sample `dr` holds, owned,
/// after taking them all; null with none.
fn lastParticipantUserData(alloc: std.mem.Allocator, dr: *DataReaderImpl) !?[]u8 {
    var last: ?[]u8 = null;
    errdefer if (last) |l| alloc.free(l);
    while (dr.takeRaw()) |sample| {
        defer alloc.free(sample.data);
        if (!sample.info.valid_data) continue;
        var cdr = try zzdds.zidl_cdr.CdrReader.init(sample.data);
        var v: DDS.ParticipantBuiltinTopicData = .{};
        try DDS.ParticipantBuiltinTopicData.deserializeInto(&v, &cdr, alloc);
        defer v.deinit(alloc);
        const u = v.user_data.value;
        const bytes: []const u8 = if (u._buffer) |buf| buf[0..u._length] else &.{};
        if (last) |l| alloc.free(l);
        last = null;
        last = try alloc.dupe(u8, bytes);
    }
    return last;
}

fn userOctets(bytes: []const u8) @FieldType(DDS.UserDataQosPolicy, "value") {
    return .{ ._buffer = @constCast(bytes.ptr), ._length = @intCast(bytes.len), ._maximum = @intCast(bytes.len), ._release = false };
}

test "intraprocess: a remote participant's DCPSParticipant carries its USER_DATA, and its change" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();
    const ParticipantImpl = zzdds.dcps.DomainParticipantImpl;
    const seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_r.ptr))).builtin_sub.?.part_dr;
    // The only other participant.
    alloc.free((try lastParticipantUserData(alloc, seen)) orelse return error.NoSample);

    var qos = DDS.DomainParticipantQos{};
    qos.user_data.value = userOctets("user-1");
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp_w.set_qos(qos));
    fx.settle();
    const first = (try lastParticipantUserData(alloc, seen)) orelse return error.NoSample;
    defer alloc.free(first);
    try testing.expectEqualSlices(u8, "user-1", first);

    // Unchanged, or another policy changed: not announced again.
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp_w.set_qos(qos));
    qos.entity_factory.autoenable_created_entities = false;
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp_w.set_qos(qos));
    fx.settle();
    try testing.expectEqual(@as(?[]u8, null), try lastParticipantUserData(alloc, seen));

    qos.user_data.value = .{};
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp_w.set_qos(qos));
    fx.settle();
    const cleared = (try lastParticipantUserData(alloc, seen)) orelse return error.NoSample;
    defer alloc.free(cleared);
    try testing.expectEqual(@as(usize, 0), cleared.len);
}

// Regression for a real gap found via zzdds-examples' `catchup` review
// (Greptile flagged: a listener callback that's still draining its take()
// loop can race an independent completion path that deletes the reader,
// with nothing stopping the callback's own take() from dereferencing
// already-freed memory). Every RTPS/protocol-dispatch callback in
// dcps/reader.zig already guards itself with `self.quiesce.acquire()`
// before touching `self`; `zzdds.takeRaw` (raw_ops.zig -- what every
// binding's generated take()/read() wrapper actually calls) previously had
// no such guard at all. This test doesn't reproduce the exact timing race
// (that's what the isolated zzdds-examples repro loop is for) -- it proves
// the behavioral contract the fix relies on: once a reader's teardown has
// begun, `zzdds.takeRaw` must refuse to see even genuinely pending,
// already-delivered data, rather than blindly dereferencing a struct that
// might already be gone, regardless of whether *this specific* call
// happens to race the free.
test "intraprocess: zzdds.takeRaw refuses pending data once teardown has begun, even before the struct is freed" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();

    var dw_qos = DDS.DataWriterQos{};
    var dr_qos = DDS.DataReaderQos{};
    dw_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    dr_qos.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;

    const topic_desc_r = @as(*TopicImpl, @ptrCast(@alignCast(fx.topic_r.ptr))).toTopicDescription();
    const dr = fx.sub_r.create_datareader(topic_desc_r, dr_qos, null, 0);
    const dw = fx.pub_w.create_datawriter(fx.topic_w, dw_qos, null, 0);
    const dw_impl: *DataWriterImpl = @ptrCast(@alignCast(dw.ptr));

    try writeRaw(dw_impl, &PAYLOAD_A);
    fx.settle();

    // Confirm delivery genuinely happened -- if this were empty, a refusal
    // below wouldn't prove anything (could just be an empty queue).
    const sanity = zzdds.takeRaw(dr) orelse return error.TestUnexpectedResult;
    sanity.deinit();
    try writeRaw(dw_impl, &PAYLOAD_B); // leave one real, pending sample behind
    fx.settle();

    // Simulate a callback that's already "in flight" (acquired quiesce)
    // when teardown begins -- deinit() must not free the struct out from
    // under it.
    const dr_impl: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));
    try testing.expect(dr_impl.acquireQuiesce());

    // Deletes the reader from the application's point of view. Because our
    // simulated in-flight reference is still held, the actual free is
    // deferred, not run here -- this must not crash.
    try testing.expectEqual(DDS.RETCODE_OK, fx.sub_r.delete_datareader(dr));

    // The struct is still technically alive (our reference kept it so) and
    // PAYLOAD_B is still genuinely sitting in its pending queue, but
    // teardown has begun: zzdds.takeRaw must refuse it outright, not
    // blindly hand back data from a reader mid-teardown.
    try testing.expect(zzdds.takeRaw(dr) == null);

    // Release our simulated in-flight reference -- this is what actually
    // frees the struct now (mirrors a real callback finishing up after
    // delete_datareader() has already returned to the deleting thread).
    dr_impl.releaseQuiesce();
}

/// The last DCPSPublication or DCPSSubscription value `dr` holds (`T` its
/// type), owned, after taking them all; null with none.
fn lastBuiltin(comptime T: type, alloc: std.mem.Allocator, dr: *DataReaderImpl) !?T {
    var last: ?T = null;
    errdefer if (last) |*l| l.deinit(alloc);
    while (dr.takeRaw()) |sample| {
        defer alloc.free(sample.data);
        if (!sample.info.valid_data) continue;
        var cdr = try zzdds.zidl_cdr.CdrReader.init(sample.data);
        var v: T = .{};
        errdefer v.deinit(alloc);
        try T.deserializeInto(&v, &cdr, alloc);
        if (last) |*l| l.deinit(alloc);
        last = v;
    }
    return last;
}

fn names(seq: DDS.StringSeq) []const [*:0]const u8 {
    return if (seq._buffer) |b| b[0..seq._length] else &.{};
}

fn ids(seq: DDS.DataRepresentationIdSeq) []const i16 {
    return if (seq._buffer) |b| b[0..seq._length] else &.{};
}

fn expectPublication(v: *const DDS.PublicationBuiltinTopicData) !void {
    try testing.expectEqualStrings("IPTopic", v.topic_name);
    try testing.expectEqualStrings("IPType", v.type_name);
    try testing.expect(!std.meta.eql(v.participant_key, DDS.BuiltinTopicKey_t{}));
    try testing.expect(!std.meta.eql(v.participant_key, v.key));
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, v.reliability.kind);
    try testing.expectEqual(DDS.Duration_t{ .sec = 0, .nanosec = 250_000_000 }, v.reliability.max_blocking_time);
    try testing.expectEqual(DDS.Duration_t{ .sec = 5, .nanosec = 0 }, v.deadline.period);
    try testing.expectEqual(DDS.Duration_t{ .sec = 1, .nanosec = 0 }, v.latency_budget.duration);
    try testing.expectEqual(DDS.Duration_t{ .sec = 3, .nanosec = 0 }, v.liveliness.lease_duration);
    try testing.expectEqual(DDS.Duration_t{ .sec = 7, .nanosec = 0 }, v.lifespan.duration);
    try testing.expectEqual(DDS.OwnershipQosPolicyKind.EXCLUSIVE_OWNERSHIP_QOS, v.ownership.kind);
    try testing.expectEqual(@as(i32, 9), v.ownership_strength.value);
    try testing.expectEqual(DDS.DestinationOrderQosPolicyKind.BY_SOURCE_TIMESTAMP_DESTINATIONORDER_QOS, v.destination_order.kind);
    try testing.expectEqual(DDS.Duration_t{ .sec = 2, .nanosec = 0 }, v.durability_service.service_cleanup_delay);
    try testing.expectEqual(@as(i32, 4), v.durability_service.history_depth);
    try testing.expectEqual(@as(i32, 40), v.durability_service.max_samples);
    try testing.expectEqual(@as(i32, 2), v.durability_service.max_instances);
    try testing.expectEqual(@as(i32, 20), v.durability_service.max_samples_per_instance);
    try testing.expectEqual(@as(usize, 1), names(v.partition.name).len);
    try testing.expectEqualStrings("part-a", std.mem.span(names(v.partition.name)[0]));
    if (comptime @hasField(DDS.PublicationBuiltinTopicData, "representation")) {
        // A default writer offers XCDR1 alone.
        try testing.expectEqualSlices(i16, &.{DDS.XCDR_DATA_REPRESENTATION}, ids(v.representation.value));
    }
}

fn expectSubscription(v: *const DDS.SubscriptionBuiltinTopicData) !void {
    try testing.expectEqualStrings("IPTopic", v.topic_name);
    try testing.expectEqualStrings("IPType", v.type_name);
    try testing.expect(!std.meta.eql(v.participant_key, DDS.BuiltinTopicKey_t{}));
    try testing.expect(!std.meta.eql(v.participant_key, v.key));
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, v.reliability.kind);
    try testing.expectEqual(DDS.Duration_t{ .sec = 10, .nanosec = 0 }, v.deadline.period);
    try testing.expectEqual(DDS.Duration_t{ .sec = 2, .nanosec = 0 }, v.latency_budget.duration);
    try testing.expectEqual(DDS.Duration_t{ .sec = 4, .nanosec = 0 }, v.liveliness.lease_duration);
    try testing.expectEqual(DDS.OwnershipQosPolicyKind.EXCLUSIVE_OWNERSHIP_QOS, v.ownership.kind);
    try testing.expectEqual(DDS.Duration_t{ .sec = 0, .nanosec = 500_000_000 }, v.time_based_filter.minimum_separation);
    try testing.expectEqual(@as(usize, 1), names(v.partition.name).len);
    try testing.expectEqualStrings("part-a", std.mem.span(names(v.partition.name)[0]));
    if (comptime @hasField(DDS.SubscriptionBuiltinTopicData, "representation")) {
        // A default reader accepts XCDR2, then XCDR1.
        try testing.expectEqualSlices(i16, &.{ DDS.XCDR2_DATA_REPRESENTATION, DDS.XCDR_DATA_REPRESENTATION }, ids(v.representation.value));
        const tc = v.type_consistency;
        try testing.expectEqual(DDS.TypeConsistencyKind.ALLOW_TYPE_COERCION, tc.kind);
        try testing.expect(tc.ignore_sequence_bounds and tc.ignore_string_bounds);
        try testing.expect(tc.ignore_member_names and tc.prevent_type_widening);
        try testing.expect(!tc.force_type_validation);
    }
}

test "intraprocess: DCPSPublication, DCPSSubscription and get_matched_*_data carry each endpoint's policies" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "IPTopic", "IPType");
    defer fx.deinit();
    const ParticipantImpl = zzdds.dcps.DomainParticipantImpl;
    const pub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_r.ptr))).builtin_sub.?.pub_dr;
    const sub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_w.ptr))).builtin_sub.?.sub_dr;

    var part = [_][*:0]const u8{"part-a"};
    const partition: DDS.PartitionQosPolicy = .{ .name = .{ ._maximum = 1, ._length = 1, ._buffer = &part, ._release = false } };
    try testing.expectEqual(DDS.RETCODE_OK, fx.pub_w.set_qos(.{ .partition = partition }));
    try testing.expectEqual(DDS.RETCODE_OK, fx.sub_r.set_qos(.{ .partition = partition }));

    var wq = DDS.DataWriterQos{};
    wq.reliability = .{ .kind = .RELIABLE_RELIABILITY_QOS, .max_blocking_time = .{ .sec = 0, .nanosec = 250_000_000 } };
    wq.deadline.period = .{ .sec = 5, .nanosec = 0 };
    wq.latency_budget.duration = .{ .sec = 1, .nanosec = 0 };
    wq.liveliness.lease_duration = .{ .sec = 3, .nanosec = 0 };
    wq.lifespan.duration = .{ .sec = 7, .nanosec = 0 };
    wq.ownership.kind = .EXCLUSIVE_OWNERSHIP_QOS;
    wq.ownership_strength.value = 9;
    wq.destination_order.kind = .BY_SOURCE_TIMESTAMP_DESTINATIONORDER_QOS;
    wq.durability_service = .{
        .service_cleanup_delay = .{ .sec = 2, .nanosec = 0 },
        .history_kind = .KEEP_LAST_HISTORY_QOS,
        .history_depth = 4,
        .max_samples = 40,
        .max_instances = 2,
        .max_samples_per_instance = 20,
    };
    var rq = DDS.DataReaderQos{};
    rq.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    rq.deadline.period = .{ .sec = 10, .nanosec = 0 };
    rq.latency_budget.duration = .{ .sec = 2, .nanosec = 0 };
    rq.liveliness.lease_duration = .{ .sec = 4, .nanosec = 0 };
    rq.ownership.kind = .EXCLUSIVE_OWNERSHIP_QOS;
    rq.time_based_filter.minimum_separation = .{ .sec = 0, .nanosec = 500_000_000 };
    if (comptime @hasField(DDS.DataReaderQos, "type_consistency")) {
        rq.type_consistency.ignore_member_names = true;
        rq.type_consistency.prevent_type_widening = true;
    }
    const ep = fx.makeWriterReader(wq, rq);
    const dr = ep.dr.toDDSDataReader();
    const dw = ep.dw.toDDSDataWriter();

    var pubs = DDS.InstanceHandleSeq{};
    defer if (pubs._release) {
        if (pubs._buffer) |b| alloc.free(b[0..pubs._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_matched_publications(dr.ptr, &pubs));
    try testing.expectEqual(@as(u32, 1), pubs._length);
    var pub_data: DDS.PublicationBuiltinTopicData = .{};
    defer pub_data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_matched_publication_data(dr.ptr, &pub_data, pubs._buffer.?[0]));
    try expectPublication(&pub_data);

    var subs = DDS.InstanceHandleSeq{};
    defer if (subs._release) {
        if (subs._buffer) |b| alloc.free(b[0..subs._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_matched_subscriptions(dw.ptr, &subs));
    try testing.expectEqual(@as(u32, 1), subs._length);
    var sub_data: DDS.SubscriptionBuiltinTopicData = .{};
    defer sub_data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_matched_subscription_data(dw.ptr, &sub_data, subs._buffer.?[0]));
    try expectSubscription(&sub_data);

    // The built-in topics have the same values.
    var seen_pub = (try lastBuiltin(DDS.PublicationBuiltinTopicData, alloc, pub_seen)) orelse return error.NoSample;
    defer seen_pub.deinit(alloc);
    try expectPublication(&seen_pub);
    try testing.expectEqual(pub_data.key, seen_pub.key);
    var seen_sub = (try lastBuiltin(DDS.SubscriptionBuiltinTopicData, alloc, sub_seen)) orelse return error.NoSample;
    defer seen_sub.deinit(alloc);
    try expectSubscription(&seen_sub);
    try testing.expectEqual(sub_data.key, seen_sub.key);
}

test "intraprocess: built-in data and get_matched_*_data carry the TypeInformation of each endpoint's type" {
    if (comptime !@hasField(DDS.PublicationBuiltinTopicData, "type_information")) return error.SkipZigTest;
    const alloc = testing.allocator;
    const xtypes = zzdds.xtypes;
    const minimal = xtypes.metadata.testHash(xtypes.wire.EK_MINIMAL, 3);
    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = minimal, .object = "topic type" },
    }, &.{.{ .key = xtypes.metadata.testHash(xtypes.wire.EK_COMPLETE, 3), .object = "complete" }});
    defer md.deinit(alloc);
    var fx = try Fixture.initTyped(alloc, "TITopic", "TIType", md.type_information, md.type_objects);
    defer fx.deinit();
    const ParticipantImpl = zzdds.dcps.DomainParticipantImpl;
    const reader_side = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_r.ptr))).builtin_sub.?;
    const sub_seen = @as(*ParticipantImpl, @ptrCast(@alignCast(fx.dp_w.ptr))).builtin_sub.?.sub_dr;

    const ep = fx.makeWriterReader(.{}, .{});
    const dr = ep.dr.toDDSDataReader();
    const dw = ep.dw.toDDSDataWriter();

    const Expect = struct {
        fn info(v: ?DDS.XTypes.TypeInformation, key: xtypes.TypeKey) !void {
            const ti = v orelse return error.NoTypeInformation;
            const id = ti.minimal.typeid_with_size.type_id;
            try testing.expectEqual(xtypes.wire.EK_MINIMAL, id._d);
            try testing.expectEqualSlices(u8, key.hash[1..], &id._u.equivalence_hash);
            try testing.expectEqual(xtypes.wire.EK_COMPLETE, ti.complete.typeid_with_size.type_id._d);
        }
    };

    var pubs = DDS.InstanceHandleSeq{};
    defer if (pubs._release) {
        if (pubs._buffer) |b| alloc.free(b[0..pubs._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_matched_publications(dr.ptr, &pubs));
    try testing.expectEqual(@as(u32, 1), pubs._length);
    var pub_data: DDS.PublicationBuiltinTopicData = .{};
    defer pub_data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_matched_publication_data(dr.ptr, &pub_data, pubs._buffer.?[0]));
    try Expect.info(pub_data.type_information, minimal);

    var subs = DDS.InstanceHandleSeq{};
    defer if (subs._release) {
        if (subs._buffer) |b| alloc.free(b[0..subs._length]);
    };
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_matched_subscriptions(dw.ptr, &subs));
    var sub_data: DDS.SubscriptionBuiltinTopicData = .{};
    defer sub_data.deinit(std.heap.c_allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_matched_subscription_data(dw.ptr, &sub_data, subs._buffer.?[0]));
    try Expect.info(sub_data.type_information, minimal);

    // The built-in topics: the remote endpoints', and the local Topic's.
    var seen_pub = (try lastBuiltin(DDS.PublicationBuiltinTopicData, alloc, reader_side.pub_dr)) orelse return error.NoSample;
    defer seen_pub.deinit(alloc);
    try Expect.info(seen_pub.type_information, minimal);
    var seen_sub = (try lastBuiltin(DDS.SubscriptionBuiltinTopicData, alloc, sub_seen)) orelse return error.NoSample;
    defer seen_sub.deinit(alloc);
    try Expect.info(seen_sub.type_information, minimal);
    var seen_topic = (try lastBuiltin(DDS.TopicBuiltinTopicData, alloc, reader_side.topic_dr)) orelse return error.NoSample;
    defer seen_topic.deinit(alloc);
    try Expect.info(seen_topic.type_information, minimal);
}

test "intraprocess: an endpoint whose type has no XTypes metadata has no TypeInformation" {
    if (comptime !@hasField(DDS.PublicationBuiltinTopicData, "type_information")) return error.SkipZigTest;
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, "NoTITopic", "NoTIType");
    defer fx.deinit();
    const pub_seen = @as(*zzdds.dcps.DomainParticipantImpl, @ptrCast(@alignCast(fx.dp_r.ptr))).builtin_sub.?.pub_dr;
    _ = fx.makeWriterReader(.{}, .{});
    var seen_pub = (try lastBuiltin(DDS.PublicationBuiltinTopicData, alloc, pub_seen)) orelse return error.NoSample;
    defer seen_pub.deinit(alloc);
    try testing.expect(seen_pub.type_information == null);
}
