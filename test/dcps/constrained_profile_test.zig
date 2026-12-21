//! Platform abstraction and constrained/MCU profile verification tests
//! (docs/design/platform-abstraction.md):
//!   - MessageBuilder scratch and MAX_IOVECS overflow detection
//!   - RtpsTimestamp.fromTime(Time.invalid) and INFO_TS(I=1) no-RTC wire encoding
//!   - Best-effort StatefulReader ignores HEARTBEAT_FRAG (emits zero NACK_FRAG)
//!   - Unicast-only SPDP+SEDP (multicast_enabled = false on both peers) with
//!     zero multicast joins/binds, long topic/type names, and fragmented DATA_FRAG
//!   - Entity-count caps (max_matched_readers, max_matched_writers,
//!     max_remote_participants, max_remote_endpoints) and Config.constrainedDefaults().

const std = @import("std");
const testing = std.testing;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const manual_rt = @import("manual_runtime");

const msg_builder = zzdds.rtps.message.builder;
const msg_parser = zzdds.rtps.message.parser;
const submsg = zzdds.rtps.message.submessage;
const time_mod = zzdds.util.time;
const guid_mod = zzdds.rtps.guid;
const writer_sm = zzdds.rtps.writer_sm;
const reader_sm = zzdds.rtps.reader_sm;
const transport_if = zzdds.transport;
const config_mod = zzdds.config;

test "MessageBuilder detects scratch overflow and refuses to emit truncated iovecs" {
    var tiny_scratch: [48]u8 = undefined; // fits RTPS header (20 B) + 1 INFO_TS (12 B), not 3 INFO_DSTs
    const prefix = guid_mod.GuidPrefix{ .bytes = @splat(0x11) };
    var b = msg_builder.MessageBuilder.init(&tiny_scratch, prefix);
    try testing.expect(!b.hasOverflowed());

    b.addInfoDst(prefix);
    b.addInfoDst(prefix);
    try testing.expect(b.hasOverflowed());

    const before = msg_builder.overflow_count.load(.monotonic);
    try testing.expectError(error.MessageTooLarge, b.checkedIovecs());
    try testing.expectEqual(before + 1, msg_builder.overflow_count.load(.monotonic));
}

test "MessageBuilder detects MAX_IOVECS overflow" {
    var scratch: [msg_builder.SCRATCH_SIZE]u8 = undefined;
    const prefix = guid_mod.GuidPrefix{ .bytes = @splat(0x22) };
    var b = msg_builder.MessageBuilder.init(&scratch, prefix);
    const payload = "hello";
    // Add MAX_IOVECS data submessages with payload (slot 0 is scratch, so
    // MAX_IOVECS payloads exceeds the MAX_IOVECS array ceiling).
    var i: usize = 0;
    while (i < msg_builder.MAX_IOVECS) : (i += 1) {
        b.addData(.{
            .reader_entity_id = guid_mod.EntityIds.unknown,
            .writer_entity_id = guid_mod.EntityIds.unknown,
            .writer_sn = @intCast(i + 1),
        }, payload);
    }
    try testing.expect(b.hasOverflowed());
    try testing.expectError(error.MessageTooLarge, b.checkedIovecs());
}

test "RtpsTimestamp invalid round-trip and INFO_TS(I=1) wire encoding" {
    const inv_rtps = time_mod.RtpsTimestamp.fromTime(time_mod.Time.invalid);
    try testing.expect(inv_rtps.isInvalid());
    try testing.expect(inv_rtps.toTime().isInvalid());

    var scratch: [msg_builder.SCRATCH_SIZE]u8 = undefined;
    const prefix = guid_mod.GuidPrefix{ .bytes = @splat(0x33) };
    var b = msg_builder.MessageBuilder.init(&scratch, prefix);
    b.addInfoTs(inv_rtps);
    const payload = [_]u8{ 0x00, 0x07, 0x00, 0x00, 1, 2, 3, 4 };
    b.addData(.{
        .reader_entity_id = guid_mod.EntityIds.unknown,
        .writer_entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
        .writer_sn = 1,
    }, &payload);
    const ios = try b.checkedIovecs();

    // Flatten into contiguous wire bytes and parse back through RTPS parser.
    var wire: [256]u8 = undefined;
    var pos: usize = 0;
    for (ios) |iov| {
        @memcpy(wire[pos..][0..iov.len], iov.base[0..iov.len]);
        pos += iov.len;
    }

    var parsed = try msg_parser.MessageIterator.init(wire[0..pos]);
    var param_buf: [32]submsg.InlineQosParam = undefined;
    // First submessage must be INFO_TS with InvalidateFlag (I = 0x02) and octetsToNextHeader == 0.
    const first = (try parsed.next(&param_buf)) orelse return error.TestUnexpectedResult;
    switch (first) {
        .info_ts => |info| try testing.expect(info.timestamp == null),
        else => return error.TestUnexpectedResult,
    }
    const second = (try parsed.next(&param_buf)) orelse return error.TestUnexpectedResult;
    switch (second) {
        .data => |d| {
            try testing.expectEqual(@as(i64, 1), d.writer_sn);
            try testing.expectEqualSlices(u8, &payload, d.serialized_payload);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "BEST_EFFORT StatefulReader ignores HEARTBEAT_FRAG and emits zero NACK_FRAG" {
    const net = try zzdds.mock_transport.MockNetwork.init(testing.allocator);
    defer net.deinit();
    const mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7411)},
    );
    defer mock.deinit();
    const writer_mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7412)},
    );
    defer writer_mock.deinit();

    const reader_guid = guid_mod.Guid{
        .prefix = .{ .bytes = @splat(0x41) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 },
    };
    const writer_guid = guid_mod.Guid{
        .prefix = .{ .bytes = @splat(0x42) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
    };

    const r = try reader_sm.StatefulReader.init(testing.allocator, reader_guid, mock.transport(), false);
    defer r.deinit();
    const wp = try reader_sm.WriterProxy.init(
        testing.allocator,
        writer_guid,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7412)},
        &.{},
        false,
    );
    try r.addMatchedWriter(wp);

    // Deliver fragment 2 of 4 (leaving fragment 1 missing), then HEARTBEAT_FRAG.
    const frag_payload: [64]u8 = @splat(0xAB);
    try r.handleDataFrag(writer_guid, time_mod.RtpsTimestamp.invalid, .{
        .flags = submsg.FLAG_ENDIANNESS,
        .reader_entity_id = reader_guid.entity_id,
        .writer_entity_id = writer_guid.entity_id,
        .writer_sn = 1,
        .fragment_starting_num = 2,
        .fragments_in_submessage = 1,
        .fragment_size = 64,
        .data_size = 256,
        .inline_qos = null,
        .serialized_payload = &frag_payload,
    });
    r.handleHeartbeatFrag(writer_guid, 1, 4, 1);

    // Best-effort reader must emit zero NACK_FRAG datagrams.
    try testing.expectEqual(@as(usize, 0), writer_mock.queueLen());
}

test "Entity-count caps bound matched proxies and Config.constrainedDefaults sets MCU limits" {
    const cfg = config_mod.Config.constrainedDefaults();
    try testing.expectEqual(@as(u16, 1280), cfg.rtps.fragment_size);
    try testing.expectEqual(@as(u32, 8192), cfg.rtps.reassembly_max_bytes);
    try testing.expectEqual(@as(usize, 8192), cfg.rtps.unmatched_max_bytes);
    try testing.expectEqual(@as(usize, 12 * 1024), cfg.transport.ingress_byte_limit);
    try testing.expectEqual(@as(u32, 16), cfg.discovery.max_remote_participants);
    try testing.expectEqual(@as(u32, 32), cfg.discovery.max_remote_endpoints);
    try testing.expectEqual(@as(u32, 8), cfg.rtps.max_matched_readers);
    try testing.expectEqual(@as(u32, 8), cfg.rtps.max_matched_writers);

    const net = try zzdds.mock_transport.MockNetwork.init(testing.allocator);
    defer net.deinit();
    const mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7411)},
    );
    defer mock.deinit();

    const w_guid = guid_mod.Guid{
        .prefix = .{ .bytes = @splat(0x51) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
    };
    const w = try writer_sm.StatefulWriter.init(testing.allocator, w_guid, mock.transport(), .keep_last, 1, guid_mod.EntityIds.unknown, 1280, false);
    defer w.deinit();
    w.max_matched_readers = 1;

    const r1 = try writer_sm.ReaderProxy.init(
        testing.allocator,
        .{ .prefix = .{ .bytes = @splat(0x61) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 } },
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7411)},
        &.{},
        false,
        true,
    );
    try w.addMatchedReader(r1);

    var r2 = try writer_sm.ReaderProxy.init(
        testing.allocator,
        .{ .prefix = .{ .bytes = @splat(0x62) }, .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x07 } },
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7412)},
        &.{},
        false,
        true,
    );
    errdefer r2.deinit(testing.allocator);
    try testing.expectError(error.OutOfMemory, w.addMatchedReader(r2));
    r2.deinit(testing.allocator);
}

/// Wrapper transport counting multicast joins and multicast-port listens.
const SpyTransport = struct {
    inner: transport_if.Transport,
    mc_joins: u32 = 0,
    mc_port_listens: u32 = 0,
    mc_port: u16,

    const vtable: transport_if.Transport.Vtable = .{
        .capabilities = .{ .unicast = true, .multicast = true },
        .can_reach = canReach,
        .send = send,
        .send_gather = sendGather,
        .listen = listen,
        .join_multicast = joinMulticast,
        .leave_multicast = leaveMulticast,
        .unlisten = unlisten,
        .unicast_locators = unicastLocators,
        .set_locator_change_handler = setLocatorChangeHandler,
        .close = close,
    };

    fn transport(self: *SpyTransport) transport_if.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn cast(ctx: *anyopaque) *SpyTransport {
        return @ptrCast(@alignCast(ctx));
    }
    fn canReach(ctx: *anyopaque, loc: *const transport_if.Locator) bool {
        return cast(ctx).inner.canReach(loc);
    }
    fn send(ctx: *anyopaque, loc: *const transport_if.Locator, data: []const u8) anyerror!void {
        return cast(ctx).inner.send(loc, data);
    }
    fn sendGather(ctx: *anyopaque, loc: *const transport_if.Locator, iovecs: []const transport_if.IoVec) anyerror!transport_if.SendOutcome {
        return cast(ctx).inner.sendGather(loc, iovecs);
    }
    fn listen(ctx: *anyopaque, loc: *const transport_if.Locator, handler: transport_if.ReceiveHandler) anyerror!void {
        const self = cast(ctx);
        const port: u16 = switch (loc.*) {
            .udp_v4 => |u| u.port,
            .udp_v6 => |u| u.port,
            else => 0,
        };
        if (port == self.mc_port) self.mc_port_listens += 1;
        return self.inner.listen(loc, handler);
    }
    fn joinMulticast(ctx: *anyopaque, loc: *const transport_if.Locator) anyerror!void {
        const self = cast(ctx);
        self.mc_joins += 1;
        return self.inner.joinMulticast(loc);
    }
    fn leaveMulticast(ctx: *anyopaque, loc: *const transport_if.Locator) void {
        cast(ctx).inner.leaveMulticast(loc);
    }
    fn unlisten(ctx: *anyopaque, loc: *const transport_if.Locator, handler: transport_if.ReceiveHandler) void {
        cast(ctx).inner.unlisten(loc, handler);
    }
    fn unicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(transport_if.Locator), alloc: std.mem.Allocator) anyerror!void {
        return cast(ctx).inner.unicastLocators(out, alloc);
    }
    fn setLocatorChangeHandler(ctx: *anyopaque, handler: ?transport_if.LocatorChangeHandler) void {
        cast(ctx).inner.setLocatorChangeHandler(handler);
    }
    fn close(ctx: *anyopaque) void {
        cast(ctx).inner.close();
    }
};

test "unicast-only SPDP+SEDP (multicast_enabled = false on both peers) with long names and DATA_FRAG" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();

    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();

    var spy_a: SpyTransport = .{ .inner = mt_a.transport(), .mc_port = 7400 };
    var spy_b: SpyTransport = .{ .inner = mt_b.transport(), .mc_port = 7400 };

    const disc_a = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, spy_a.transport(), 0, 500);
    defer disc_a.deinit();
    const disc_b = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, spy_b.transport(), 0, 500);
    defer disc_b.deinit();

    // Learn each memory transport's assigned fake IPv4 so we can seed initial_peers.
    var locs_a: std.ArrayListUnmanaged(transport_if.Locator) = .empty;
    defer locs_a.deinit(testing.allocator);
    try spy_a.transport().unicastLocators(&locs_a, testing.allocator);
    var locs_b: std.ArrayListUnmanaged(transport_if.Locator) = .empty;
    defer locs_b.deinit(testing.allocator);
    try spy_b.transport().unicastLocators(&locs_b, testing.allocator);

    var peer_b_buf: [32]u8 = undefined;
    const u_b = locs_b.items[0].udp_v4;
    const peer_b_str = try std.fmt.bufPrint(&peer_b_buf, "{d}.{d}.{d}.{d}:{d}", .{ u_b.addr[0], u_b.addr[1], u_b.addr[2], u_b.addr[3], u_b.port });

    var cfg_a = config_mod.Config.constrainedDefaults();
    cfg_a.discovery.multicast_enabled = false;
    cfg_a.discovery.initial_peers = &.{peer_b_str};
    cfg_a.rtps.fragment_size = 1280;
    cfg_a.rtps.reassembly_max_bytes = 64 * 1024;
    cfg_a.transport.ingress_byte_limit = 64 * 1024;

    var cfg_b = config_mod.Config.constrainedDefaults();
    cfg_b.discovery.multicast_enabled = false;
    cfg_b.rtps.fragment_size = 1280;
    cfg_b.rtps.reassembly_max_bytes = 64 * 1024;
    cfg_b.transport.ingress_byte_limit = 64 * 1024;

    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        spy_a.transport(),
        disc_a.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_a,
    );
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        spy_b.transport(),
        disc_b.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_b,
    );
    defer fac_b.deinit();

    const dp_a = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_a, null) orelse return error.TestUnexpectedResult;
    const dp_b = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_b, null) orelse return error.TestUnexpectedResult;

    // Neither participant may bind the multicast port or call joinMulticast.
    try testing.expectEqual(@as(u32, 0), spy_a.mc_joins);
    try testing.expectEqual(@as(u32, 0), spy_b.mc_joins);
    try testing.expectEqual(@as(u32, 0), spy_a.mc_port_listens);
    try testing.expectEqual(@as(u32, 0), spy_b.mc_port_listens);

    const long_topic = "zzdds_constrained_camera_demo/pico2w/arducam_mega_b0400/primary_jpeg_frame_stream";
    const long_type = "zzdds_demo::embedded::camera::ArducamMegaHighResolutionJpegCameraFrameSample";

    const topic_a = dp_a.toDDSParticipant().create_topic(long_topic, long_type, .{}, null, 0);
    const topic_b = dp_b.toDDSParticipant().create_topic(long_topic, long_type, .{}, null, 0);
    const pub_a = dp_a.toDDSParticipant().create_publisher(.{}, null, 0);
    const sub_b = dp_b.toDDSParticipant().create_subscriber(.{}, null, 0);

    var w_qos = DDS.DataWriterQos{};
    w_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    w_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    w_qos.history.depth = 1;
    var r_qos = DDS.DataReaderQos{};
    r_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    r_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    r_qos.history.depth = 1;

    const desc_b = @as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription();
    const writer_h = pub_a.create_datawriter(topic_a, w_qos, null, 0);
    const reader_h = sub_b.create_datareader(desc_b, r_qos, null, 0);

    // Advance manual clock to let unicast SPDP + SEDP complete matching.
    var matched = false;
    var step: usize = 0;
    while (step < 40) : (step += 1) {
        mrt.advance(100 * std.time.ns_per_ms);
        var status: DDS.PublicationMatchedStatus = .{};
        _ = writer_h.get_publication_matched_status(&status);
        if (status.current_count == 1) {
            matched = true;
            break;
        }
    }
    try testing.expect(matched);

    // Send a 10 KiB payload (> 1280 B fragment_size -> 9 DATA_FRAG fragments).
    const payload = try testing.allocator.alloc(u8, 10 * 1024);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*byte, idx| byte.* = @truncate((idx * 37) ^ 0x5A);

    const overflows_before = msg_builder.overflow_count.load(.monotonic);
    // Write with Time.invalid to verify INFO_TS(I=1) + DATA_FRAG end-to-end interop.
    try zzdds.writeRawWithTimestamp(writer_h, .alive, @splat(0), payload, .{
        .sec = time_mod.Time.invalid.sec,
        .nanosec = time_mod.Time.invalid.nanosec,
    });

    var received: ?zzdds.OwnedRawSample = null;
    step = 0;
    while (step < 40) : (step += 1) {
        mrt.advance(50 * std.time.ns_per_ms);
        if (zzdds.takeRaw(reader_h)) |taken| {
            received = taken;
            break;
        }
    }
    try testing.expect(received != null);
    defer received.?.deinit();
    try testing.expectEqualSlices(u8, payload, received.?.data);
    try testing.expectEqual(time_mod.Time.invalid.sec, received.?.info.source_timestamp.sec);
    try testing.expectEqual(time_mod.Time.invalid.nanosec, received.?.info.source_timestamp.nanosec);
    try testing.expectEqual(overflows_before, msg_builder.overflow_count.load(.monotonic));
    // Verify discovery.ingress_pending_limit was plumbed into SpdpSedpDiscovery.
    try testing.expectEqual(@as(u32, 32), disc_a.ingress_limit);
    try testing.expectEqual(@as(u32, 32), disc_b.ingress_limit);
}

test "builtin endpoints fragment at the configured fragment size; a fragmented announcement is still discovered, and a deletion still removes" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();
    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();
    const disc_a = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_a.transport(), 0, 500);
    defer disc_a.deinit();
    const disc_b = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_b.transport(), 0, 500);
    defer disc_b.deinit();

    // Every SEDP announcement is larger than a fragment, and so is a
    // deletion's key-only one.
    var cfg = config_mod.Config{};
    cfg.rtps.fragment_size = 16;
    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_a.transport(), disc_a.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg);
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_b.transport(), disc_b.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg);
    defer fac_b.deinit();
    const dp_a = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null) orelse return error.TestUnexpectedResult;
    const dp_b = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null) orelse return error.TestUnexpectedResult;

    for ([_]*zzdds.combined_discovery.SpdpSedpDiscovery{ disc_a, disc_b }) |d| {
        try testing.expectEqual(@as(u16, 16), d.sedp.pub_writer.?.frag_size);
        try testing.expectEqual(@as(u16, 16), d.sedp.sub_writer.?.frag_size);
        try testing.expectEqual(@as(u16, 16), d.wlp.pair.writer.?.frag_size);
        if (d.type_lookup.requests.writer) |w| try testing.expectEqual(@as(u16, 16), w.frag_size);
        if (d.type_lookup.replies.writer) |w| try testing.expectEqual(@as(u16, 16), w.frag_size);
    }

    const topic_a = dp_a.toDDSParticipant().create_topic("FragmentedAnnouncementTopic", "FragmentedAnnouncementType", .{}, null, 0);
    const topic_b = dp_b.toDDSParticipant().create_topic("FragmentedAnnouncementTopic", "FragmentedAnnouncementType", .{}, null, 0);
    const pub_a = dp_a.toDDSParticipant().create_publisher(.{}, null, 0);
    const writer_h = pub_a.create_datawriter(topic_a, .{}, null, 0);
    const desc_b = @as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription();
    const reader_h = dp_b.toDDSParticipant().create_subscriber(.{}, null, 0).create_datareader(desc_b, .{}, null, 0);

    // Matched within a few steps; without reassembly, the dropped fragments
    // are resent at every step, so fail soon rather than late.
    var step: usize = 0;
    while (true) : (step += 1) {
        if (step == 10) return error.NeverMatched;
        mrt.advance(100 * std.time.ns_per_ms);
        var status: DDS.SubscriptionMatchedStatus = .{};
        _ = reader_h.get_subscription_matched_status(&status);
        if (status.current_count == 1) break;
    }

    // The writer's deletion reaches B as a disposal, which unmatches it.
    try testing.expectEqual(DDS.RETCODE_OK, pub_a.delete_datawriter(writer_h));
    step = 0;
    while (true) : (step += 1) {
        if (step == 10) return error.NeverUnmatched;
        mrt.advance(100 * std.time.ns_per_ms);
        var status: DDS.SubscriptionMatchedStatus = .{};
        _ = reader_h.get_subscription_matched_status(&status);
        if (status.current_count == 0) break;
    }
}

test "max_remote_endpoints rejects over-limit remote endpoints before matching or topic growth" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();

    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();

    const disc_a = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_a.transport(), 0, 500);
    defer disc_a.deinit();
    const disc_b = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_b.transport(), 0, 500);
    defer disc_b.deinit();

    var locs_b: std.ArrayListUnmanaged(transport_if.Locator) = .empty;
    defer locs_b.deinit(testing.allocator);
    try mt_b.transport().unicastLocators(&locs_b, testing.allocator);
    var peer_b_buf: [32]u8 = undefined;
    const u_b = locs_b.items[0].udp_v4;
    const peer_b_str = try std.fmt.bufPrint(&peer_b_buf, "{d}.{d}.{d}.{d}:{d}", .{ u_b.addr[0], u_b.addr[1], u_b.addr[2], u_b.addr[3], u_b.port });

    var cfg_a = config_mod.Config.constrainedDefaults();
    cfg_a.discovery.multicast_enabled = false;
    cfg_a.discovery.initial_peers = &.{peer_b_str};
    var cfg_b = config_mod.Config.constrainedDefaults();
    cfg_b.discovery.multicast_enabled = false;
    cfg_b.discovery.max_remote_endpoints = 1;

    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt_a.transport(),
        disc_a.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_a,
    );
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt_b.transport(),
        disc_b.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_b,
    );
    defer fac_b.deinit();

    const dp_a = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_a, null) orelse return error.TestUnexpectedResult;
    const dp_b = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_b, null) orelse return error.TestUnexpectedResult;

    // B has readers on two topics, but max_remote_endpoints = 1.
    const t1_a = dp_a.toDDSParticipant().create_topic("CapTopic1", "CapType", .{}, null, 0);
    const t2_a = dp_a.toDDSParticipant().create_topic("CapTopic2", "CapType", .{}, null, 0);
    const t1_b = dp_b.toDDSParticipant().create_topic("CapTopic1", "CapType", .{}, null, 0);
    const t2_b = dp_b.toDDSParticipant().create_topic("CapTopic2", "CapType", .{}, null, 0);
    const pub_a = dp_a.toDDSParticipant().create_publisher(.{}, null, 0);
    const sub_b = dp_b.toDDSParticipant().create_subscriber(.{}, null, 0);

    var w_qos = DDS.DataWriterQos{};
    w_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    w_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    w_qos.history.depth = 1;
    var r_qos = DDS.DataReaderQos{};
    r_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    r_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    r_qos.history.depth = 1;

    const r1_b = sub_b.create_datareader(@as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(t1_b.ptr))).toTopicDescription(), r_qos, null, 0);
    const r2_b = sub_b.create_datareader(@as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(t2_b.ptr))).toTopicDescription(), r_qos, null, 0);
    _ = pub_a.create_datawriter(t1_a, w_qos, null, 0);
    _ = pub_a.create_datawriter(t2_a, w_qos, null, 0);

    var step: usize = 0;
    while (step < 40) : (step += 1) {
        mrt.advance(100 * std.time.ns_per_ms);
        if (dp_b.discovery_endpoint_drops.load(.monotonic) >= 1) break;
    }
    mrt.settle();

    try testing.expect(dp_b.discovery_endpoint_drops.load(.monotonic) >= 1);
    var s1: DDS.SubscriptionMatchedStatus = .{};
    var s2: DDS.SubscriptionMatchedStatus = .{};
    _ = r1_b.get_subscription_matched_status(&s1);
    _ = r2_b.get_subscription_matched_status(&s2);
    // Exactly 1 of B's readers can match (the dropped second remote writer must NOT match).
    try testing.expectEqual(@as(i32, 1), s1.current_count + s2.current_count);
    // Only 1 remote writer was admitted to discovered_writers, and the
    // discovery source gate did not retain the dropped endpoint either.
    try testing.expectEqual(@as(usize, 1), dp_b.discovered_writers.count());
    var gate_remote_endpoints: usize = 0;
    var gate_it = disc_b.gate.table.entries.iterator();
    while (gate_it.next()) |kv| {
        if (kv.value_ptr.kind == .participant) continue;
        if (std.mem.eql(u8, kv.key_ptr[0..12], &dp_b.guid.prefix.bytes)) continue;
        gate_remote_endpoints += 1;
    }
    try testing.expectEqual(@as(usize, 1), gate_remote_endpoints);
}

test "No-RTC invalid source_timestamp falls back to receive time for TIME_BASED_FILTER and LIFESPAN" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();

    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();

    const disc_a = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_a.transport(), 0, 500);
    defer disc_a.deinit();
    const disc_b = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_b.transport(), 0, 500);
    defer disc_b.deinit();

    var locs_b: std.ArrayListUnmanaged(transport_if.Locator) = .empty;
    defer locs_b.deinit(testing.allocator);
    try mt_b.transport().unicastLocators(&locs_b, testing.allocator);
    var peer_b_buf: [32]u8 = undefined;
    const u_b = locs_b.items[0].udp_v4;
    const peer_b_str = try std.fmt.bufPrint(&peer_b_buf, "{d}.{d}.{d}.{d}:{d}", .{ u_b.addr[0], u_b.addr[1], u_b.addr[2], u_b.addr[3], u_b.port });

    var cfg_a = config_mod.Config.constrainedDefaults();
    cfg_a.discovery.multicast_enabled = false;
    cfg_a.discovery.initial_peers = &.{peer_b_str};
    var cfg_b = config_mod.Config.constrainedDefaults();
    cfg_b.discovery.multicast_enabled = false;

    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt_a.transport(),
        disc_a.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_a,
    );
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt_b.transport(),
        disc_b.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_b,
    );
    defer fac_b.deinit();

    const dp_a = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_a, null) orelse return error.TestUnexpectedResult;
    const dp_b = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_b, null) orelse return error.TestUnexpectedResult;

    const topic_a = dp_a.toDDSParticipant().create_topic("NoRtcQosTopic", "NoRtcType", .{}, null, 0);
    const topic_b = dp_b.toDDSParticipant().create_topic("NoRtcQosTopic", "NoRtcType", .{}, null, 0);
    const pub_a = dp_a.toDDSParticipant().create_publisher(.{}, null, 0);
    const sub_b = dp_b.toDDSParticipant().create_subscriber(.{}, null, 0);

    var w_qos = DDS.DataWriterQos{};
    w_qos.lifespan.duration = .{ .sec = 60, .nanosec = 0 };
    var r_qos = DDS.DataReaderQos{};
    r_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    r_qos.history.depth = 4;
    r_qos.time_based_filter.minimum_separation = .{ .sec = 0, .nanosec = 100 * std.time.ns_per_ms };

    const writer_h = pub_a.create_datawriter(topic_a, w_qos, null, 0);
    const reader_h = sub_b.create_datareader(@as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription(), r_qos, null, 0);

    var step: usize = 0;
    while (step < 40) : (step += 1) {
        mrt.advance(100 * std.time.ns_per_ms);
        var st: DDS.PublicationMatchedStatus = .{};
        _ = writer_h.get_publication_matched_status(&st);
        if (st.current_count == 1) break;
    }

    const inv_ts = DDS.Time_t{ .sec = time_mod.Time.invalid.sec, .nanosec = time_mod.Time.invalid.nanosec };
    try zzdds.writeRawWithTimestamp(writer_h, .alive, @splat(0), "sample1", inv_ts);
    mrt.settle();
    // 50 ms later (< 100 ms TBF minimum_separation): must be filtered out.
    mrt.advance(50 * std.time.ns_per_ms);
    try zzdds.writeRawWithTimestamp(writer_h, .alive, @splat(0), "filtered", inv_ts);
    mrt.settle();
    // 150 ms later (200 ms after sample1 >= 100 ms TBF): must be accepted.
    mrt.advance(150 * std.time.ns_per_ms);
    try zzdds.writeRawWithTimestamp(writer_h, .alive, @splat(0), "sample2", inv_ts);
    mrt.settle();

    const s1 = zzdds.takeRaw(reader_h) orelse return error.TestUnexpectedResult;
    defer s1.deinit();
    const s2 = zzdds.takeRaw(reader_h) orelse return error.TestUnexpectedResult;
    defer s2.deinit();
    try testing.expectEqualSlices(u8, "sample1", s1.data);
    try testing.expectEqualSlices(u8, "sample2", s2.data);
    try testing.expectEqual(time_mod.Time.invalid.sec, s1.info.source_timestamp.sec);
    try testing.expectEqual(time_mod.Time.invalid.sec, s2.info.source_timestamp.sec);
}

test "WriterProtocolAdapter splits large combined GROUP EOC marker batches across RTPS messages" {
    const net = try zzdds.mock_transport.MockNetwork.init(testing.allocator);
    defer net.deinit();
    const w_mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7421)},
    );
    defer w_mock.deinit();
    const r_mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7422)},
    );
    defer r_mock.deinit();

    const w_guid = guid_mod.Guid{
        .prefix = .{ .bytes = @splat(0x71) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
    };
    const r_prefix = guid_mod.GuidPrefix{ .bytes = @splat(0x72) };
    const r_loc = transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7422);

    const adapter = try zzdds.rtps.protocol_adapters.RtpsProtocolWriter.init(
        testing.allocator,
        w_guid,
        w_mock.transport(),
        .keep_last,
        1,
        guid_mod.EntityIds.unknown,
        1280,
        false,
    );
    defer adapter.deinit();

    // 110 markers (~6,600 B total) exceeds both constrained (1,536 B) and hosted (6,144 B) scratch.
    // Include one entry for a second destination locator to exercise multi-destination grouping.
    const r_loc_other = transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7423);
    var infos: [111]zzdds.protocol.EOCProxyInfo = undefined;
    for (infos[0..110], 0..) |*info, idx| {
        info.* = .{
            .writer_guid = w_guid,
            .reader_guid = .{
                .prefix = r_prefix,
                .entity_id = .{ .entity_key = .{ 0, 0, @intCast(idx + 1) }, .entity_kind = 0x07 },
            },
            .reader_match_id = idx + 1,
            .locator = r_loc,
            .eoc_sn = @intCast(idx + 1),
            .group = .{ .first_gsn = 1, .end_gsn = 111, .writer_group_info = .{ 1, 2, 3, 4 } },
            .needs_pid_coherent_set_marker = true,
        };
    }
    infos[110] = .{
        .writer_guid = w_guid,
        .reader_guid = .{
            .prefix = .{ .bytes = @splat(0x73) },
            .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 },
        },
        .reader_match_id = 111,
        .locator = r_loc_other,
        .eoc_sn = 111,
        .group = .{ .first_gsn = 1, .end_gsn = 111, .writer_group_info = .{ 1, 2, 3, 4 } },
        .needs_pid_coherent_set_marker = true,
    };

    const CaptureState = struct {
        messages: usize = 0,
        markers: usize = 0,
        fn onReceive(ctx: *anyopaque, data: []const u8, _: transport_if.Locator, _: transport_if.Channel) void {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            st.messages += 1;
            var it = msg_parser.MessageIterator.init(data) catch return;
            var param_buf: [16]submsg.InlineQosParam = undefined;
            while (it.next(&param_buf) catch null) |sm| {
                if (sm == .data) st.markers += 1;
            }
        }
    };
    var cap: CaptureState = .{};
    try r_mock.transport().listen(&r_loc, .{ .ctx = &cap, .on_receive = CaptureState.onReceive });

    const pw = adapter.toProtocolWriter();
    pw.sendCombinedEOCData(&infos);
    r_mock.deliver();

    // None should be marked blocked, and multiple valid RTPS messages should carry all 110 DATA markers.
    for (infos) |info| try testing.expect(!info.blocked);
    try testing.expect(cap.messages >= 2);
    try testing.expectEqual(@as(usize, 110), cap.markers);
}

test "Protocol adapters free rejected proxies when max_matched_readers / max_matched_writers caps reject matches" {
    const net = try zzdds.mock_transport.MockNetwork.init(testing.allocator);
    defer net.deinit();
    const w_mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7431)},
    );
    defer w_mock.deinit();
    const r_mock = try zzdds.mock_transport.MockTransport.init(
        testing.allocator,
        net,
        &.{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7432)},
    );
    defer r_mock.deinit();

    const w_guid = guid_mod.Guid{
        .prefix = .{ .bytes = @splat(0x81) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 },
    };
    const r_guid = guid_mod.Guid{
        .prefix = .{ .bytes = @splat(0x82) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 },
    };

    const pw_adapter = try zzdds.rtps.protocol_adapters.RtpsProtocolWriter.init(
        testing.allocator,
        w_guid,
        w_mock.transport(),
        .keep_last,
        1,
        guid_mod.EntityIds.unknown,
        1280,
        false,
    );
    defer pw_adapter.deinit();
    pw_adapter.writer.max_matched_readers = 1;

    const pr_adapter = try zzdds.rtps.protocol_adapters.RtpsProtocolReader.init(
        testing.allocator,
        r_guid,
        r_mock.transport(),
        true,
    );
    defer pr_adapter.deinit();
    pr_adapter.reader.max_matched_writers = 1;

    const uc = [_]transport_if.Locator{transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7432)};
    const mc = [_]transport_if.Locator{transport_if.Locator.udp4(.{ 239, 255, 0, 1 }, 7400)};

    const r1 = zzdds.protocol.MatchedReaderInfo{
        .guid = .{ .prefix = .{ .bytes = @splat(0x91) }, .entity_id = r_guid.entity_id },
        .unicast_locators = &uc,
        .multicast_locators = &mc,
        .expects_inline_qos = false,
        .reliability = .reliable,
    };
    const r2 = zzdds.protocol.MatchedReaderInfo{
        .guid = .{ .prefix = .{ .bytes = @splat(0x92) }, .entity_id = r_guid.entity_id },
        .unicast_locators = &uc,
        .multicast_locators = &mc,
        .expects_inline_qos = false,
        .reliability = .reliable,
    };

    const pw = pw_adapter.toProtocolWriter();
    try testing.expect(try pw.addMatchedReader(&r1));
    // Repeated cap rejections must fail cleanly without leaking proxy locator lists.
    try testing.expectError(error.OutOfMemory, pw.addMatchedReader(&r2));
    try testing.expectError(error.OutOfMemory, pw.addMatchedReader(&r2));
    try testing.expectEqual(@as(usize, 1), pw.matchedReaderCount());

    const w1 = zzdds.protocol.MatchedWriterInfo{
        .guid = .{ .prefix = .{ .bytes = @splat(0xA1) }, .entity_id = w_guid.entity_id },
        .unicast_locators = &uc,
        .multicast_locators = &mc,
        .reliability = .reliable,
    };
    const w2 = zzdds.protocol.MatchedWriterInfo{
        .guid = .{ .prefix = .{ .bytes = @splat(0xA2) }, .entity_id = w_guid.entity_id },
        .unicast_locators = &uc,
        .multicast_locators = &mc,
        .reliability = .reliable,
    };

    const pr = pr_adapter.toProtocolReader();
    try testing.expect(try pr.addMatchedWriter(&w1));
    try testing.expectError(error.OutOfMemory, pr.addMatchedWriter(&w2));
    try testing.expectError(error.OutOfMemory, pr.addMatchedWriter(&w2));
    try testing.expectEqual(@as(usize, 1), pr.matchedWriterCount());
}

test "DirectDiscovery enforces max_remote_endpoints in Participant writer and reader callbacks" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();
    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();

    const disc_bus = try zzdds.direct_discovery.DiscoveryBus.init(testing.allocator);
    defer disc_bus.deinit();
    const direct_a = try zzdds.direct_discovery.DirectDiscovery.init(testing.allocator, disc_bus);
    defer direct_a.deinit();
    const direct_b = try zzdds.direct_discovery.DirectDiscovery.init(testing.allocator, disc_bus);
    defer direct_b.deinit();

    var cfg_a = config_mod.Config.constrainedDefaults();
    cfg_a.discovery.multicast_enabled = false;
    var cfg_b = config_mod.Config.constrainedDefaults();
    cfg_b.discovery.multicast_enabled = false;
    cfg_b.discovery.max_remote_endpoints = 1;

    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt_a.transport(),
        direct_a.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_a,
    );
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt_b.transport(),
        direct_b.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg_b,
    );
    defer fac_b.deinit();

    const dp_a = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_a, null) orelse return error.TestUnexpectedResult;
    const dp_b = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_b, null) orelse return error.TestUnexpectedResult;

    const t1 = dp_a.toDDSParticipant().create_topic("DirectCap1", "T", .{}, null, 0);
    const t2 = dp_a.toDDSParticipant().create_topic("DirectCap2", "T", .{}, null, 0);
    const pub_a = dp_a.toDDSParticipant().create_publisher(.{}, null, 0);
    const sub_a = dp_a.toDDSParticipant().create_subscriber(.{}, null, 0);

    // First remote writer fills B's cap (1); second writer and subsequent reader
    // both hit Participant.onWriterDiscovered / onReaderDiscovered cap checks directly.
    _ = pub_a.create_datawriter(t1, .{}, null, 0);
    _ = pub_a.create_datawriter(t2, .{}, null, 0);
    _ = sub_a.create_datareader(@as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(t1.ptr))).toTopicDescription(), .{}, null, 0);
    mrt.settle();

    try testing.expect(dp_b.discovery_endpoint_drops.load(.monotonic) >= 2);
    try testing.expectEqual(@as(usize, 1), dp_b.discovered_writers.count() + dp_b.discovered_readers.count());
}

test "SPDP max_remote_participants drops excess remote participants" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();
    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();
    const mt_c = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 2);
    defer mt_c.deinit();

    const disc_a = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_a.transport(), 0, 500);
    defer disc_a.deinit();
    const disc_b = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_b.transport(), 0, 500);
    defer disc_b.deinit();
    const disc_c = try zzdds.combined_discovery.SpdpSedpDiscovery.init(testing.allocator, mt_c.transport(), 0, 500);
    defer disc_c.deinit();

    var locs_c: std.ArrayListUnmanaged(transport_if.Locator) = .empty;
    defer locs_c.deinit(testing.allocator);
    try mt_c.transport().unicastLocators(&locs_c, testing.allocator);
    var peer_c_buf: [32]u8 = undefined;
    const u_c = locs_c.items[0].udp_v4;
    const peer_c_str = try std.fmt.bufPrint(&peer_c_buf, "{d}.{d}.{d}.{d}:{d}", .{ u_c.addr[0], u_c.addr[1], u_c.addr[2], u_c.addr[3], u_c.port });

    var cfg_peer = config_mod.Config.constrainedDefaults();
    cfg_peer.discovery.multicast_enabled = false;
    cfg_peer.discovery.initial_peers = &.{peer_c_str};

    var cfg_c = config_mod.Config.constrainedDefaults();
    cfg_c.discovery.multicast_enabled = false;
    cfg_c.discovery.max_remote_participants = 1;

    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_a.transport(), disc_a.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg_peer);
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_b.transport(), disc_b.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg_peer);
    defer fac_b.deinit();
    const fac_c = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_c.transport(), disc_c.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg_c);
    defer fac_c.deinit();

    _ = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_peer, null) orelse return error.TestUnexpectedResult;
    _ = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_peer, null) orelse return error.TestUnexpectedResult;
    _ = fac_c.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg_c, null) orelse return error.TestUnexpectedResult;

    var step: usize = 0;
    while (step < 30) : (step += 1) {
        mrt.advance(100 * std.time.ns_per_ms);
        if (disc_c.spdp.remote_participant_drops.load(.monotonic) >= 1) break;
    }
    mrt.settle();

    try testing.expect(disc_c.spdp.remote_participant_drops.load(.monotonic) >= 1);
    try testing.expectEqual(@as(usize, 1), disc_c.spdp.known.count());
}

test "Coherent set with finite LIFESPAN and dispose preserves expiry and resets TBF window" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();
    const mt_a = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt_a.deinit();
    const mt_b = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 1);
    defer mt_b.deinit();

    const disc_bus = try zzdds.direct_discovery.DiscoveryBus.init(testing.allocator);
    defer disc_bus.deinit();
    const direct_a = try zzdds.direct_discovery.DirectDiscovery.init(testing.allocator, disc_bus);
    defer direct_a.deinit();
    const direct_b = try zzdds.direct_discovery.DirectDiscovery.init(testing.allocator, disc_bus);
    defer direct_b.deinit();

    var cfg = config_mod.Config.constrainedDefaults();
    cfg.discovery.multicast_enabled = false;

    const fac_a = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_a.transport(), direct_a.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg);
    defer fac_a.deinit();
    const fac_b = try zzdds.dcps.DomainParticipantFactoryImpl.init(testing.allocator, mt_b.transport(), direct_b.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, cfg);
    defer fac_b.deinit();

    const dp_a = fac_a.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null) orelse return error.TestUnexpectedResult;
    const dp_b = fac_b.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null) orelse return error.TestUnexpectedResult;

    const topic_a = dp_a.toDDSParticipant().create_topic("CohLifespanTopic", "CohType", .{}, null, 0);
    const topic_b = dp_b.toDDSParticipant().create_topic("CohLifespanTopic", "CohType", .{}, null, 0);

    var pub_qos = DDS.PublisherQos{};
    pub_qos.presentation.access_scope = .TOPIC_PRESENTATION_QOS;
    pub_qos.presentation.coherent_access = true;
    var sub_qos = DDS.SubscriberQos{};
    sub_qos.presentation.access_scope = .TOPIC_PRESENTATION_QOS;
    sub_qos.presentation.coherent_access = true;

    const pub_a = dp_a.toDDSParticipant().create_publisher(pub_qos, null, 0);
    const sub_b = dp_b.toDDSParticipant().create_subscriber(sub_qos, null, 0);

    var w_qos = DDS.DataWriterQos{};
    w_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    w_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    w_qos.history.depth = 4;
    w_qos.lifespan.duration = .{ .sec = 60, .nanosec = 0 };
    var r_qos = DDS.DataReaderQos{};
    r_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    r_qos.history.kind = .KEEP_LAST_HISTORY_QOS;
    r_qos.history.depth = 4;
    r_qos.time_based_filter.minimum_separation = .{ .sec = 0, .nanosec = 50 * std.time.ns_per_ms };

    const writer_h = pub_a.create_datawriter(topic_a, w_qos, null, 0);
    const reader_h = sub_b.create_datareader(@as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription(), r_qos, null, 0);
    mrt.settle();

    try testing.expectEqual(DDS.RETCODE_OK, pub_a.begin_coherent_changes());
    try zzdds.writeRawWithTimestamp(writer_h, .alive, @splat(0), "coh-alive", .{
        .sec = time_mod.Time.invalid.sec,
        .nanosec = time_mod.Time.invalid.nanosec,
    });
    try zzdds.writeRawWithTimestamp(writer_h, .dispose, @splat(0), &.{}, .{
        .sec = time_mod.Time.invalid.sec,
        .nanosec = time_mod.Time.invalid.nanosec,
    });
    try testing.expectEqual(DDS.RETCODE_OK, pub_a.end_coherent_changes());
    mrt.settle();

    try testing.expectEqual(DDS.RETCODE_OK, sub_b.begin_access());
    const s1 = zzdds.takeRaw(reader_h) orelse return error.TestUnexpectedResult;
    defer s1.deinit();
    const s2 = zzdds.takeRaw(reader_h) orelse return error.TestUnexpectedResult;
    defer s2.deinit();
    try testing.expectEqual(DDS.RETCODE_OK, sub_b.end_access());

    try testing.expectEqualSlices(u8, "coh-alive", s1.data);
    try testing.expect(!s2.info.valid_data);
}

test "Transport.sendGather single-iovec fallback maps WouldBlock" {
    const Stub = struct {
        would_block: bool = true,
        fn canReach(_: *anyopaque, _: *const transport_if.Locator) bool {
            return true;
        }
        fn send(ctx: *anyopaque, _: *const transport_if.Locator, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.would_block) return error.WouldBlock;
        }
        fn listen(_: *anyopaque, _: *const transport_if.Locator, _: transport_if.ReceiveHandler) anyerror!void {}
        fn joinMulticast(_: *anyopaque, _: *const transport_if.Locator) anyerror!void {}
        fn leaveMulticast(_: *anyopaque, _: *const transport_if.Locator) void {}
        fn unlisten(_: *anyopaque, _: *const transport_if.Locator, _: transport_if.ReceiveHandler) void {}
        fn unicastLocators(_: *anyopaque, _: *std.ArrayListUnmanaged(transport_if.Locator), _: std.mem.Allocator) anyerror!void {}
        fn setLocatorChangeHandler(_: *anyopaque, _: ?transport_if.LocatorChangeHandler) void {}
        fn close(_: *anyopaque) void {}
    };
    const vt = transport_if.Transport.Vtable{
        .capabilities = .{},
        .can_reach = Stub.canReach,
        .send = Stub.send,
        .listen = Stub.listen,
        .join_multicast = Stub.joinMulticast,
        .leave_multicast = Stub.leaveMulticast,
        .unlisten = Stub.unlisten,
        .unicast_locators = Stub.unicastLocators,
        .set_locator_change_handler = Stub.setLocatorChangeHandler,
        .close = Stub.close,
    };
    var stub: Stub = .{};
    const tr = transport_if.Transport{ .ctx = &stub, .vtable = &vt };
    const loc = transport_if.Locator.udp4(.{ 127, 0, 0, 1 }, 7400);
    const payload = "hi";
    const iov = [_]transport_if.IoVec{.{ .base = payload.ptr, .len = payload.len }};
    try testing.expectEqual(transport_if.SendOutcome.would_block, try tr.sendGather(&loc, &iov));
    stub.would_block = false;
    try testing.expectEqual(transport_if.SendOutcome.completed, try tr.sendGather(&loc, &iov));
}

test "TCP transport rejects ingress_byte_limit whose peer share is below TcpTransport.max_message" {
    var mrt: manual_rt.ManualRuntime = undefined;
    mrt.init();
    defer mrt.deinit();

    const bus = try zzdds.memory_transport.MemoryBus.init(testing.allocator);
    defer bus.deinit();
    const mt = try zzdds.memory_transport.MemoryTransport.init(testing.allocator, bus, 0);
    defer mt.deinit();
    const disc_bus = try zzdds.direct_discovery.DiscoveryBus.init(testing.allocator);
    defer disc_bus.deinit();
    const direct = try zzdds.direct_discovery.DirectDiscovery.init(testing.allocator, disc_bus);
    defer direct.deinit();

    var cfg = config_mod.Config.constrainedDefaults();
    cfg.transport.tcp.enabled = true;

    const fac = try zzdds.dcps.DomainParticipantFactoryImpl.init(
        testing.allocator,
        mt.transport(),
        direct.toDiscovery(),
        zzdds.noop_security.noop_security_plugins,
        .spec_random,
        cfg,
    );
    defer fac.deinit();

    const dp = fac.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null);
    try testing.expect(dp == null);
}
