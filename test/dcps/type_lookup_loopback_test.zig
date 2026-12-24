//! Matching on types over loopback UDP (DDS-XTypes 1.3 §7.6.3.4.2): two
//! participants register different types, and each fetches the other's with
//! TypeLookup (§7.6.3.3) and compares it with its own. Their endpoints match
//! once the reader's type is found assignable from the writer's, and don't
//! when it isn't, which each Topic counts as INCONSISTENT_TOPIC. A
//! participant configured without the service matches them on type names.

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
const short: u8 = 0x03;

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
        return initWith(pid, .{});
    }

    fn initWith(pid: u32, config: zzdds.config.Config) !Side {
        const udp = try UdpTransport.init(alloc, .{ .participant_id = pid }, test_domain.get(), null);
        errdefer udp.deinit();
        // Use the default SPDP period. Frequent announcements compete with
        // TypeLookup for processing time under Valgrind.
        const period_ms = (zzdds.config.ParticipantConfig{}).announcement_period_ms;
        const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), test_domain.get(), period_ms);
        errdefer disc.deinit();
        const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, config);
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

test "a type registered after its endpoints matched by type name is compared, and they're matched once found assignable" {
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

    // A's reader has no type information yet: its pair with B's writer is
    // decided by type name.
    const topic_a = a.dp.create_topic("TypeLookupTopic", "T", .{}, null, 0);
    const sub_a = a.dp.create_subscriber(.{}, null, 0);
    const dr = sub_a.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), .{}, null, 0);
    const deadline = time_mod.nanoTimestamp() + 20 * std.time.ns_per_s;
    try waitMatched(dr, 1, deadline);
    var ja: [4]Judgement = undefined;
    try testing.expectEqual(@as(usize, 0), a.judged(&ja));

    // Registered, A's T differs from B's: the pair is compared. It waits,
    // unmatched, unless B's T is fetched and compared before the
    // registration has decided it (inconsistent_topic_test checks the wait
    // itself). The reader reads B's T, and is matched.
    try zzdds.registerTypeMetadata(a.dp, "T", md_a.type_information, md_a.type_objects);
    while (a.judged(&ja) == 0 or subscriptionsMatched(dr) != 1) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverMatched;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 1), a.judged(&ja));
    try testing.expectEqual(Judgement.assignable, ja[0]);
}

test "types that aren't assignable don't match, and each Topic counts the other's endpoint" {
    var a = try Side.init(76);
    defer a.deinit();
    var b = try Side.init(77);
    defer b.deinit();
    const md_a = try structMetadata(&.{short});
    defer md_a.deinit(alloc);
    const md_b = try structMetadata(&.{long});
    defer md_b.deinit(alloc);
    try zzdds.registerTypeMetadata(a.dp, "T", md_a.type_information, md_a.type_objects);
    try zzdds.registerTypeMetadata(b.dp, "T", md_b.type_information, md_b.type_objects);
    const ends = endpoints(&a, &b, "T", "T");

    // T{short} can't read T{long}, from either side.
    var ja: [4]Judgement = undefined;
    var jb: [4]Judgement = undefined;
    const deadline = time_mod.nanoTimestamp() + 20 * std.time.ns_per_s;
    while (inconsistentCount(ends.topic_a) == 0 or inconsistentCount(ends.topic_b) == 0) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverInconsistent;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 1), a.judged(&ja));
    try testing.expectEqual(Judgement.not_assignable, ja[0]);
    try testing.expectEqual(@as(usize, 1), b.judged(&jb));
    try testing.expectEqual(Judgement.not_assignable, jb[0]);
    try testing.expectEqual(@as(i32, 1), inconsistentCount(ends.topic_a));
    try testing.expectEqual(@as(i32, 1), inconsistentCount(ends.topic_b));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(ends.dr));
    try testing.expectEqual(@as(i32, 0), publicationsMatched(ends.dw));
}

test "assignable types of different names match" {
    var a = try Side.init(78);
    defer a.deinit();
    var b = try Side.init(79);
    defer b.deinit();
    const md_a = try structMetadata(&.{long});
    defer md_a.deinit(alloc);
    const md_b = try structMetadata(&.{ long, long });
    defer md_b.deinit(alloc);
    try zzdds.registerTypeMetadata(a.dp, "T", md_a.type_information, md_a.type_objects);
    try zzdds.registerTypeMetadata(b.dp, "U", md_b.type_information, md_b.type_objects);
    const ends = endpoints(&a, &b, "T", "U");

    const deadline = time_mod.nanoTimestamp() + 20 * std.time.ns_per_s;
    try waitMatched(ends.dr, 1, deadline);
    while (publicationsMatched(ends.dw) != 1) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverMatched;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(i32, 0), inconsistentCount(ends.topic_a));
    try testing.expectEqual(@as(i32, 0), inconsistentCount(ends.topic_b));
}

test "a participant without the TypeLookup service advertises none, and matches differing identifiers on type names; its peer's pair waits" {
    var a = try Side.init(80);
    defer a.deinit();
    var b = try Side.initWith(81, .{ .xtypes = .{ .type_lookup_enabled = false } });
    defer b.deinit();
    const md_a = try structMetadata(&.{short});
    defer md_a.deinit(alloc);
    const md_b = try structMetadata(&.{long});
    defer md_b.deinit(alloc);
    try zzdds.registerTypeMetadata(a.dp, "T", md_a.type_information, md_a.type_objects);
    try zzdds.registerTypeMetadata(b.dp, "T", md_b.type_information, md_b.type_objects);
    const ends = endpoints(&a, &b, "T", "T");

    // B can't compare the types, so their equal names decide: its writer
    // matches. A's client finds B serves no types, so A's reader waits.
    const deadline = time_mod.nanoTimestamp() + 20 * std.time.ns_per_s;
    var ja: [4]Judgement = undefined;
    while (publicationsMatched(ends.dw) != 1 or a.judged(&ja) == 0) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverDecided;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 1), a.judged(&ja));
    try testing.expectEqual(Judgement.unresolved, ja[0]);
    var jb: [4]Judgement = undefined;
    try testing.expectEqual(@as(usize, 0), b.judged(&jb));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(ends.dr));
    try testing.expectEqual(@as(i32, 0), inconsistentCount(ends.topic_a));
    try testing.expectEqual(@as(i32, 0), inconsistentCount(ends.topic_b));
    {
        const tl = a.disc.type_lookup;
        tl.mu.lock();
        defer tl.mu.unlock();
        try testing.expectEqual(@as(usize, 0), tl.servers.items.len);
    }
}

const Endpoints = struct { topic_a: DDS.Topic, dr: DDS.DataReader, topic_b: DDS.Topic, dw: DDS.DataWriter };

/// A reader on A's Topic of `type_a`, a writer on B's of `type_b`.
fn endpoints(a: *Side, b: *Side, type_a: [:0]const u8, type_b: [:0]const u8) Endpoints {
    const topic_a = a.dp.create_topic("TypeLookupTopic", type_a, .{}, null, 0);
    const sub_a = a.dp.create_subscriber(.{}, null, 0);
    const dr = sub_a.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), .{}, null, 0);
    const topic_b = b.dp.create_topic("TypeLookupTopic", type_b, .{}, null, 0);
    const pub_b = b.dp.create_publisher(.{}, null, 0);
    const dw = pub_b.create_datawriter(topic_b, .{}, null, 0);
    return .{ .topic_a = topic_a, .dr = dr, .topic_b = topic_b, .dw = dw };
}

fn subscriptionsMatched(dr: DDS.DataReader) i32 {
    var sm: DDS.SubscriptionMatchedStatus = .{};
    std.debug.assert(dr.vtable.get_subscription_matched_status(dr.ptr, &sm) == DDS.RETCODE_OK);
    return sm.current_count;
}

fn publicationsMatched(dw: DDS.DataWriter) i32 {
    var pm: DDS.PublicationMatchedStatus = .{};
    std.debug.assert(dw.vtable.get_publication_matched_status(dw.ptr, &pm) == DDS.RETCODE_OK);
    return pm.current_count;
}

fn inconsistentCount(topic: DDS.Topic) i32 {
    var st: DDS.InconsistentTopicStatus = .{};
    std.debug.assert(topic.vtable.get_inconsistent_topic_status(topic.ptr, &st) == DDS.RETCODE_OK);
    return st.total_count;
}

fn waitMatched(dr: DDS.DataReader, n: i32, deadline: i64) !void {
    while (subscriptionsMatched(dr) != n) {
        if (time_mod.nanoTimestamp() > deadline) return error.NeverMatched;
        time_mod.sleepNs(20 * std.time.ns_per_ms);
    }
}

/// A reads T{long}; B writes T of `kinds_b`, which A's T can read. Each
/// fetches the other's T and finds it consistent with its own.
fn fetchBothWays(pid_a: u32, pid_b: u32, kinds_b: []const u8) !void {
    return fetchWith(pid_a, pid_b, kinds_b, .{});
}

test "broker-only peers fetch different assignable types from each other" {
    var broker = try @import("loopback_broker.zig").init();
    defer broker.deinit();
    try fetchWith(82, 83, &.{ long, long }, broker.config());
}

fn fetchWith(pid_a: u32, pid_b: u32, kinds_b: []const u8, config: zzdds.config.Config) !void {
    var a = try Side.initWith(pid_a, config);
    defer a.deinit();
    var b = try Side.initWith(pid_b, config);
    defer b.deinit();
    try testing.expect(a.dp.ptr != zzdds.dcps.NIL_PTR and b.dp.ptr != zzdds.dcps.NIL_PTR);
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

    // So they match.
    try waitMatched(dr, 1, deadline);
    try testing.expectEqual(@as(i32, 0), inconsistentCount(topic_a));
}
