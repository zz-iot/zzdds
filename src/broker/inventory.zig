//! An origin inventory cut (docs/design/broker/protocol.md
//! #origin-inventory-barrier-and-future-pipelining): the participant's
//! committed discovery state at one moment, as the encoded OriginRecords an
//! inventory transaction uploads, in inventory order
//! (wire.md#transaction-assembly-without-digests).
//!
//! Each record is an UPSERT of the full native sample last committed: the
//! participant's SPDP sample, and each local endpoint's SEDP sample, with the
//! origin version the sample carries. The cut is immutable: retries of its
//! transaction send these same bytes.

const std = @import("std");
const origin = @import("../discovery/origin.zig");
const sedp = @import("../discovery/sedp.zig");
const header = @import("../rtps/message/header.zig");
const introduction = @import("introduction.zig");
const record = @import("origin_record.zig");

pub const Item = struct {
    key: record.Key,
    revision: u64,
    /// The encoded OriginRecord.
    bytes: []u8,
};

pub const Cut = struct {
    /// In inventory order; the participant's record first.
    items: []Item,
    /// The sum of the records' lengths.
    total_bytes: u64,

    pub fn deinit(self: Cut, alloc: std.mem.Allocator) void {
        for (self.items) |it| alloc.free(it.bytes);
        alloc.free(self.items);
    }
};

pub const Error = error{
    OutOfMemory,
    SequenceTooLong,
    /// A committed sample without an origin version of this incarnation, or
    /// a participant sample that is not a PL_CDR sample: the local state
    /// cannot be advertised as versioned.
    Unversioned,
    /// Two committed endpoints with one GUID.
    DuplicateEntity,
};

/// The cut of the participant `participant_guid` of `incarnation`, whose SPDP
/// sample is `spdp_sample` and whose endpoints committed `endpoints`.
pub fn take(
    alloc: std.mem.Allocator,
    participant_guid: [16]u8,
    incarnation: [16]u8,
    spdp_sample: []const u8,
    endpoints: []const sedp.CommittedEndpoint,
) Error!Cut {
    const items = try alloc.alloc(Item, 1 + endpoints.len);
    var made: usize = 0;
    errdefer {
        for (items[0..made]) |it| alloc.free(it.bytes);
        alloc.free(items);
    }
    const p_version = try sampleVersion(spdp_sample);
    items[0] = try item(alloc, .{
        .participant_guid = participant_guid,
        .incarnation = incarnation,
        .kind = .participant,
        .entity_guid = participant_guid,
    }, p_version, spdp_sample);
    made = 1;
    for (endpoints) |ep| {
        items[made] = try item(alloc, .{
            .participant_guid = participant_guid,
            .incarnation = incarnation,
            .kind = switch (ep.kind) {
                .writer => .writer,
                .reader => .reader,
            },
            .entity_guid = ep.guid,
        }, ep.version, ep.payload.bytes);
        made += 1;
    }
    std.mem.sortUnstable(Item, items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            return a.key.lessThan(b.key);
        }
    }.lessThan);
    var total: u64 = 0;
    for (items, 0..) |it, i| {
        if (i > 0 and items[i - 1].key.eql(it.key)) return error.DuplicateEntity;
        total = std.math.add(u64, total, it.bytes.len) catch return error.SequenceTooLong;
    }
    return .{ .items = items, .total_bytes = total };
}

/// The origin version an SPDP sample carries.
fn sampleVersion(sample: []const u8) Error!?origin.Version {
    const p = introduction.findPayloadParameter(sample, origin.pid) catch return error.Unversioned;
    const found = p orelse return null;
    return origin.Version.decode(found.value, found.endian) catch error.Unversioned;
}

fn item(alloc: std.mem.Allocator, key: record.Key, version: ?origin.Version, sample: []const u8) Error!Item {
    const v = version orelse return error.Unversioned;
    return .{ .key = key, .revision = v.revision, .bytes = try encodeUpsert(alloc, key, v, sample) };
}

/// The encoded UPSERT of `key` at `version`, from its full native `sample`.
pub fn encodeUpsert(alloc: std.mem.Allocator, key: record.Key, version: origin.Version, sample: []const u8) Error![]u8 {
    if (!std.mem.eql(u8, &version.incarnation, &key.incarnation)) return error.Unversioned;
    const encoding: record.DiscoveryEncoding = if (sample.len >= 2 and sample[1] == 0x02) .pl_cdr_be else .pl_cdr_le;
    return record.encode(alloc, .{
        .key = key,
        .revision = version.revision,
        .change = .upsert,
        .encoding = encoding,
        .protocol_version = .{ header.PROTOCOL_VERSION.major, header.PROTOCOL_VERSION.minor },
        .vendor_id = header.VENDOR_ID.bytes,
        .metadata = &record.metadata_full_data,
        .payload = sample,
    });
}

/// The encoded REMOVE of `key` at `version`, without a native sample: its
/// key and version are all there is (wire.md#metadata-values).
pub fn encodeRemove(alloc: std.mem.Allocator, key: record.Key, version: origin.Version) Error![]u8 {
    if (!std.mem.eql(u8, &version.incarnation, &key.incarnation)) return error.Unversioned;
    return record.encode(alloc, .{
        .key = key,
        .revision = version.revision,
        .change = .remove,
        .encoding = .pl_cdr_le,
        .protocol_version = .{ header.PROTOCOL_VERSION.major, header.PROTOCOL_VERSION.minor },
        .vendor_id = header.VENDOR_ID.bytes,
        .metadata = &record.metadata_empty,
        .payload = &.{},
    });
}

/// The version an SPDP sample carries, which must be there.
pub fn participantVersion(sample: []const u8) Error!origin.Version {
    return (try sampleVersion(sample)) orelse error.Unversioned;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const guid_mod = @import("../rtps/guid.zig");
const spdp = @import("../discovery/spdp.zig");
const PayloadRef = @import("../rtps/payload.zig").PayloadRef;

fn guidBytes(g: guid_mod.Guid) [16]u8 {
    return g.prefix.bytes ++ g.entity_id.entity_key ++ [_]u8{g.entity_id.entity_kind};
}

const Fixture = struct {
    clock: origin.Clock,
    prefix: guid_mod.GuidPrefix = .{ .bytes = @splat(0x31) },
    spdp_sample: []u8 = &.{},
    endpoints: std.ArrayList(sedp.CommittedEndpoint) = .empty,

    fn participant(self: *const Fixture) guid_mod.Guid {
        return .{ .prefix = self.prefix, .entity_id = guid_mod.EntityIds.participant };
    }

    fn init(self: *Fixture) !void {
        self.spdp_sample = try spdp.encodeSpdpParticipant(testing.allocator, &.{
            .guid = self.participant(),
            .domain_id = 3,
            .name = "p",
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &.{},
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
            .origin_clock = &self.clock,
        });
    }

    fn add(self: *Fixture, kind: sedp.CommittedEndpoint.Kind, key: u8) !void {
        const g: guid_mod.Guid = .{ .prefix = self.prefix, .entity_id = .{ .entity_key = .{ 0, 0, key }, .entity_kind = if (kind == .writer) 0x02 else 0x07 } };
        const v = self.clock.next();
        const bytes = switch (kind) {
            .writer => try sedp.encodeWriterData(testing.allocator, &.{
                .guid = g,
                .participant_guid = self.participant(),
                .topic_name = "T",
                .type_name = "Ty",
                .qos = .{},
                .type_object = &.{},
                .type_info_cdr = &.{},
                .origin = v,
            }),
            .reader => try sedp.encodeReaderData(testing.allocator, &.{
                .guid = g,
                .participant_guid = self.participant(),
                .topic_name = "T",
                .type_name = "Ty",
                .qos = .{},
                .type_info_cdr = &.{},
                .origin = v,
            }),
        };
        try self.endpoints.append(testing.allocator, .{ .kind = kind, .guid = guidBytes(g), .version = v, .payload = try PayloadRef.owned(testing.allocator, bytes) });
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.spdp_sample);
        for (self.endpoints.items) |e| e.deinit();
        self.endpoints.deinit(testing.allocator);
    }
};

test "a cut holds the participant first, then its endpoints in order, each an upsert of its committed sample" {
    var f: Fixture = .{ .clock = .init(@splat(0x42)) };
    try f.init();
    defer f.deinit();
    // Committed out of order: readers before writers, keys descending.
    try f.add(.reader, 9);
    try f.add(.writer, 7);
    try f.add(.writer, 2);
    try f.add(.reader, 1);
    const pg = guidBytes(f.participant());
    const cut = try take(testing.allocator, pg, f.clock.incarnation, f.spdp_sample, f.endpoints.items);
    defer cut.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 5), cut.items.len);
    const want = [_]struct { record.RecordKind, u8 }{ .{ .participant, 0xc1 }, .{ .writer, 2 }, .{ .writer, 7 }, .{ .reader, 1 }, .{ .reader, 9 } };
    var total: u64 = 0;
    for (cut.items, want) |it, w| {
        try testing.expectEqual(w[0], it.key.kind);
        try testing.expectEqual(w[1], if (w[0] == .participant) it.key.entity_guid[15] else it.key.entity_guid[14]);
        // What the receiver decodes, and accepts.
        const r = try record.decode(it.bytes);
        try testing.expect(r.key.eql(it.key));
        try testing.expectEqual(it.revision, r.revision);
        try testing.expectEqual(record.ChangeKind.upsert, r.change);
        try testing.expectEqualSlices(u8, &header.VENDOR_ID.bytes, &r.vendor_id);
        total += it.bytes.len;
    }
    try testing.expectEqual(total, cut.total_bytes);
    // The participant's revision is the one its sample took first.
    try testing.expectEqual(@as(u64, 1), cut.items[0].revision);
    try testing.expectEqualSlices(u8, f.spdp_sample, (try record.decode(cut.items[0].bytes)).payload);
}

test "a cut refuses unversioned, foreign-incarnation and duplicate entries" {
    var f: Fixture = .{ .clock = .init(@splat(0x43)) };
    try f.init();
    defer f.deinit();
    try f.add(.writer, 1);
    const pg = guidBytes(f.participant());
    const alloc = testing.allocator;
    // Another incarnation.
    try testing.expectError(error.Unversioned, take(alloc, pg, @splat(0x44), f.spdp_sample, f.endpoints.items));
    // An endpoint committed without a version.
    const saved = f.endpoints.items[0].version;
    f.endpoints.items[0].version = null;
    try testing.expectError(error.Unversioned, take(alloc, pg, f.clock.incarnation, f.spdp_sample, f.endpoints.items));
    f.endpoints.items[0].version = saved;
    // A participant sample without one, or not a PL_CDR sample.
    var plain = try spdp.encodeSpdpParticipant(alloc, &.{
        .guid = f.participant(),
        .domain_id = 3,
        .name = "p",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    });
    defer alloc.free(plain);
    try testing.expectError(error.Unversioned, take(alloc, pg, f.clock.incarnation, plain, f.endpoints.items));
    plain[1] = 0x01;
    try testing.expectError(error.Unversioned, take(alloc, pg, f.clock.incarnation, plain, f.endpoints.items));
    // The same endpoint twice.
    const twice = [_]sedp.CommittedEndpoint{ f.endpoints.items[0], f.endpoints.items[0] };
    try testing.expectError(error.DuplicateEntity, take(alloc, pg, f.clock.incarnation, f.spdp_sample, &twice));
    // Nothing leaks when an allocation fails partway.
    try testing.checkAllAllocationFailures(alloc, struct {
        fn run(a: std.mem.Allocator, p: [16]u8, inc: [16]u8, s: []const u8, eps: []const sedp.CommittedEndpoint) !void {
            const c = try take(a, p, inc, s, eps);
            c.deinit(a);
        }
    }.run, .{ pg, f.clock.incarnation, f.spdp_sample, f.endpoints.items });
}
