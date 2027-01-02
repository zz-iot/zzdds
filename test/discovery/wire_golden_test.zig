//! Golden wire fixtures for the SPDP/SEDP PL_CDR encoders.
//!
//! The `EXPECTED_*` byte arrays were captured against the hand-rolled `encode*`
//! functions BEFORE the switch to the zidl-generated codec (see
//! `docs/design/discovery-codec.md`). They are the "the wire must not move"
//! contract: `sedp.encodeWriterData` / `encodeReaderData` /
//! `encodeEndpointDisposalPayload` (via `qos_adapter` → generated
//! `serializePlCdr`) and `spdp.encodeSpdpParticipant` (built directly against
//! the generated `Disc.SPDPdiscoveredParticipantData` — SPDP carries no QoS,
//! so there is no adapter step) must still reproduce these bytes.
//!
//! Documented, spec-legal deviations from the original capture:
//!   * PID_DATA_REPRESENTATION follows DDS-XTypes 1.3 §7.6.3.1.1: a writer
//!     with no DATA_REPRESENTATION offers XCDR (`[0]` in `EXPECTED_W_DEFAULT`),
//!     and a reader with none announces both representations it accepts
//!     (`[2, 0]` in `EXPECTED_R_DEFAULT`; the parameter's length is unchanged,
//!     its padding now the second entry).
//!   * `EXPECTED_W_FULL` has PID_TYPE_INFORMATION *after* PID_PARTITION (the
//!     hand encoder emitted it before). PL_CDR parameter order is not
//!     significant (RTPS 2.5 §9.6.2.1); the generated path replays the
//!     unknown-param-carried type-info blob just before the sentinel.
//!   * `EXPECTED_R_PART` gained PID_TYPE_INFORMATION, in the same place, once
//!     readers began announcing it; the bytes before it are unchanged.
//!   * `EXPECTED_R_DEFAULT` and `EXPECTED_R_PART` gained PID_TYPE_CONSISTENCY
//!     (ALLOW_TYPE_COERCION, sequence and string bounds ignored) just before
//!     the sentinel, once readers checked types when matching (DDS-XTypes 1.3
//!     §7.6.3.4); the bytes before it are unchanged.

const std = @import("std");
const zzdds = @import("zzdds");

const sedp = zzdds.sedp_discovery;
const spdp = zzdds.spdp_discovery;
const iface = zzdds.discovery;
const DDS = zzdds.DDS;
const Guid = iface.Guid;
const Locator = zzdds.transport.Locator;

const testing = std.testing;
const alloc = testing.allocator;

fn guid(prefix_b: u8, ekind: u8) Guid {
    return .{
        .prefix = .{ .bytes = @as([12]u8, @splat(prefix_b)) },
        .entity_id = .{ .entity_key = .{ 0x00, 0x00, ekind }, .entity_kind = ekind },
    };
}

fn dur(sec: i32) DDS.Duration_t {
    return .{ .sec = sec, .nanosec = 0 };
}

fn reprPolicy(id: i16) DDS.DataRepresentationQosPolicy {
    const S = struct {
        var buf: [1]i16 = undefined;
    };
    S.buf[0] = id;
    return .{ .value = .{ ._maximum = 1, ._length = 1, ._buffer = &S.buf, ._release = false } };
}

fn userDataPolicy(bytes: []const u8) DDS.UserDataQosPolicy {
    return .{ .value = .{
        ._maximum = @intCast(bytes.len),
        ._length = @intCast(bytes.len),
        ._buffer = @constCast(bytes.ptr),
        ._release = false,
    } };
}

fn check(name: []const u8, got: []const u8, expected: []const u8) !void {
    testing.expectEqualSlices(u8, expected, got) catch |e| {
        std.debug.print("\n{s} MISMATCH\n got ({d}): ", .{ name, got.len });
        for (got) |b| std.debug.print("{x:0>2} ", .{b});
        std.debug.print("\nwant ({d}): ", .{expected.len});
        for (expected) |b| std.debug.print("{x:0>2} ", .{b});
        std.debug.print("\n", .{});
        return e;
    };
}

// ── Writer ──────────────────────────────────────────────────────────────────

test "golden: DiscoveredWriterData, default QoS" {
    const b = try sedp.encodeWriterData(alloc, &.{
        .guid = guid(0xA1, 0x02),
        .participant_guid = guid(0xA1, 0xc1),
        .topic_name = "HelloWorldTopic",
        .type_name = "HelloWorld",
        .qos = .{ .reliability = .{ .kind = .RELIABLE_RELIABILITY_QOS, .max_blocking_time = .{} } },
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    defer alloc.free(b);
    try check("W_DEFAULT", b, &EXPECTED_W_DEFAULT);
}

test "golden: DiscoveredWriterData, every conditional PID" {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    const b = try sedp.encodeWriterData(alloc, &.{
        .guid = guid(0xB2, 0x02),
        .participant_guid = guid(0xB2, 0xc1),
        .group_guid = guid(0xB2, 0xc8),
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{
            .reliability = .{ .kind = .RELIABLE_RELIABILITY_QOS, .max_blocking_time = .{} },
            .durability = .{ .kind = @fromBackingInt(@intCast(2)) }, // TRANSIENT
            .history = .{ .kind = .KEEP_ALL_HISTORY_QOS, .depth = 5 },
            .liveliness = .{ .kind = @fromBackingInt(@intCast(1)), .lease_duration = dur(3) }, // MANUAL_BY_PARTICIPANT
            .ownership = .{ .kind = .EXCLUSIVE_OWNERSHIP_QOS },
            .ownership_strength = .{ .value = 7 },
            .destination_order = .{ .kind = .BY_SOURCE_TIMESTAMP_DESTINATIONORDER_QOS },
            .data_representation = reprPolicy(2), // XCDR2
            .deadline = .{ .period = dur(2) },
            .lifespan = .{ .duration = dur(9) },
            .user_data = userDataPolicy("ud"),
        },
        .presentation = .{ .access_scope = @fromBackingInt(@intCast(2)), .coherent_access = true, .ordered_access = true }, // GROUP
        .partition_names = &.{ "A", "BB" },
        .type_object = &.{},
        .type_info_cdr = &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF },
    });
    defer alloc.free(b);
    try check("W_FULL", b, &EXPECTED_W_FULL);
}

// ── Reader ──────────────────────────────────────────────────────────────────

test "golden: DiscoveredReaderData, default QoS" {
    if (comptime !@hasField(DDS.DataReaderQos, "data_representation")) return error.SkipZigTest;
    const b = try sedp.encodeReaderData(alloc, &.{
        .guid = guid(0xC3, 0x07),
        .participant_guid = guid(0xC3, 0xc1),
        .topic_name = "SensorData",
        .type_name = "Sensor",
        .qos = .{ .reliability = .{ .kind = .BEST_EFFORT_RELIABILITY_QOS, .max_blocking_time = .{} } },
        .type_info_cdr = &.{},
    });
    defer alloc.free(b);
    try check("R_DEFAULT", b, &EXPECTED_R_DEFAULT);
}

test "golden: DiscoveredReaderData, partition + non-default QoS" {
    if (comptime !@hasField(DDS.DataReaderQos, "data_representation")) return error.SkipZigTest;
    const b = try sedp.encodeReaderData(alloc, &.{
        .guid = guid(0xD4, 0x07),
        .participant_guid = guid(0xD4, 0xc1),
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{
            .reliability = .{ .kind = .RELIABLE_RELIABILITY_QOS, .max_blocking_time = .{} },
            .durability = .{ .kind = @fromBackingInt(@intCast(1)) },
            .ownership = .{ .kind = .EXCLUSIVE_OWNERSHIP_QOS },
            .destination_order = .{ .kind = .BY_SOURCE_TIMESTAMP_DESTINATIONORDER_QOS },
            .data_representation = reprPolicy(2),
            .deadline = .{ .period = dur(4) },
            .liveliness = .{ .kind = @fromBackingInt(@intCast(2)), .lease_duration = dur(1) },
            .user_data = userDataPolicy("x"),
        },
        .presentation = .{ .access_scope = @fromBackingInt(@intCast(1)), .coherent_access = false, .ordered_access = false },
        .partition_names = &.{"part"},
        .type_info_cdr = &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF },
    });
    defer alloc.free(b);
    try check("R_PART", b, &EXPECTED_R_PART);
}

// ── SPDP participant ────────────────────────────────────────────────────────

test "golden: SPDPdiscoveredParticipantData" {
    const b = try spdp.encodeSpdpParticipant(alloc, &.{
        .guid = guid(0xE5, 0xc1),
        .domain_id = 0,
        .name = "node1",
        .metatraffic_unicast_locators = &[_]Locator{Locator.udp4(.{ 10, 0, 0, 1 }, 7410)},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &[_]Locator{Locator.udp4(.{ 10, 0, 0, 1 }, 7411)},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0x0000_0c3f,
    });
    defer alloc.free(b);
    try check("SPDP", b, &EXPECTED_SPDP);
}

test "SPDP decode round-trips locators, name, lease, and builtin endpoint set" {
    const ann_guid = guid(0xE5, 0xc1);
    const b = try spdp.encodeSpdpParticipant(alloc, &.{
        .guid = ann_guid,
        .domain_id = 0,
        .name = "node1",
        .metatraffic_unicast_locators = &[_]Locator{Locator.udp4(.{ 10, 0, 0, 1 }, 7410)},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &[_]Locator{Locator.udp4(.{ 10, 0, 0, 1 }, 7411)},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0x0000_0c3f,
    });
    defer alloc.free(b);

    var kp = try spdp.decodeSpdpParticipant(alloc, ann_guid.prefix, 7, b, .{ .bytes = .{ 0x01, 0x02 } });
    defer kp.deinit();

    try testing.expectEqual(ann_guid.prefix, kp.data.guid.prefix);
    try testing.expectEqual(@as(u32, 0), kp.data.domain_id);
    try testing.expectEqualStrings("node1", kp.data.name);
    try testing.expectEqual(@as(u32, 10_000), kp.data.lease_duration_ms);
    try testing.expectEqual(@as(u32, 0x0000_0c3f), kp.data.builtin_endpoint_set);
    try testing.expectEqual(@as(usize, 1), kp.data.metatraffic_unicast_locators.len);
    try testing.expectEqual(@as(usize, 0), kp.data.metatraffic_multicast_locators.len);
    try testing.expectEqual(@as(usize, 1), kp.data.default_unicast_locators.len);
    try testing.expectEqual(@as(usize, 0), kp.data.default_multicast_locators.len);
    try testing.expectEqual(Locator.udp4(.{ 10, 0, 0, 1 }, 7410), kp.data.metatraffic_unicast_locators[0]);
    try testing.expectEqual(Locator.udp4(.{ 10, 0, 0, 1 }, 7411), kp.data.default_unicast_locators[0]);
}

test "SPDP decode trusts the RTPS header guid_prefix over a mismatched payload participantGuid" {
    // This malformed fixture deliberately triggers the production warning.
    const previous_log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = previous_log_level;

    // The payload's participantGuid PID is self-asserted by the sender; the
    // guid_prefix passed to decodeSpdpParticipant is what our own receive path
    // extracted from the RTPS message header of the datagram that actually
    // carried this announcement. A WriterProxy/ReaderProxy built from the
    // decoded prefix later supplies INFO_DST for every AckNack/Heartbeat sent
    // against it, so trusting an unverified payload claim over the header would
    // let a wrong prefix silently propagate into that addressing.
    const claimed_guid = guid(0xE5, 0xc1); // what the payload's participantGuid PID says
    const header_prefix = guid(0x7A, 0x00).prefix; // what the RTPS header actually says

    const b = try spdp.encodeSpdpParticipant(alloc, &.{
        .guid = claimed_guid,
        .domain_id = 0,
        .name = "node1",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    });
    defer alloc.free(b);

    var kp = try spdp.decodeSpdpParticipant(alloc, header_prefix, 0, b, .{ .bytes = .{ 0x01, 0x02 } });
    defer kp.deinit();

    try testing.expectEqual(header_prefix, kp.data.guid.prefix);
}

test "SPDP decode falls back to the RTPS header guid_prefix and a 10s lease when a peer omits both PIDs" {
    // encap header + sentinel only — matches test/fuzz/fuzz_plcdr.zig's
    // "encap header + sentinel only" corpus case, exercised here for the
    // @optional participantGuid/leaseDuration fallback specifically.
    const payload = [_]u8{ 0x00, 0x03, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const fallback_prefix = guid(0x7A, 0x00).prefix;

    var kp = try spdp.decodeSpdpParticipant(alloc, fallback_prefix, 0, &payload, .{ .bytes = .{ 0x00, 0x00 } });
    defer kp.deinit();

    try testing.expectEqual(fallback_prefix, kp.data.guid.prefix);
    try testing.expectEqual(@as(u32, 10_000), kp.data.lease_duration_ms);
}

// ── Disposal ───────────────────────────────────────────────────────────────

test "golden: endpoint disposal payload" {
    const b = try sedp.encodeEndpointDisposalPayload(alloc, guid(0xF6, 0x02));
    defer alloc.free(b);
    try check("DISPOSE", b, &EXPECTED_DISPOSE);
}

// ── Captured bytes ─────────────────────────────────────────────────────────
// From a CAPTURE run against the hand-rolled encoders, with the two documented
// deviations noted in the file header applied to W_DEFAULT / R_DEFAULT
// (DATA_REPRESENTATION [0] → [2]) and W_FULL (typeinfo/partition order).

const EXPECTED_W_DEFAULT = [_]u8{
    0x00, 0x03, 0x00, 0x00, 0x5a, 0x00, 0x10, 0x00, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1,
    0xa1, 0xa1, 0xa1, 0xa1, 0x00, 0x00, 0x02, 0x02, 0x05, 0x00, 0x14, 0x00, 0x10, 0x00, 0x00, 0x00,
    0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x57, 0x6f, 0x72, 0x6c, 0x64, 0x54, 0x6f, 0x70, 0x69, 0x63, 0x00,
    0x07, 0x00, 0x10, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x57, 0x6f, 0x72,
    0x6c, 0x64, 0x00, 0x00, 0x1a, 0x00, 0x0c, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x1d, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1f, 0x00, 0x04, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x25, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x08, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x73, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
};

const EXPECTED_W_FULL = [_]u8{
    0x00, 0x03, 0x00, 0x00, 0x5a, 0x00, 0x10, 0x00, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2,
    0xb2, 0xb2, 0xb2, 0xb2, 0x00, 0x00, 0x02, 0x02, 0x52, 0x00, 0x10, 0x00, 0xb2, 0xb2, 0xb2, 0xb2,
    0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0x00, 0x00, 0xc8, 0xc8, 0x05, 0x00, 0x08, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x54, 0x00, 0x00, 0x00, 0x07, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x54, 0x79, 0x00, 0x00, 0x2c, 0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x00, 0x75, 0x64, 0x00, 0x00,
    0x1a, 0x00, 0x0c, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x1d, 0x00, 0x04, 0x00, 0x02, 0x00, 0x00, 0x00, 0x21, 0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x01, 0x01, 0x00, 0x00, 0x23, 0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x1b, 0x00, 0x0c, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x1f, 0x00, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x04, 0x00, 0x07, 0x00, 0x00, 0x00,
    0x25, 0x00, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x40, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x05, 0x00, 0x00, 0x00, 0x2b, 0x00, 0x08, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x73, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x29, 0x00, 0x14, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x42, 0x42, 0x00, 0x00, 0x75, 0x00, 0x04, 0x00, 0xde, 0xad, 0xbe, 0xef, 0x01, 0x00, 0x00, 0x00,
};

const EXPECTED_R_DEFAULT = [_]u8{
    0x00, 0x03, 0x00, 0x00, 0x5a, 0x00, 0x10, 0x00, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3,
    0xc3, 0xc3, 0xc3, 0xc3, 0x00, 0x00, 0x07, 0x07, 0x05, 0x00, 0x10, 0x00, 0x0b, 0x00, 0x00, 0x00,
    0x53, 0x65, 0x6e, 0x73, 0x6f, 0x72, 0x44, 0x61, 0x74, 0x61, 0x00, 0x00, 0x07, 0x00, 0x0c, 0x00,
    0x07, 0x00, 0x00, 0x00, 0x53, 0x65, 0x6e, 0x73, 0x6f, 0x72, 0x00, 0x00, 0x1a, 0x00, 0x0c, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1d, 0x00, 0x04, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x1f, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x73, 0x00, 0x08, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x74, 0x00, 0x08, 0x00, 0x01, 0x00, 0x01, 0x01,
    0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
};

const EXPECTED_R_PART = [_]u8{
    0x00, 0x03, 0x00, 0x00, 0x5a, 0x00, 0x10, 0x00, 0xd4, 0xd4, 0xd4, 0xd4, 0xd4, 0xd4, 0xd4, 0xd4,
    0xd4, 0xd4, 0xd4, 0xd4, 0x00, 0x00, 0x07, 0x07, 0x05, 0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x00,
    0x54, 0x00, 0x00, 0x00, 0x07, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00, 0x54, 0x79, 0x00, 0x00,
    0x2c, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00, 0x78, 0x00, 0x00, 0x00, 0x1a, 0x00, 0x0c, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1d, 0x00, 0x04, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x1f, 0x00, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00, 0x21, 0x00, 0x08, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x73, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x00, 0x00, 0x23, 0x00, 0x08, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x1b, 0x00, 0x0c, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x29, 0x00, 0x10, 0x00, 0x01, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x70, 0x61, 0x72, 0x74,
    0x00, 0x00, 0x00, 0x00, 0x75, 0x00, 0x04, 0x00, 0xde, 0xad, 0xbe, 0xef, 0x74, 0x00, 0x08, 0x00,
    0x01, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
};

const EXPECTED_SPDP = [_]u8{
    0x00, 0x03, 0x00, 0x00, // encapsulation
    0x0f, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, // explicit domain 0
    0x15, 0x00, 0x04, 0x00, 0x02, 0x05, 0x00, 0x00,
    0x16, 0x00, 0x04, 0x00, 0x01, 0x1b, 0x00, 0x00,
    0x50, 0x00, 0x10, 0x00, 0xe5, 0xe5, 0xe5, 0xe5,
    0xe5, 0xe5, 0xe5, 0xe5, 0xe5, 0xe5, 0xe5, 0xe5,
    0x00, 0x00, 0x01, 0xc1, 0x58, 0x00, 0x04, 0x00,
    0x3f, 0x0c, 0x00, 0x00, 0x02, 0x00, 0x08, 0x00,
    0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x32, 0x00, 0x18, 0x00, 0x01, 0x00, 0x00, 0x00,
    0xf2, 0x1c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x0a, 0x00, 0x00, 0x01, 0x31, 0x00, 0x18, 0x00,
    0x01, 0x00, 0x00, 0x00, 0xf3, 0x1c, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x0a, 0x00, 0x00, 0x01,
    0x62, 0x00, 0x0c, 0x00, 0x06, 0x00, 0x00, 0x00,
    0x6e, 0x6f, 0x64, 0x65, 0x31, 0x00, 0x00, 0x00,
    0x01, 0x00, 0x00, 0x00,
};

const EXPECTED_DISPOSE = [_]u8{
    0x00, 0x03, 0x00, 0x00, 0x5a, 0x00, 0x10, 0x00, 0xf6, 0xf6, 0xf6, 0xf6, 0xf6, 0xf6, 0xf6, 0xf6,
    0xf6, 0xf6, 0xf6, 0xf6, 0x00, 0x00, 0x02, 0x02, 0x01, 0x00, 0x00, 0x00,
};

test "SPDP explicit domain ID is independent of receiver domain and byte order" {
    const prefix = guid(0x7A, 0).prefix;
    const little = [_]u8{ 0, 3, 0, 0, 0x0f, 0, 4, 0, 42, 0, 0, 0, 1, 0, 0, 0 };
    const big = [_]u8{ 0, 2, 0, 0, 0, 0x0f, 0, 4, 0, 0, 0, 42, 0, 1, 0, 0 };
    for ([_][]const u8{ &little, &big }) |payload| {
        var kp = try spdp.decodeSpdpParticipant(alloc, prefix, 7, payload, .{ .bytes = .{ 0, 0 } });
        defer kp.deinit();
        try testing.expectEqual(@as(u32, 42), kp.data.domain_id);
    }
    const absent = [_]u8{ 0, 3, 0, 0, 1, 0, 0, 0 };
    var kp = try spdp.decodeSpdpParticipant(alloc, prefix, 7, &absent, .{ .bytes = .{ 0, 0 } });
    defer kp.deinit();
    try testing.expectEqual(@as(u32, 7), kp.data.domain_id);
}

fn decodeDomain(payload: []const u8) !spdp.KnownParticipant {
    return spdp.decodeSpdpParticipant(alloc, guid(0x7B, 0).prefix, 7, payload, .{ .bytes = .{ 0, 0 } });
}

test "SPDP domain tag decodes in both byte orders; an absent tag is empty" {
    // PID_DOMAIN_TAG (0x4014): CDR string "ab", its length counting the NUL.
    const little = [_]u8{ 0, 3, 0, 0, 0x14, 0x40, 8, 0, 3, 0, 0, 0, 'a', 'b', 0, 0, 1, 0, 0, 0 };
    const big = [_]u8{ 0, 2, 0, 0, 0x40, 0x14, 0, 8, 0, 0, 0, 3, 'a', 'b', 0, 0, 0, 1, 0, 0 };
    for ([_][]const u8{ &little, &big }) |payload| {
        var kp = try decodeDomain(payload);
        defer kp.deinit();
        try testing.expectEqualStrings("ab", kp.data.domain_tag);
    }
    const absent = [_]u8{ 0, 3, 0, 0, 1, 0, 0, 0 };
    var kp = try decodeDomain(&absent);
    defer kp.deinit();
    try testing.expectEqualStrings("", kp.data.domain_tag);
}

test "SPDP domain tag is emitted under PID 0x4014 and round-trips" {
    const ann_guid = guid(0xE6, 0xc1);
    const b = try spdp.encodeSpdpParticipant(alloc, &.{
        .guid = ann_guid,
        .domain_id = 3,
        .domain_tag = "production",
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    });
    defer alloc.free(b);
    // PID 0x4014, length 16 (u32 count 11 + "production\0", padded), little-endian.
    try testing.expect(std.mem.indexOf(u8, b, &[_]u8{ 0x14, 0x40, 16, 0, 11, 0, 0, 0 }) != null);
    var kp = try decodeDomain(b);
    defer kp.deinit();
    try testing.expectEqual(@as(u32, 3), kp.data.domain_id);
    try testing.expectEqualStrings("production", kp.data.domain_tag);
    // An empty tag stays off the wire: EXPECTED_SPDP (above) has no 0x4014.
}

test "SPDP domain tag longer than 256 bytes is refused on encode and decode" {
    const long_tag: [257]u8 = @splat('t');
    try testing.expectError(error.DomainTagTooLong, spdp.encodeSpdpParticipant(alloc, &.{
        .guid = guid(0xE7, 0xc1),
        .domain_id = 0,
        .domain_tag = &long_tag,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    }));

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(alloc);
    // count 258 (257 + NUL), 4 + 258 = 262, padded to 264.
    try wire.appendSlice(alloc, &.{ 0, 3, 0, 0, 0x14, 0x40, 0x08, 0x01, 0x02, 0x01, 0, 0 });
    try wire.appendSlice(alloc, &long_tag);
    try wire.appendSlice(alloc, &.{ 0, 0, 0, 1, 0, 0, 0 });
    try testing.expectError(error.StringTooLong, decodeDomain(wire.items));
}

test "SPDP: an unterminated domain tag is refused" {
    const unterminated = [_]u8{ 0, 3, 0, 0, 0x14, 0x40, 8, 0, 3, 0, 0, 0, 'a', 'b', 'c', 0, 1, 0, 0, 0 };
    try testing.expectError(error.InvalidString, decodeDomain(&unterminated));
}

test "SPDP: an unknown must-understand parameter drops the announcement; a vendor one does not" {
    const must_understand = [_]u8{ 0, 3, 0, 0, 0x99, 0x40, 4, 0, 0, 0, 0, 0, 1, 0, 0, 0 };
    try testing.expectError(error.UnknownMustUnderstand, decodeDomain(&must_understand));
    // 0x0014 is not PID_DOMAIN_TAG: no must-understand bit, so ignored.
    const ignorable = [_]u8{ 0, 3, 0, 0, 0x14, 0x00, 8, 0, 3, 0, 0, 0, 'a', 'b', 0, 0, 1, 0, 0, 0 };
    var kp = try decodeDomain(&ignorable);
    defer kp.deinit();
    try testing.expectEqualStrings("", kp.data.domain_tag);
    // Vendor-specific (0x8000) with 0x4000 set: the vendor's own numbering.
    const vendor = [_]u8{ 0, 3, 0, 0, 0x99, 0xC0, 4, 0, 0, 0, 0, 0, 1, 0, 0, 0 };
    var kv = try decodeDomain(&vendor);
    kv.deinit();
}

test "SPDP: a repeated domain ID or domain tag drops the announcement" {
    const ids = [_]u8{ 0, 3, 0, 0, 0x0f, 0, 4, 0, 7, 0, 0, 0, 0x0f, 0, 4, 0, 8, 0, 0, 0, 1, 0, 0, 0 };
    try testing.expectError(error.DuplicateParameter, decodeDomain(&ids));
    const tags = [_]u8{
        0,    3,    0, 0,
        0x14, 0x40, 8, 0,
        2,    0,    0, 0,
        'a',  0,    0, 0,
        0x14, 0x40, 8, 0,
        2,    0,    0, 0,
        'b',  0,    0, 0,
        1,    0,    0, 0,
    };
    try testing.expectError(error.DuplicateParameter, decodeDomain(&tags));
}
