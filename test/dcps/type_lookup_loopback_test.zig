//! TypeLookup client and server over loopback UDP (DDS-XTypes 1.3
//! §7.6.3.3): two participants register different types under one type
//! name, and each fetches the other's from it and compares it with its own.
//! Matching is by type name still, so the endpoints match meanwhile.

const std = @import("std");
const test_domain = @import("test_domain");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const UdpTransport = zzdds.udp_transport.UdpTransport;
const SpdpSedpDiscovery = zzdds.combined_discovery.SpdpSedpDiscovery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const TopicImpl = zzdds.dcps.TopicImpl;
const time_mod = zzdds.util.time;
const xtypes = zzdds.xtypes;
const wire = xtypes.wire;
const noop_security = zzdds.noop_security.noop_security_plugins;
const Judgement = std.meta.Child(@FieldType(SpdpSedpDiscovery, "type_lookup")).Outcome;

const testing = std.testing;
const alloc = testing.allocator;

const long: u8 = 0x04;

/// TypeInformation and TypeObjects of a minimal appendable struct whose
/// members are primitives of `kinds`, identified by its hash.
fn structMetadata(kinds: []const u8) !xtypes.metadata.TestMetadata {
    var w: wire.Writer = .{};
    defer w.deinit(alloc);
    const dh = try w.reserve(alloc);
    try w.bytes(alloc, &.{ wire.EK_MINIMAL, xtypes.type_object.TK_STRUCTURE, xtypes.type_object.IS_APPENDABLE, 0 });
    const header = try w.reserve(alloc);
    try w.u8_(alloc, xtypes.type_object.TK_NONE);
    w.patch(header);
    const seq = try w.reserve(alloc);
    try w.u32_(alloc, @intCast(kinds.len));
    for (kinds, 0..) |k, i| {
        const me = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(i));
        try w.bytes(alloc, &.{ 0, 0, k });
        try w.bytes(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(i)))); // name hash
        w.patch(me);
    }
    w.patch(seq);
    w.patch(dh);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(w.buf.items, &digest, .{});
    var h: [15]u8 = undefined;
    h[0] = wire.EK_MINIMAL;
    h[1..].* = digest[0..14].*;
    return xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = .{ .hash = h }, .object = w.buf.items[4..] }}, &.{
        .{ .key = xtypes.metadata.testHash(wire.EK_COMPLETE, @truncate(kinds.len)), .object = "complete" },
    });
}

const Side = struct {
    udp: *UdpTransport,
    disc: *SpdpSedpDiscovery,
    factory: *DomainParticipantFactoryImpl,
    dp: DDS.DomainParticipant,

    fn init(pid: u32) !Side {
        const udp = try UdpTransport.init(alloc, .{ .participant_id = pid }, test_domain.get(), null);
        errdefer udp.deinit();
        // Use the default SPDP period. Frequent announcements compete with
        // TypeLookup for processing time under Valgrind.
        const period_ms = (zzdds.config.ParticipantConfig{}).announcement_period_ms;
        const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), test_domain.get(), period_ms);
        errdefer disc.deinit();
        const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, .{});
        errdefer factory.deinit();
        const dp = factory.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        return .{ .udp = udp, .disc = disc, .factory = factory, .dp = dp };
    }

    fn deinit(self: *Side) void {
        _ = self.factory.toDDSFactory().delete_participant(self.dp);
        self.factory.deinit();
        self.disc.deinit();
        self.udp.deinit();
    }

    /// Whether its participant has discovered a remote writer.
    fn discoveredWriter(self: *Side) bool {
        const impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(self.dp.ptr));
        impl.mu.lock();
        defer impl.mu.unlock();
        for (impl.discovered_writers.keys()) |g| {
            if (!g.prefix.eql(impl.guid.prefix)) return true;
        }
        return false;
    }

    /// The comparisons its TypeLookup client has made.
    fn judged(self: *Side, out: []Judgement) usize {
        const tl = self.disc.type_lookup;
        tl.mu.lock();
        defer tl.mu.unlock();
        const n = @min(out.len, tl.judged.items.len);
        @memcpy(out[0..n], tl.judged.items[0..n]);
        return n;
    }
};

test "each participant fetches the other's type and finds it consistent with its own" {
    try fetchBothWays(70, 71, &.{ long, long });
}

test "a type whose reply is fragmented arrives whole" {
    // Each member takes 16 bytes: a reply far past a 16 KiB fragment.
    const many: [1500]u8 = @splat(long);
    try fetchBothWays(72, 73, &many);
}

test "a type registered after its remote endpoints were discovered is still compared" {
    var a = try Side.init(74);
    defer a.deinit();
    var b = try Side.init(75);
    defer b.deinit();
    const md_a = try structMetadata(&.{long});
    defer md_a.deinit(alloc);
    const md_b = try structMetadata(&.{ long, long });
    defer md_b.deinit(alloc);
    try zzdds.registerTypeMetadata(b.dp, "T", md_b.type_information, md_b.type_objects);
    const topic_b = b.dp.create_topic("TypeLookupTopic", "T", .{}, null, 0);
    const pub_b = b.dp.create_publisher(.{}, null, 0);
    _ = pub_b.create_datawriter(topic_b, .{}, null, 0);

    // A knows B's writer before it has a T of its own to compare it with.
    const deadline = time_mod.nanoTimestamp() + 20 * std.time.ns_per_s;
    var ja: [4]Judgement = undefined;
    while (!a.discoveredWriter()) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverDiscovered;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 0), a.judged(&ja));
    try zzdds.registerTypeMetadata(a.dp, "T", md_a.type_information, md_a.type_objects);
    while (a.judged(&ja) == 0) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverCompared;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 1), a.judged(&ja));
    try testing.expectEqual(Judgement.assignable, ja[0]);
}

/// A reads T{long}; B writes T of `kinds_b`, which A's T can read. Each
/// fetches the other's T and finds it consistent with its own.
fn fetchBothWays(pid_a: u32, pid_b: u32, kinds_b: []const u8) !void {
    var a = try Side.init(pid_a);
    defer a.deinit();
    var b = try Side.init(pid_b);
    defer b.deinit();
    const md_a = try structMetadata(&.{long});
    defer md_a.deinit(alloc);
    const md_b = try structMetadata(kinds_b);
    defer md_b.deinit(alloc);
    try zzdds.registerTypeMetadata(a.dp, "T", md_a.type_information, md_a.type_objects);
    try zzdds.registerTypeMetadata(b.dp, "T", md_b.type_information, md_b.type_objects);

    // A reads, B writes.
    const topic_a = a.dp.create_topic("TypeLookupTopic", "T", .{}, null, 0);
    const sub_a = a.dp.create_subscriber(.{}, null, 0);
    const dr = sub_a.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), .{}, null, 0);
    const topic_b = b.dp.create_topic("TypeLookupTopic", "T", .{}, null, 0);
    const pub_b = b.dp.create_publisher(.{}, null, 0);
    _ = pub_b.create_datawriter(topic_b, .{}, null, 0);

    // A's reader of T{long} reads B's writer of T{long, ...}; B finds the
    // same from its side: appendable, the reader lacks members at the end.
    var ja: [4]Judgement = undefined;
    var jb: [4]Judgement = undefined;
    const deadline = time_mod.nanoTimestamp() + 20 * std.time.ns_per_s;
    while (a.judged(&ja) == 0 or b.judged(&jb) == 0) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverCompared;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 1), a.judged(&ja));
    try testing.expectEqual(Judgement.assignable, ja[0]);
    try testing.expectEqual(@as(usize, 1), b.judged(&jb));
    try testing.expectEqual(Judgement.assignable, jb[0]);

    // Matching is still by type name.
    var sm: DDS.SubscriptionMatchedStatus = .{};
    while (true) {
        try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_subscription_matched_status(dr.ptr, &sm));
        if (sm.current_count == 1) break;
        if (time_mod.nanoTimestamp() > deadline) return error.NeverMatched;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
}
