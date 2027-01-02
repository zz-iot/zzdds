//! A remote endpoint's match is installed only while the discovery
//! generation it was decided under is current
//! (docs/design/concurrency/architecture.md#remote-endpoint-match-and-loss):
//! a loss, or a newer announcement, that comes between deciding a match and
//! installing it wins.
//!
//! The participant decides matches under its lock and installs them after
//! releasing it, raising incompatible-QoS notifications in between. Each
//! test has an incompatible endpoint whose notification reports the loss
//! (or a newer announcement) in that window. Discovery events are fired directly (a
//! discovery plugin that only captures its callbacks), DATA is injected as
//! raw RTPS from a second MockTransport, on a ManualRuntime.

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const dcps = zzdds.dcps;
const iface = zzdds.discovery;
const mock_tr = zzdds.mock_transport;
const noop_security = zzdds.noop_security.noop_security_plugins;

const DomainParticipantFactoryImpl = dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = dcps.DomainParticipantImpl;
const DataReaderImpl = dcps.DataReaderImpl;
const DataWriterImpl = dcps.DataWriterImpl;
const TopicImpl = dcps.TopicImpl;

const Discovery = iface.Discovery;
const Guid = iface.Guid;
const GuidPrefix = zzdds.rtps.GuidPrefix;
const EntityIds = zzdds.rtps.EntityIds;
const Locator = mock_tr.Locator;
const MockNetwork = mock_tr.MockNetwork;
const MockTransport = mock_tr.MockTransport;

const testing = std.testing;

// ── Discovery that only captures its callbacks ────────────────────────────────

const CapturingDisc = struct {
    const vtable = Discovery.Vtable{
        .start = start,
        .stop = noop,
        .prepare_writer = noopAW,
        .announce_writer = noopGuid,
        .retract_writer = noopGuid,
        .prepare_reader = noopAR,
        .announce_reader = noopGuid,
        .retract_reader = noopGuid,
        .deinit = noop,
        .wlp_tick = noopWlpTick,
    };

    fn start(_: *anyopaque, _: *const iface.ParticipantAnnouncement, _: *const iface.Callbacks) anyerror!void {}
    fn noop(_: *anyopaque) void {}
    fn noopAW(_: *anyopaque, _: *const iface.WriterAnnouncement) anyerror!void {}
    fn noopAR(_: *anyopaque, _: *const iface.ReaderAnnouncement) anyerror!void {}
    fn noopGuid(_: *anyopaque, _: Guid) void {}
    fn noopWlpTick(_: *anyopaque, _: i64, _: iface.WlpTickInfo) void {}

    var sentinel: u8 = 0;
    fn discovery() Discovery {
        return .{ .ctx = &sentinel, .vtable = &vtable };
    }
};

// ── Raw RTPS ──────────────────────────────────────────────────────────────────

const PAYLOAD = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD, 0xBE, 0xEF };

fn rtpsData(buf: *std.ArrayListUnmanaged(u8), src: GuidPrefix, writer_eid: [4]u8, sn: u32) !void {
    const alloc = testing.allocator;
    try buf.appendSlice(alloc, "RTPS");
    try buf.appendSlice(alloc, &[_]u8{ 2, 3, 0x01, 0x10 });
    try buf.appendSlice(alloc, &src.bytes);
    // Little-endian, data present, to every reader.
    var smh = [_]u8{ 0x15, 0x05, 0, 0 };
    std.mem.writeInt(u16, smh[2..4], 20 + PAYLOAD.len, .little);
    try buf.appendSlice(alloc, &smh);
    try buf.appendSlice(alloc, &[_]u8{ 0, 0, 0x10, 0 });
    try buf.appendSlice(alloc, &[_]u8{ 0, 0, 0, 0 });
    try buf.appendSlice(alloc, &writer_eid);
    var sn_bytes: [8]u8 = undefined;
    std.mem.writeInt(i32, sn_bytes[0..4], 0, .little);
    std.mem.writeInt(u32, sn_bytes[4..8], sn, .little);
    try buf.appendSlice(alloc, &sn_bytes);
    try buf.appendSlice(alloc, &PAYLOAD);
}

// ── Harness ───────────────────────────────────────────────────────────────────

const TOPIC = "Matched";

/// Announced QoS: wire reliability kind 2 is RELIABLE, 1 BEST_EFFORT;
/// ownership kind 1 is EXCLUSIVE.
const Remote = struct {
    reliability: u32 = 2,
    ownership_kind: u32 = 0,
    ownership_strength: ?i32 = null,
    /// Finite liveliness lease, in seconds; null for infinite.
    lease_s: ?i32 = null,
    /// Offered (writer) or requested (reader) DEADLINE period, in seconds;
    /// null for infinite.
    deadline_s: ?i32 = null,
    partitions: []const []const u8 = &.{},
    /// Its DATA_REPRESENTATION list; null for what a zzdds endpoint of the
    /// default representation announces.
    representation: ?[]const i16 = null,
    topic: []const u8 = TOPIC,
};

fn reprSeq(comptime T: type, ids: []const i16) T {
    return .{ ._maximum = @intCast(ids.len), ._length = @intCast(ids.len), ._buffer = if (ids.len > 0) @constCast(ids.ptr) else null, ._release = false };
}

const Harness = struct {
    mr: *ManualRuntime,
    net: *MockNetwork,
    transport: *MockTransport,
    injector: *MockTransport,
    factory: *DomainParticipantFactoryImpl,
    dp: DDS.DomainParticipant,
    dp_impl: *DomainParticipantImpl,
    sub: DDS.Subscriber,
    pub_: DDS.Publisher,
    topic: DDS.Topic,

    fn init(h: *Harness) !void {
        const alloc = testing.allocator;
        h.mr = try std.heap.page_allocator.create(ManualRuntime);
        errdefer std.heap.page_allocator.destroy(h.mr);
        h.mr.init();
        errdefer h.mr.deinit();
        h.net = try MockNetwork.init(alloc);
        errdefer h.net.deinit();
        h.transport = try MockTransport.init(alloc, h.net, &.{Locator.udp4(.{ 127, 0, 0, 1 }, 7410)});
        errdefer h.transport.deinit();
        h.injector = try MockTransport.init(alloc, h.net, &.{Locator.udp4(.{ 127, 0, 0, 2 }, 7410)});
        errdefer h.injector.deinit();
        const config = zzdds.config.Config{};
        h.factory = try DomainParticipantFactoryImpl.init(alloc, h.transport.transport(), CapturingDisc.discovery(), noop_security, .spec_random, config);
        errdefer h.factory.deinit();
        h.dp = h.factory.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        h.dp_impl = @ptrCast(@alignCast(h.dp.ptr));
        h.sub = h.dp.create_subscriber(.{}, null, 0);
        h.pub_ = h.dp.create_publisher(.{}, null, 0);
        h.topic = h.dp.create_topic(TOPIC, "T", .{}, null, 0);
    }

    fn deinit(h: *Harness) void {
        _ = h.dp.vtable.delete_contained_entities(h.dp.ptr);
        _ = h.factory.toDDSFactory().delete_participant(h.dp);
        h.mr.settle();
        h.factory.deinit();
        h.injector.deinit();
        h.transport.deinit();
        h.net.deinit();
        h.mr.deinit();
        std.heap.page_allocator.destroy(h.mr);
    }

    /// Runs what was queued so far (a no-op on the default build).
    fn settle(h: *Harness) void {
        h.mr.settle();
    }

    fn reader(h: *Harness, qos: DDS.DataReaderQos, listener: ?DDS.DataReaderListener) *DataReaderImpl {
        return h.readerMask(qos, listener, if (listener != null) DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS else 0);
    }

    fn readerMask(h: *Harness, qos: DDS.DataReaderQos, listener: ?DDS.DataReaderListener, mask: DDS.StatusMask) *DataReaderImpl {
        const desc = @as(*TopicImpl, @ptrCast(@alignCast(h.topic.ptr))).toTopicDescription();
        const dr = h.sub.create_datareader(desc, qos, listener, mask);
        return @ptrCast(@alignCast(dr.ptr));
    }

    fn writer(h: *Harness, qos: DDS.DataWriterQos, listener: ?DDS.DataWriterListener) *DataWriterImpl {
        const mask: DDS.StatusMask = if (listener != null) DDS.OFFERED_INCOMPATIBLE_QOS_STATUS else 0;
        const dw = h.pub_.create_datawriter(h.topic, qos, listener, mask);
        return @ptrCast(@alignCast(dw.ptr));
    }

    fn announceWriter(h: *Harness, guid: Guid, remote: Remote) void {
        var q = iface.DiscoveredWriterData{
            .reliability = .{ .kind = remote.reliability, .max_blocking_time = .{} },
            .history = .{ .kind = 0, .depth = 1 },
            .ownershipKind = remote.ownership_kind,
            .ownershipStrength = remote.ownership_strength,
            .liveliness = if (remote.lease_s) |l| .{ .kind = 0, .lease_duration = .{ .seconds = l, .fraction = 0 } } else null,
            .deadline = if (remote.deadline_s) |d| .{ .seconds = d, .fraction = 0 } else null,
            // As a writer of the default representation announces.
            .dataRepresentation = reprSeq(@FieldType(iface.DiscoveredWriterData, "dataRepresentation"), remote.representation orelse &.{0}),
        };
        const data = iface.WriterData{
            .guid = guid,
            .participant_guid = .{ .prefix = guid.prefix, .entity_id = EntityIds.participant },
            .topic_name = TOPIC,
            .type_name = "T",
            .qos = &q,
            .partition_names = remote.partitions,
            .unicast_locators = &.{},
            .multicast_locators = &.{},
            .type_object = &.{},
        };
        h.dp_impl.disc_callbacks.on_writer_discovered(h.dp_impl.disc_callbacks.ctx, &data);
    }

    fn announceReader(h: *Harness, guid: Guid) void {
        h.announceReaderWith(guid, .{});
    }

    /// Of `remote`, only `deadline_s`, `partitions` and `representation` are
    /// announced.
    fn announceReaderWith(h: *Harness, guid: Guid, remote: Remote) void {
        var q = iface.DiscoveredReaderData{
            .reliability = .{ .kind = 2, .max_blocking_time = .{} },
            .deadline = if (remote.deadline_s) |d| .{ .seconds = d, .fraction = 0 } else null,
            // As a reader of the default representation announces.
            .dataRepresentation = reprSeq(@FieldType(iface.DiscoveredReaderData, "dataRepresentation"), remote.representation orelse &.{ 2, 0 }),
        };
        const data = iface.ReaderData{
            .guid = guid,
            .participant_guid = .{ .prefix = guid.prefix, .entity_id = EntityIds.participant },
            .topic_name = remote.topic,
            .type_name = "T",
            .qos = &q,
            .partition_names = remote.partitions,
            .unicast_locators = &.{},
            .multicast_locators = &.{},
        };
        h.dp_impl.disc_callbacks.on_reader_discovered(h.dp_impl.disc_callbacks.ctx, &data);
    }

    fn loseWriter(h: *Harness, guid: Guid) void {
        h.dp_impl.disc_callbacks.on_writer_lost(h.dp_impl.disc_callbacks.ctx, guid);
    }

    fn loseReader(h: *Harness, guid: Guid) void {
        h.dp_impl.disc_callbacks.on_reader_lost(h.dp_impl.disc_callbacks.ctx, guid);
    }

    fn loseParticipant(h: *Harness, prefix: GuidPrefix) void {
        h.dp_impl.disc_callbacks.on_participant_lost(h.dp_impl.disc_callbacks.ctx, .{ .prefix = prefix, .entity_id = EntityIds.participant });
    }

    fn inject(h: *Harness, writer_guid: Guid, sn: u32) !void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(testing.allocator);
        const eid = writer_guid.entity_id.entity_key ++ [1]u8{writer_guid.entity_id.entity_kind};
        try rtpsData(&buf, writer_guid.prefix, eid, sn);
        try h.injector.transport().send(&Locator.udp4(.{ 127, 0, 0, 1 }, h.dp_impl.data_listen_port), buf.items);
        h.net.deliverAll();
        h.settle();
    }

    fn held(h: *Harness) usize {
        return h.dp_impl.unmatched.byteCount();
    }
};

fn endpointGuid(seed: u8, key: u8, kind: u8) Guid {
    return .{ .prefix = .{ .bytes = @as([12]u8, @splat(seed)) }, .entity_id = .{ .entity_key = .{ 0, 0, key }, .entity_kind = kind } };
}

const WRITER_KIND: u8 = 0x02;
const READER_KIND: u8 = 0x07;

fn delivered(r: *DataReaderImpl) usize {
    r.mu.lock();
    defer r.mu.unlock();
    return r.pending.items.len;
}

fn subMatched(r: *DataReaderImpl) DDS.SubscriptionMatchedStatus {
    var s: DDS.SubscriptionMatchedStatus = .{};
    const dr = r.toDDSDataReader();
    _ = dr.vtable.get_subscription_matched_status(dr.ptr, &s);
    return s;
}

fn requestedIncompatible(r: *DataReaderImpl) i32 {
    var s: DDS.RequestedIncompatibleQosStatus = .{};
    const dr = r.toDDSDataReader();
    _ = dr.vtable.get_requested_incompatible_qos_status(dr.ptr, &s);
    s.policies.deinit(testing.allocator);
    return s.total_count;
}

fn offeredIncompatible(w: *DataWriterImpl) i32 {
    var s: DDS.OfferedIncompatibleQosStatus = .{};
    const dw = w.toDDSDataWriter();
    _ = dw.vtable.get_offered_incompatible_qos_status(dw.ptr, &s);
    s.policies.deinit(testing.allocator);
    return s.total_count;
}

fn pubMatched(w: *DataWriterImpl) DDS.PublicationMatchedStatus {
    var s: DDS.PublicationMatchedStatus = .{};
    const dw = w.toDDSDataWriter();
    _ = dw.vtable.get_publication_matched_status(dw.ptr, &s);
    return s;
}

// ── An incompatible endpoint's listener, run between decision and install ────

/// Runs `then` once, from the first incompatible-QoS notification the
/// participant raises for the endpoint `reader` or `writer` creates. The
/// participant raises it as its listener would be: after deciding the
/// matches and before installing them. It wraps the notification rather
/// than using the listener, which the shared runtime raises later.
const Between = struct {
    h: *Harness,
    then: *const fn (*Between) void,
    guid: Guid = undefined,
    fired: bool = false,
    inner_ctx: *anyopaque = undefined,
    inner_fn: *const fn (*anyopaque, i32) void = undefined,

    const NotifyFn = *const fn (*anyopaque, i32) void;
    const RegisterFn = *const fn (*anyopaque, DDS.InstanceHandle_t, *anyopaque, NotifyFn) void;
    var current: *Between = undefined;
    var original: RegisterFn = undefined;

    fn reader(self: *Between, qos: DDS.DataReaderQos) *DataReaderImpl {
        const sub_impl: *dcps.SubscriberImpl = @ptrCast(@alignCast(self.h.sub.ptr));
        current = self;
        original = sub_impl.cbs.register_incompat_qos;
        sub_impl.cbs.register_incompat_qos = register;
        defer sub_impl.cbs.register_incompat_qos = original;
        return self.h.reader(qos, null);
    }

    fn writer(self: *Between, qos: DDS.DataWriterQos) *DataWriterImpl {
        const pub_impl: *dcps.PublisherImpl = @ptrCast(@alignCast(self.h.pub_.ptr));
        current = self;
        original = pub_impl.cbs.register_incompat_qos;
        pub_impl.cbs.register_incompat_qos = register;
        defer pub_impl.cbs.register_incompat_qos = original;
        return self.h.writer(qos, null);
    }

    fn register(ctx: *anyopaque, handle: DDS.InstanceHandle_t, notify_ctx: *anyopaque, notify_fn: NotifyFn) void {
        current.inner_ctx = notify_ctx;
        current.inner_fn = notify_fn;
        original(ctx, handle, current, notify);
    }

    fn notify(ctx: *anyopaque, policy_id: i32) void {
        const self: *Between = @ptrCast(@alignCast(ctx));
        self.inner_fn(self.inner_ctx, policy_id);
        if (self.fired) return;
        self.fired = true;
        self.then(self);
    }
};

/// Requests TRANSIENT_LOCAL durability, which an announced (VOLATILE)
/// writer does not offer.
fn incompatibleReaderQos() DDS.DataReaderQos {
    var qos = DDS.DataReaderQos{};
    qos.durability.kind = .TRANSIENT_LOCAL_DURABILITY_QOS;
    return qos;
}

/// Waits up to `max_ms` for `flag`, set by another thread that may instead
/// have to wait for this one: a bound, not a guess at how long it takes.
fn awaitFlag(flag: *const std.atomic.Value(bool), max_ms: u32) void {
    var waited_ms: u32 = 0;
    while (!flag.load(.acquire) and waited_ms < max_ms) : (waited_ms += 1) zzdds.util.time.sleepNs(std.time.ns_per_ms);
}

// ── Tests ─────────────────────────────────────────────────────────────────────

test "a writer lost before its match is installed is not matched, and is held for again" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const w = endpointGuid(0x61, 1, WRITER_KIND);
    var between = Between{ .h = &h, .guid = w, .then = struct {
        fn f(b: *Between) void {
            b.h.loseWriter(b.guid);
        }
    }.f };
    _ = between.reader(incompatibleReaderQos());
    const r = h.reader(.{}, null);

    h.announceWriter(w, .{});
    try testing.expect(between.fired);
    try testing.expectEqual(@as(usize, 0), r.proto_reader.matchedWriterCount());
    try testing.expectEqual(@as(i32, 0), subMatched(r).total_count);

    // Not settled: what it sends is held until it is matched again.
    try h.inject(w, 1);
    try testing.expectEqual(PAYLOAD.len, h.held());
    h.announceWriter(w, .{});
    try testing.expectEqual(@as(usize, 1), r.proto_reader.matchedWriterCount());
    try testing.expectEqual(@as(usize, 1), delivered(r));
    const s = subMatched(r);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.current_count);
}

test "an older announcement of a writer does not overwrite a newer one" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const w = endpointGuid(0x62, 1, WRITER_KIND);
    var between = Between{ .h = &h, .guid = w, .then = struct {
        fn f(b: *Between) void {
            b.h.announceWriter(b.guid, .{ .ownership_kind = 1, .ownership_strength = 9 });
        }
    }.f };
    _ = between.reader(incompatibleReaderQos());
    var qos = DDS.DataReaderQos{};
    qos.ownership.kind = .EXCLUSIVE_OWNERSHIP_QOS;
    const r = h.reader(qos, null);

    h.announceWriter(w, .{ .ownership_kind = 1, .ownership_strength = 5 });
    try testing.expect(between.fired);
    try testing.expectEqual(@as(usize, 1), r.proto_reader.matchedWriterCount());
    try testing.expectEqual(@as(i32, 1), subMatched(r).total_count);
    r.mu.lock();
    defer r.mu.unlock();
    try testing.expectEqual(@as(?i32, 9), r.writer_strengths.get(w));
}

test "a reader lost before its match is installed is not matched" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const rd = endpointGuid(0x63, 1, READER_KIND);
    var between = Between{ .h = &h, .guid = rd, .then = struct {
        fn f(b: *Between) void {
            b.h.loseReader(b.guid);
        }
    }.f };
    // Offers BEST_EFFORT to a reader that requests RELIABLE.
    var best_effort = DDS.DataWriterQos{};
    best_effort.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    _ = between.writer(best_effort);
    var reliable = DDS.DataWriterQos{};
    reliable.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const w = h.writer(reliable, null);

    h.announceReader(rd);
    try testing.expect(between.fired);
    try testing.expectEqual(@as(usize, 0), w.proto_writer.matchedReaderCount());
    try testing.expectEqual(@as(i32, 0), pubMatched(w).total_count);

    h.announceReader(rd);
    try testing.expectEqual(@as(usize, 1), w.proto_writer.matchedReaderCount());
    const s = pubMatched(w);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.current_count);
}

test "a reader created as its writers' participant is lost does not match them" {
    // A new reader matches writers discovered before it (its announcement's
    // own matches), after the participant releases its lock, as discovery's
    // matches are.
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const good = endpointGuid(0x64, 1, WRITER_KIND);
    const bad = endpointGuid(0x64, 2, WRITER_KIND);
    h.announceWriter(good, .{});
    // Offers BEST_EFFORT to the RELIABLE reader below.
    h.announceWriter(bad, .{ .reliability = 1 });
    var between = Between{ .h = &h, .guid = good, .then = struct {
        fn f(b: *Between) void {
            b.h.loseParticipant(b.guid.prefix);
        }
    }.f };
    var qos = DDS.DataReaderQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const r = between.reader(qos);
    try testing.expect(between.fired);
    try testing.expectEqual(@as(usize, 0), r.proto_reader.matchedWriterCount());
    try testing.expectEqual(@as(i32, 0), subMatched(r).total_count);
}

test "a writer lost after its match is installed is unmatched, with its state" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataReaderQos{};
    qos.ownership.kind = .EXCLUSIVE_OWNERSHIP_QOS;
    const r = h.reader(qos, null);
    const w = endpointGuid(0x65, 1, WRITER_KIND);

    h.announceWriter(w, .{ .ownership_kind = 1, .ownership_strength = 3 });
    try testing.expectEqual(@as(usize, 1), r.proto_reader.matchedWriterCount());
    h.loseWriter(w);
    try testing.expectEqual(@as(usize, 0), r.proto_reader.matchedWriterCount());
    const s = subMatched(r);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 0), s.current_count);
    r.mu.lock();
    defer r.mu.unlock();
    try testing.expectEqual(@as(?i32, null), r.writer_strengths.get(w));
}

test "a live writer's loss raises on_liveliness_changed" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const Seen = struct {
        calls: u32 = 0,
        last: DDS.LivelinessChangedStatus = .{},
        fn cb(_: *anyopaque, st: *const DDS.LivelinessChangedStatus, ld: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ld));
            self.calls += 1;
            self.last = st.*;
        }
    };
    var seen: Seen = .{};
    _ = h.readerMask(.{}, .{ .listener_data = &seen, .on_liveliness_changed = Seen.cb }, DDS.LIVELINESS_CHANGED_STATUS);
    const w = endpointGuid(0x66, 1, WRITER_KIND);

    h.announceWriter(w, .{ .lease_s = 10 });
    h.settle();
    try testing.expectEqual(@as(u32, 1), seen.calls);
    try testing.expectEqual(@as(i32, 1), seen.last.alive_count);

    h.loseWriter(w);
    h.settle();
    try testing.expectEqual(@as(u32, 2), seen.calls);
    try testing.expectEqual(@as(i32, 0), seen.last.alive_count);
    try testing.expectEqual(@as(i32, -1), seen.last.alive_count_change);
}

test "a reader discovered while its writer is being created is counted" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Discovery can match a writer from the moment the publisher registers
    // its matched notify, before create_datawriter returns: announce a
    // reader right then.
    const Window = struct {
        const Cbs = @FieldType(dcps.PublisherImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "register_matched_notify") = undefined;
        var reader_guid: Guid = undefined;

        fn registerMatchedNotify(
            ctx: *anyopaque,
            handle: DDS.InstanceHandle_t,
            notify_ctx: *anyopaque,
            notify_fn: *const fn (*anyopaque) void,
        ) void {
            original(ctx, handle, notify_ctx, notify_fn);
            harness.announceReader(reader_guid);
        }
    };
    const pub_impl: *dcps.PublisherImpl = @ptrCast(@alignCast(h.pub_.ptr));
    const rd = endpointGuid(0x67, 1, READER_KIND);
    Window.harness = &h;
    Window.original = pub_impl.cbs.register_matched_notify;
    Window.reader_guid = rd;
    pub_impl.cbs.register_matched_notify = Window.registerMatchedNotify;
    var reliable = DDS.DataWriterQos{};
    reliable.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const w = h.writer(reliable, null);
    pub_impl.cbs.register_matched_notify = Window.original;

    try testing.expectEqual(@as(usize, 1), w.proto_writer.matchedReaderCount());
    var s = pubMatched(w);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.current_count);

    h.loseReader(rd);
    s = pubMatched(w);
    try testing.expectEqual(@as(i32, 0), s.current_count);
}

// ── A refresh that no longer matches ──────────────────────────────────────────

test "a writer refreshed with a longer deadline than its reader requests is unmatched, and counted once as incompatible" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const r = h.reader(qos, null);
    const w = endpointGuid(0x70, 1, WRITER_KIND);

    h.announceWriter(w, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);
    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 0), subMatched(r).current_count);
    try testing.expectEqual(@as(usize, 0), r.proto_reader.matchedWriterCount());
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
    // Matching again, it is matched again.
    h.announceWriter(w, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
}

// REQUESTED/OFFERED_INCOMPATIBLE_QOS count incompatible remote endpoints
// discovered (DDS 1.4 §2.2.4.1), not their announcements: a known one counts
// again only when it becomes incompatible, or is discovered again after its
// loss.

test "a writer announced again, still incompatible, is not counted again" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const r = h.reader(qos, null);
    const w = endpointGuid(0x75, 1, WRITER_KIND);

    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
    h.announceWriter(w, .{ .deadline_s = 3 });
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
    try testing.expectEqual(@as(i32, 0), subMatched(r).current_count);
}

test "a writer already discovered when its reader is created is counted once" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const w = endpointGuid(0x76, 1, WRITER_KIND);
    h.announceWriter(w, .{ .deadline_s = 2 });

    // In-process discovery delivers the writer again once the reader exists.
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const r = h.reader(qos, null);
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
}

test "a writer discovered again after its loss is counted again" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const r = h.reader(qos, null);
    const w = endpointGuid(0x77, 1, WRITER_KIND);

    h.announceWriter(w, .{ .deadline_s = 2 });
    h.loseWriter(w);
    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 2), requestedIncompatible(r));
    h.loseParticipant(w.prefix);
    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 3), requestedIncompatible(r));
}

test "a reader announced again, still incompatible, is not counted again" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    const rd = endpointGuid(0x78, 1, READER_KIND);

    h.announceReaderWith(rd, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
    h.announceReaderWith(rd, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
    h.announceReaderWith(rd, .{ .deadline_s = 0 });
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);
}

test "a reader discovered again after its loss is counted again" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    const rd = endpointGuid(0x79, 1, READER_KIND);

    h.announceReaderWith(rd, .{ .deadline_s = 1 });
    h.loseReader(rd);
    h.announceReaderWith(rd, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 2), offeredIncompatible(w));
    h.loseParticipant(rd.prefix);
    h.announceReaderWith(rd, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 3), offeredIncompatible(w));
}

test "a writer refreshed into a partition its reader is not in is unmatched" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const r = h.reader(.{}, null);
    const w = endpointGuid(0x71, 1, WRITER_KIND);

    h.announceWriter(w, .{});
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);
    h.announceWriter(w, .{ .partitions = &.{"elsewhere"} });
    try testing.expectEqual(@as(i32, 0), subMatched(r).current_count);
    try testing.expectEqual(@as(usize, 0), r.proto_reader.matchedWriterCount());
    try testing.expectEqual(@as(i32, 0), requestedIncompatible(r));
}

test "a writer created after an incompatible reader was discovered counts it as incompatible" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const rd = endpointGuid(0x74, 1, READER_KIND);
    h.announceReaderWith(rd, .{ .deadline_s = 1 });

    // Its first announcement is the only check against that reader.
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);

    var s: DDS.OfferedIncompatibleQosStatus = .{};
    defer s.policies.deinit(testing.allocator);
    const dw = w.toDDSDataWriter();
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_offered_incompatible_qos_status(dw.ptr, &s));
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(DDS.DEADLINE_QOS_POLICY_ID, s.last_policy_id);
    try testing.expectEqualSlices(DDS.QosPolicyCount, &.{.{ .policy_id = DDS.DEADLINE_QOS_POLICY_ID, .count = 1 }}, s.policies._buffer.?[0..s.policies._length]);
}

test "an incompatible reader discovered between a writer's enabling and its announcement is counted once" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // create_datawriter prepares the writer twice: before enabling it, and
    // again after, just before announcing it. Announce the reader at the
    // second.
    const Window = struct {
        const Cbs = @FieldType(dcps.PublisherImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_writers") = undefined;
        var calls: u32 = 0;

        fn prepareWriters(ctx: *anyopaque, handles: []const DDS.InstanceHandle_t, publisher_handle: DDS.InstanceHandle_t, partition_names: []const []const u8, group_data: []const u8, presentation: DDS.PresentationQosPolicy) anyerror!void {
            try original(ctx, handles, publisher_handle, partition_names, group_data, presentation);
            calls += 1;
            if (calls == 2) harness.announceReaderWith(endpointGuid(0x75, 1, READER_KIND), .{ .deadline_s = 1 });
        }
    };
    const pub_impl: *dcps.PublisherImpl = @ptrCast(@alignCast(h.pub_.ptr));
    Window.harness = &h;
    Window.original = pub_impl.cbs.prepare_writers;
    pub_impl.cbs.prepare_writers = Window.prepareWriters;
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    pub_impl.cbs.prepare_writers = Window.original;

    try testing.expectEqual(@as(u32, 2), Window.calls);
    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
}

test "an incompatible writer discovered between a reader's enabling and its announcement is counted once" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // As for a writer: announce the writer at the reader's second preparing.
    const Window = struct {
        const Cbs = @FieldType(dcps.SubscriberImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_readers") = undefined;
        var calls: u32 = 0;

        fn prepareReaders(ctx: *anyopaque, handles: []const DDS.InstanceHandle_t, partition_names: []const []const u8, group_data: []const u8, presentation: DDS.PresentationQosPolicy) anyerror!void {
            try original(ctx, handles, partition_names, group_data, presentation);
            calls += 1;
            if (calls == 2) harness.announceWriter(endpointGuid(0x76, 1, WRITER_KIND), .{ .deadline_s = 2 });
        }
    };
    const sub_impl: *dcps.SubscriberImpl = @ptrCast(@alignCast(h.sub.ptr));
    Window.harness = &h;
    Window.original = sub_impl.cbs.prepare_readers;
    sub_impl.cbs.prepare_readers = Window.prepareReaders;
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const r = h.reader(qos, null);
    sub_impl.cbs.prepare_readers = Window.original;

    try testing.expectEqual(@as(u32, 2), Window.calls);
    try testing.expectEqual(@as(i32, 0), subMatched(r).current_count);
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
}

// set_qos prepares the endpoint's new QoS before announcing it. A remote
// announcement in between is checked against the new QoS, and removes the
// match the local announcement would have: it counts there.

test "a matched writer announced between its reader's QoS change and announcement is counted once" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const w = endpointGuid(0x7A, 1, WRITER_KIND);
    const Window = struct {
        const Cbs = @FieldType(dcps.SubscriberImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_reader_qos") = undefined;
        var writer: Guid = undefined;

        fn prepareReaderQos(ctx: *anyopaque, handle: DDS.InstanceHandle_t, qos: *const DDS.DataReaderQos) anyerror!void {
            try original(ctx, handle, qos);
            harness.announceWriter(writer, .{ .deadline_s = 3 });
        }
    };
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 5, .nanosec = 0 };
    const r = h.reader(qos, null);
    h.announceWriter(w, .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);

    const sub_impl: *dcps.SubscriberImpl = @ptrCast(@alignCast(h.sub.ptr));
    Window.harness = &h;
    Window.writer = w;
    Window.original = sub_impl.cbs.prepare_reader_qos;
    sub_impl.cbs.prepare_reader_qos = Window.prepareReaderQos;
    defer sub_impl.cbs.prepare_reader_qos = Window.original;
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const dr = r.toDDSDataReader();
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.set_qos(dr.ptr, &qos));

    try testing.expectEqual(@as(i32, 0), subMatched(r).current_count);
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
}

test "a matched reader announced unchanged between its writer's QoS change and announcement is counted once" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const rd = endpointGuid(0x7B, 1, READER_KIND);
    const Window = struct {
        const Cbs = @FieldType(dcps.PublisherImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_writer_qos") = undefined;
        var reader: Guid = undefined;

        fn prepareWriterQos(ctx: *anyopaque, handle: DDS.InstanceHandle_t, publisher_handle: DDS.InstanceHandle_t, qos: *const DDS.DataWriterQos) anyerror!void {
            try original(ctx, handle, publisher_handle, qos);
            harness.announceReaderWith(reader, .{ .deadline_s = 3 });
        }
    };
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    h.announceReaderWith(rd, .{ .deadline_s = 3 });
    try testing.expectEqual(@as(i32, 1), pubMatched(w).current_count);

    const pub_impl: *dcps.PublisherImpl = @ptrCast(@alignCast(h.pub_.ptr));
    Window.harness = &h;
    Window.reader = rd;
    Window.original = pub_impl.cbs.prepare_writer_qos;
    pub_impl.cbs.prepare_writer_qos = Window.prepareWriterQos;
    defer pub_impl.cbs.prepare_writer_qos = Window.original;
    qos.deadline.period = .{ .sec = 4, .nanosec = 0 };
    const dw = w.toDDSDataWriter();
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.set_qos(dw.ptr, &qos));

    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
}

// A local QoS change counts each remote endpoint it makes incompatible,
// matched or not: partitions decide matching, not compatibility.

test "a reader's QoS change counts a writer in another partition it makes incompatible" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 5, .nanosec = 0 };
    const r = h.reader(qos, null);
    h.announceWriter(endpointGuid(0x7C, 1, WRITER_KIND), .{ .deadline_s = 2, .partitions = &.{"elsewhere"} });
    try testing.expectEqual(@as(i32, 0), subMatched(r).current_count);
    try testing.expectEqual(@as(i32, 0), requestedIncompatible(r));

    const dr = r.toDDSDataReader();
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.set_qos(dr.ptr, &qos));
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
    // Still incompatible: not counted again.
    qos.deadline.period = .{ .sec = 0, .nanosec = 500_000_000 };
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.set_qos(dr.ptr, &qos));
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
}

test "a writer's QoS change counts a reader in another partition it makes incompatible" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    h.announceReaderWith(endpointGuid(0x7D, 1, READER_KIND), .{ .deadline_s = 3, .partitions = &.{"elsewhere"} });
    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);
    try testing.expectEqual(@as(i32, 0), offeredIncompatible(w));

    const dw = w.toDDSDataWriter();
    qos.deadline.period = .{ .sec = 4, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.set_qos(dw.ptr, &qos));
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
    qos.deadline.period = .{ .sec = 5, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.set_qos(dw.ptr, &qos));
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
}

test "a reader's QoS changes count a matched writer each time they make it incompatible" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 5, .nanosec = 0 };
    const r = h.reader(qos, null);
    h.announceWriter(endpointGuid(0x7E, 1, WRITER_KIND), .{ .deadline_s = 2 });
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);

    const dr = r.toDDSDataReader();
    const deadlines = [_]i32{ 1, 5, 1 };
    const matched = [_]i32{ 0, 1, 0 };
    const counted = [_]i32{ 1, 1, 2 };
    for (deadlines, matched, counted) |d, m, c| {
        qos.deadline.period = .{ .sec = d, .nanosec = 0 };
        try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.set_qos(dr.ptr, &qos));
        try testing.expectEqual(m, subMatched(r).current_count);
        try testing.expectEqual(c, requestedIncompatible(r));
    }
}

// The incompatibility a set_qos causes is raised as it is prepared, so its
// listener can run, and delete the endpoint, before set_qos returns.

/// Deletes its reader from on_requested_incompatible_qos.
const DeleteReaderOnIncompat = struct {
    sub: DDS.Subscriber,
    rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
    calls: u32 = 0,
    fn cb(self: *DeleteReaderOnIncompat, dr: DDS.DataReader, _: DDS.RequestedIncompatibleQosStatus) void {
        self.calls += 1;
        self.rc = self.sub.vtable.delete_datareader(self.sub.ptr, dr);
    }
};

/// Deletes its writer from on_offered_incompatible_qos.
const DeleteWriterOnIncompat = struct {
    pub_: DDS.Publisher,
    rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
    calls: u32 = 0,
    fn cb(self: *DeleteWriterOnIncompat, dw: DDS.DataWriter, _: DDS.OfferedIncompatibleQosStatus) void {
        self.calls += 1;
        self.rc = self.pub_.vtable.delete_datawriter(self.pub_.ptr, dw);
    }
};

test "a reader deleted by the incompatibility its set_qos causes is not used after it" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Runs the listeners queued while set_qos is paused after preparing.
    const Window = struct {
        const Cbs = @FieldType(dcps.SubscriberImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_reader_qos") = undefined;

        fn prepareReaderQos(ctx: *anyopaque, handle: DDS.InstanceHandle_t, qos: *const DDS.DataReaderQos) anyerror!void {
            try original(ctx, handle, qos);
            harness.settle();
        }
    };
    var del: DeleteReaderOnIncompat = .{ .sub = h.sub };
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 5, .nanosec = 0 };
    const r = h.reader(qos, DDS.dataReaderListener(&del, .{ .on_requested_incompatible_qos = DeleteReaderOnIncompat.cb }));
    h.announceWriter(endpointGuid(0x7F, 1, WRITER_KIND), .{ .deadline_s = 2 });
    h.settle();
    try testing.expectEqual(@as(u32, 0), del.calls);

    const sub_impl: *dcps.SubscriberImpl = @ptrCast(@alignCast(h.sub.ptr));
    Window.harness = &h;
    Window.original = sub_impl.cbs.prepare_reader_qos;
    sub_impl.cbs.prepare_reader_qos = Window.prepareReaderQos;
    defer sub_impl.cbs.prepare_reader_qos = Window.original;
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const dr = r.toDDSDataReader();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, dr.vtable.set_qos(dr.ptr, &qos));
    try testing.expectEqual(@as(u32, 1), del.calls);
    try testing.expectEqual(DDS.RETCODE_OK, del.rc);
}

test "a writer deleted by the incompatibility its set_qos causes is not used after it" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const Window = struct {
        const Cbs = @FieldType(dcps.PublisherImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_writer_qos") = undefined;

        fn prepareWriterQos(ctx: *anyopaque, handle: DDS.InstanceHandle_t, publisher_handle: DDS.InstanceHandle_t, qos: *const DDS.DataWriterQos) anyerror!void {
            try original(ctx, handle, publisher_handle, qos);
            harness.settle();
        }
    };
    var del: DeleteWriterOnIncompat = .{ .pub_ = h.pub_ };
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, DDS.dataWriterListener(&del, .{ .on_offered_incompatible_qos = DeleteWriterOnIncompat.cb }));
    h.announceReaderWith(endpointGuid(0x80, 1, READER_KIND), .{ .deadline_s = 3 });
    h.settle();
    try testing.expectEqual(@as(u32, 0), del.calls);

    const pub_impl: *dcps.PublisherImpl = @ptrCast(@alignCast(h.pub_.ptr));
    Window.harness = &h;
    Window.original = pub_impl.cbs.prepare_writer_qos;
    pub_impl.cbs.prepare_writer_qos = Window.prepareWriterQos;
    defer pub_impl.cbs.prepare_writer_qos = Window.original;
    qos.deadline.period = .{ .sec = 4, .nanosec = 0 };
    const dw = w.toDDSDataWriter();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, dw.vtable.set_qos(dw.ptr, &qos));
    try testing.expectEqual(@as(u32, 1), del.calls);
    try testing.expectEqual(DDS.RETCODE_OK, del.rc);
}

/// Changes its reader's DEADLINE from on_requested_incompatible_qos, as a
/// hosted worker would run it: on a thread of its own.
const ChangeReaderOnIncompat = struct {
    deadline_s: i32,
    rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
    done: std.atomic.Value(bool) = .init(false),
    fn cb(self: *ChangeReaderOnIncompat, dr: DDS.DataReader, _: DDS.RequestedIncompatibleQosStatus) void {
        var qos: DDS.DataReaderQos = undefined;
        _ = dr.vtable.get_qos(dr.ptr, &qos);
        defer qos.deinit(testing.allocator);
        qos.deadline.period = .{ .sec = self.deadline_s, .nanosec = 0 };
        self.rc = dr.vtable.set_qos(dr.ptr, &qos);
        self.done.store(true, .release);
    }
};

test "a reader's set_qos its own change's listener makes meanwhile takes effect after it" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Runs the listener on another thread while set_qos is paused after
    // preparing, and gives its set_qos time to finish there first; set_qos
    // must make it wait instead.
    const Window = struct {
        const Cbs = @FieldType(dcps.SubscriberImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_reader_qos") = undefined;
        var change: *ChangeReaderOnIncompat = undefined;
        var thread: ?std.Thread = null;

        fn prepareReaderQos(ctx: *anyopaque, handle: DDS.InstanceHandle_t, qos: *const DDS.DataReaderQos) anyerror!void {
            try original(ctx, handle, qos);
            if (thread != null) return;
            thread = try std.Thread.spawn(.{}, Harness.settle, .{harness});
            awaitFlag(&change.done, 200);
        }
    };
    var change: ChangeReaderOnIncompat = .{ .deadline_s = 3 };
    var qos = DDS.DataReaderQos{};
    qos.deadline.period = .{ .sec = 5, .nanosec = 0 };
    const r = h.reader(qos, DDS.dataReaderListener(&change, .{ .on_requested_incompatible_qos = ChangeReaderOnIncompat.cb }));
    h.announceWriter(endpointGuid(0x81, 1, WRITER_KIND), .{ .deadline_s = 2 });
    h.settle();
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);

    const sub_impl: *dcps.SubscriberImpl = @ptrCast(@alignCast(h.sub.ptr));
    Window.harness = &h;
    Window.change = &change;
    Window.original = sub_impl.cbs.prepare_reader_qos;
    sub_impl.cbs.prepare_reader_qos = Window.prepareReaderQos;
    defer sub_impl.cbs.prepare_reader_qos = Window.original;
    qos.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const dr = r.toDDSDataReader();
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.set_qos(dr.ptr, &qos));
    Window.thread.?.join();
    h.settle();

    // The listener's change (3) came last, and is both the reader's QoS
    // and what it matched with.
    try testing.expectEqual(DDS.RETCODE_OK, change.rc);
    var got: DDS.DataReaderQos = undefined;
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_qos(dr.ptr, &got));
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 3), got.deadline.period.sec);
    try testing.expectEqual(@as(i32, 1), subMatched(r).current_count);
    try testing.expectEqual(@as(i32, 1), requestedIncompatible(r));
}

/// As ChangeReaderOnIncompat, for a writer.
const ChangeWriterOnIncompat = struct {
    deadline_s: i32,
    rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
    done: std.atomic.Value(bool) = .init(false),
    fn cb(self: *ChangeWriterOnIncompat, dw: DDS.DataWriter, _: DDS.OfferedIncompatibleQosStatus) void {
        var qos: DDS.DataWriterQos = undefined;
        _ = dw.vtable.get_qos(dw.ptr, &qos);
        defer qos.deinit(testing.allocator);
        qos.deadline.period = .{ .sec = self.deadline_s, .nanosec = 0 };
        self.rc = dw.vtable.set_qos(dw.ptr, &qos);
        self.done.store(true, .release);
    }
};

test "a writer's set_qos its own change's listener makes meanwhile takes effect after it" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const Window = struct {
        const Cbs = @FieldType(dcps.PublisherImpl, "cbs");
        var harness: *Harness = undefined;
        var original: @FieldType(Cbs, "prepare_writer_qos") = undefined;
        var change: *ChangeWriterOnIncompat = undefined;
        var thread: ?std.Thread = null;

        fn prepareWriterQos(ctx: *anyopaque, handle: DDS.InstanceHandle_t, publisher_handle: DDS.InstanceHandle_t, qos: *const DDS.DataWriterQos) anyerror!void {
            try original(ctx, handle, publisher_handle, qos);
            if (thread != null) return;
            thread = try std.Thread.spawn(.{}, Harness.settle, .{harness});
            awaitFlag(&change.done, 200);
        }
    };
    var change: ChangeWriterOnIncompat = .{ .deadline_s = 2 };
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, DDS.dataWriterListener(&change, .{ .on_offered_incompatible_qos = ChangeWriterOnIncompat.cb }));
    h.announceReaderWith(endpointGuid(0x82, 1, READER_KIND), .{ .deadline_s = 3 });
    h.settle();
    try testing.expectEqual(@as(i32, 1), pubMatched(w).current_count);

    const pub_impl: *dcps.PublisherImpl = @ptrCast(@alignCast(h.pub_.ptr));
    Window.harness = &h;
    Window.change = &change;
    Window.original = pub_impl.cbs.prepare_writer_qos;
    pub_impl.cbs.prepare_writer_qos = Window.prepareWriterQos;
    defer pub_impl.cbs.prepare_writer_qos = Window.original;
    qos.deadline.period = .{ .sec = 4, .nanosec = 0 };
    const dw = w.toDDSDataWriter();
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.set_qos(dw.ptr, &qos));
    Window.thread.?.join();
    h.settle();

    try testing.expectEqual(DDS.RETCODE_OK, change.rc);
    var got: DDS.DataWriterQos = undefined;
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_qos(dw.ptr, &got));
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 2), got.deadline.period.sec);
    try testing.expectEqual(@as(i32, 1), pubMatched(w).current_count);
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
}

test "a reader refreshed with a shorter deadline than its writer offers is unmatched, and counted once as incompatible" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataWriterQos{};
    qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    qos.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const w = h.writer(qos, null);
    const rd = endpointGuid(0x72, 1, READER_KIND);

    h.announceReaderWith(rd, .{ .deadline_s = 3 });
    try testing.expectEqual(@as(i32, 1), pubMatched(w).current_count);
    h.announceReaderWith(rd, .{ .deadline_s = 1 });
    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);
    try testing.expectEqual(@as(usize, 0), w.proto_writer.matchedReaderCount());
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
}

test "a reader refreshed into a partition its writer is not in is unmatched" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var reliable = DDS.DataWriterQos{};
    reliable.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const w = h.writer(reliable, null);
    const rd = endpointGuid(0x73, 1, READER_KIND);

    h.announceReaderWith(rd, .{});
    try testing.expectEqual(@as(i32, 1), pubMatched(w).current_count);
    h.announceReaderWith(rd, .{ .partitions = &.{"elsewhere"} });
    try testing.expectEqual(@as(i32, 0), pubMatched(w).current_count);
    try testing.expectEqual(@as(usize, 0), w.proto_writer.matchedReaderCount());
    try testing.expectEqual(@as(i32, 0), offeredIncompatible(w));
}

// ── DATA_REPRESENTATION (DDS-XTypes 1.3 §7.6.3.1.1) ──────────────────────────

fn lastOfferedPolicy(w: *DataWriterImpl) DDS.QosPolicyId_t {
    var st: DDS.OfferedIncompatibleQosStatus = .{};
    const dw = w.toDDSDataWriter();
    _ = dw.vtable.get_offered_incompatible_qos_status(dw.ptr, &st);
    st.policies.deinit(testing.allocator);
    return st.last_policy_id;
}

test "get_data_representation is a writer's offer, and -1 for the nil writer" {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var qos = DDS.DataWriterQos{};
    var ids = [_]i16{ 2, 0 };
    qos.data_representation.value = .{ ._maximum = 2, ._length = 2, ._buffer = &ids, ._release = false };
    try testing.expectEqual(DDS.XCDR2_DATA_REPRESENTATION, h.writer(qos, null).toDDSDataWriter().get_data_representation());
    try testing.expectEqual(DDS.XCDR_DATA_REPRESENTATION, h.writer(.{}, null).toDDSDataWriter().get_data_representation());
    try testing.expectEqual(@as(i16, -1), dcps.nil_datawriter.get_data_representation());
}

test "a writer offers the first entry of its DATA_REPRESENTATION, XCDR without one, to readers whose lists contain it" {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var reliable = DDS.DataWriterQos{};
    reliable.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const w = h.writer(reliable, null);
    try testing.expect(!zzdds.writerUsesXcdr2(w.toDDSDataWriter()));

    // XCDR: the default reader's list contains it, as does an empty one.
    h.announceReaderWith(endpointGuid(0x81, 1, READER_KIND), .{});
    h.announceReaderWith(endpointGuid(0x81, 2, READER_KIND), .{ .representation = &.{} });
    try testing.expectEqual(@as(i32, 2), pubMatched(w).current_count);
    // A reader of XCDR2 alone does not accept it.
    h.announceReaderWith(endpointGuid(0x81, 3, READER_KIND), .{ .representation = &.{2} });
    try testing.expectEqual(@as(i32, 2), pubMatched(w).current_count);
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w));
    try testing.expectEqual(DDS.DATAREPRESENTATION_QOS_POLICY_ID, lastOfferedPolicy(w));

    // Only the first entry is offered.
    var xcdr2_first = reliable;
    var ids = [_]i16{ 2, 0 };
    xcdr2_first.data_representation.value = .{ ._maximum = 2, ._length = 2, ._buffer = &ids, ._release = false };
    const w2 = h.writer(xcdr2_first, null);
    try testing.expect(zzdds.writerUsesXcdr2(w2.toDDSDataWriter()));
    try testing.expectEqual(@as(i32, 2), pubMatched(w2).current_count);
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(w2));
    h.announceReaderWith(endpointGuid(0x81, 4, READER_KIND), .{ .representation = &.{0} });
    try testing.expectEqual(@as(i32, 2), pubMatched(w2).current_count);
    try testing.expectEqual(@as(i32, 3), pubMatched(w).current_count);

    // get_qos gives back what was set, not the offer.
    var got: DDS.DataWriterQos = .{};
    try testing.expectEqual(DDS.RETCODE_OK, w.toDDSDataWriter().get_qos(&got));
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), got.data_representation.value._length);
}

test "a reader without DATA_REPRESENTATION accepts XCDR and XCDR2; one with a list, only what it lists" {
    if (comptime !@hasField(DDS.DataReaderQos, "data_representation")) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var reliable = DDS.DataReaderQos{};
    reliable.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const r = h.reader(reliable, null);
    h.announceWriter(endpointGuid(0x82, 1, WRITER_KIND), .{});
    h.announceWriter(endpointGuid(0x82, 2, WRITER_KIND), .{ .representation = &.{2} });
    // Announcing none offers XCDR.
    h.announceWriter(endpointGuid(0x82, 3, WRITER_KIND), .{ .representation = &.{} });
    try testing.expectEqual(@as(i32, 3), subMatched(r).current_count);

    var xcdr2 = reliable;
    var ids = [_]i16{2};
    xcdr2.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &ids, ._release = false };
    const r2 = h.reader(xcdr2, null);
    try testing.expectEqual(@as(i32, 1), subMatched(r2).current_count);
    try testing.expectEqual(@as(i32, 2), requestedIncompatible(r2));
}

test "a writer without DATA_REPRESENTATION offers its Topic's first, and one zzdds cannot encode is not created" {
    if (comptime !@hasField(DDS.TopicQos, "data_representation")) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var topic_ids = [_]i16{ 2, 0 };
    var tq = DDS.TopicQos{};
    tq.data_representation.value = .{ ._maximum = 2, ._length = 2, ._buffer = &topic_ids, ._release = false };
    const topic = h.dp.create_topic("Represented", "T", tq, null, 0);
    try testing.expect(topic.ptr != dcps.nil_topic.ptr);

    var reliable = DDS.DataWriterQos{};
    reliable.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dw = h.pub_.create_datawriter(topic, reliable, null, 0);
    try testing.expect(zzdds.writerUsesXcdr2(dw));

    // It keeps that offer through a change of its QoS: a reader of XCDR
    // alone still does not accept it.
    var changed_dw = reliable;
    changed_dw.deadline.period = .{ .sec = 5, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, dw.set_qos(changed_dw));
    const dwi: *DataWriterImpl = @ptrCast(@alignCast(dw.ptr));
    h.announceReaderWith(endpointGuid(0x83, 1, READER_KIND), .{ .topic = "Represented", .representation = &.{0} });
    h.announceReaderWith(endpointGuid(0x83, 2, READER_KIND), .{ .topic = "Represented" });
    try testing.expectEqual(@as(i32, 1), pubMatched(dwi).current_count);
    try testing.expectEqual(@as(i32, 1), offeredIncompatible(dwi));
    var own_ids = [_]i16{0};
    var own = DDS.DataWriterQos{};
    own.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &own_ids, ._release = false };
    try testing.expect(!zzdds.writerUsesXcdr2(h.pub_.create_datawriter(topic, own, null, 0)));

    // XML: not created.
    var xml_ids = [_]i16{DDS.XML_DATA_REPRESENTATION};
    var xml = DDS.DataWriterQos{};
    xml.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &xml_ids, ._release = false };
    try testing.expectEqual(dcps.nil_datawriter.ptr, h.pub_.create_datawriter(topic, xml, null, 0).ptr);

    // An enabled Topic's DATA_REPRESENTATION cannot change.
    var changed = tq;
    changed.data_representation.value._length = 1;
    try testing.expectEqual(DDS.RETCODE_IMMUTABLE_POLICY, topic.set_qos(changed));
}

test "copy_from_topic_qos copies DATA_REPRESENTATION, replacing the list it had" {
    if (comptime !@hasField(DDS.TopicQos, "data_representation")) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var topic_ids = [_]i16{2};
    var tq = DDS.TopicQos{};
    tq.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &topic_ids, ._release = false };

    var wq: DDS.DataWriterQos = .{};
    var had = [_]i16{0};
    wq.data_representation.value = try (DDS.DataRepresentationIdSeq{ ._maximum = 1, ._length = 1, ._buffer = &had, ._release = false }).clone(testing.allocator);
    try testing.expectEqual(DDS.RETCODE_OK, h.pub_.copy_from_topic_qos(&wq, tq));
    defer wq.data_representation.value.deinit(testing.allocator);
    try testing.expectEqualSlices(i16, &.{2}, wq.data_representation.value._buffer.?[0..wq.data_representation.value._length]);

    var rq: DDS.DataReaderQos = .{};
    try testing.expectEqual(DDS.RETCODE_OK, h.sub.copy_from_topic_qos(&rq, tq));
    defer rq.data_representation.value.deinit(testing.allocator);
    try testing.expectEqualSlices(i16, &.{2}, rq.data_representation.value._buffer.?[0..rq.data_representation.value._length]);
}
