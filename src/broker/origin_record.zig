//! The broker's OriginRecord (docs/design/broker/wire.md): one committed
//! origin version of a participant, writer or reader, as an inventory or a
//! mutation carries it, with the native discovery sample it describes.
//!
//! A record is the final positional XCDR2 little-endian encoding of
//! `OriginRecord`, without an encapsulation header, aligned from its own first
//! byte. Its padding is zero. `encode` writes it and `decode` reads it back,
//! refusing a record a receiver must not install
//! (wire.md#record-metadata-encoding, coexistence.md#placement).

const std = @import("std");
const wire = @import("wire.zig");
const introduction = @import("introduction.zig");
const origin = @import("../discovery/origin.zig");
const PidTable = @import("../rtps/pid.zig").PidTable;
const ParameterId = @import("../rtps/message/submessage.zig").ParameterId;

const schema = wire.schema;

pub const RecordKind = enum(u16) {
    participant = schema.RECORD_PARTICIPANT,
    writer = schema.RECORD_WRITER,
    reader = schema.RECORD_READER,
};

pub const ChangeKind = enum(u16) {
    upsert = schema.CHANGE_UPSERT,
    remove = schema.CHANGE_REMOVE,
};

pub const DiscoveryEncoding = enum(u16) {
    pl_cdr_le = schema.DISCOVERY_ENCODING_PL_CDR_LE,
    pl_cdr_be = schema.DISCOVERY_ENCODING_PL_CDR_BE,

    /// The encoding an encapsulated native discovery sample declares.
    fn ofPayload(payload: []const u8) ?DiscoveryEncoding {
        if (payload.len < 4 or payload[0] != 0) return null;
        return switch (payload[1]) {
            0x03 => .pl_cdr_le,
            0x02 => .pl_cdr_be,
            else => null,
        };
    }
};

pub const KeyRepresentation = enum(u16) {
    full_data = schema.KEY_REPRESENTATION_FULL_DATA,
    key_only = schema.KEY_REPRESENTATION_KEY_ONLY,
    inline_hash = schema.KEY_REPRESENTATION_INLINE_HASH,
};

/// The entity a record versions.
pub const Key = struct {
    participant_guid: [16]u8,
    incarnation: [16]u8,
    kind: RecordKind,
    /// The participant's own GUID for a participant record.
    entity_guid: [16]u8,

    /// Inventory order (wire.md#transaction-assembly-without-digests):
    /// participant records first, then by participant GUID, incarnation,
    /// record kind and entity GUID, bytes and integers unsigned.
    pub fn lessThan(a: Key, b: Key) bool {
        const a_ep = a.kind != .participant;
        const b_ep = b.kind != .participant;
        if (a_ep != b_ep) return b_ep;
        switch (std.mem.order(u8, &a.participant_guid, &b.participant_guid)) {
            .eq => {},
            else => |o| return o == .lt,
        }
        switch (std.mem.order(u8, &a.incarnation, &b.incarnation)) {
            .eq => {},
            else => |o| return o == .lt,
        }
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        return std.mem.order(u8, &a.entity_guid, &b.entity_guid) == .lt;
    }

    pub fn eql(a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};

/// Where the native sample was published, when it was.
pub const Native = struct {
    writer_guid: [16]u8,
    sequence: i64,
};

pub const Record = struct {
    key: Key,
    revision: u64,
    change: ChangeKind,
    /// Applies to `payload`; a removal without one is little-endian.
    encoding: DiscoveryEncoding,
    protocol_version: [2]u8,
    vendor_id: [2]u8,
    native: ?Native = null,
    /// An encoded MetadataList (`metadata_full_data`, `metadata_empty`, or
    /// one received).
    metadata: []const u8,
    /// The native discovery sample, encapsulation included, unchanged; empty
    /// for a removal the broker client makes without one.
    payload: []const u8,

    pub fn version(self: Record) origin.Version {
        return .{ .incarnation = self.key.incarnation, .revision = self.revision };
    }
};

/// A MetadataList saying that the payload is a full native sample.
pub const metadata_full_data = [_]u8{
    14, 0, 0, 0, // DHEADER: the bytes that follow
    1, 0, 0, 0, // one entry
    @intCast(schema.METADATA_KEY_REPRESENTATION), 0, // tag
    1, 0, // required, then padding
    2,                                             0, 0, 0, // value length
    @intCast(schema.KEY_REPRESENTATION_FULL_DATA), 0,
};

/// A MetadataList with no entries.
pub const metadata_empty = [_]u8{ 4, 0, 0, 0, 0, 0, 0, 0 };

// Offsets of the fixed part. XCDR2 aligns eight-byte members to four.
const off_revision = 52;
const off_change = 60;
const off_encoding = 62;
const off_protocol = 64;
const off_vendor = 66;
const off_writer = 68;
const off_has_sequence = 84;
const off_sequence = 88;
const fixed_len = 96;

const max_metadata = 16384;
const max_payload = 524288;
const max_metadata_entries = 64;

/// The encoded length of `r`.
pub fn encodedLen(r: Record) usize {
    return std.mem.alignForward(usize, fixed_len + 4 + r.metadata.len, 4) + 4 + r.payload.len;
}

/// `r`'s encoding, allocated. `r` is written as given: `decode` is what
/// checks it.
pub fn encode(alloc: std.mem.Allocator, r: Record) error{ OutOfMemory, SequenceTooLong }![]u8 {
    if (r.metadata.len > max_metadata or r.payload.len > max_payload) return error.SequenceTooLong;
    const out = try alloc.alloc(u8, encodedLen(r));
    @memset(out, 0);
    out[0..16].* = r.key.participant_guid;
    out[16..32].* = r.key.incarnation;
    std.mem.writeInt(u16, out[32..34], @backingInt(r.key.kind), .little);
    out[34..50].* = r.key.entity_guid;
    std.mem.writeInt(u64, out[off_revision..][0..8], r.revision, .little);
    std.mem.writeInt(u16, out[off_change..][0..2], @backingInt(r.change), .little);
    std.mem.writeInt(u16, out[off_encoding..][0..2], @backingInt(r.encoding), .little);
    out[off_protocol..][0..2].* = r.protocol_version;
    out[off_vendor..][0..2].* = r.vendor_id;
    if (r.native) |n| {
        out[off_writer..][0..16].* = n.writer_guid;
        out[off_has_sequence] = 1;
        std.mem.writeInt(i64, out[off_sequence..][0..8], n.sequence, .little);
    }
    var at: usize = fixed_len;
    std.mem.writeInt(u32, out[at..][0..4], @intCast(r.metadata.len), .little);
    at += 4;
    @memcpy(out[at..][0..r.metadata.len], r.metadata);
    at = std.mem.alignForward(usize, at + r.metadata.len, 4);
    std.mem.writeInt(u32, out[at..][0..4], @intCast(r.payload.len), .little);
    at += 4;
    @memcpy(out[at..], r.payload);
    return out;
}

pub const DecodeError = error{
    /// Not a well-formed OriginRecord encoding.
    MalformedRecord,
    /// A record kind, change kind or discovery encoding this profile does
    /// not know.
    UnknownKind,
    /// A zero incarnation or revision.
    InvalidVersion,
    /// A native sequence state that is neither absent nor valid.
    InvalidNativeSequence,
    /// A MetadataList that breaks the metadata rules.
    MalformedMetadata,
    /// A required metadata entry this profile does not know.
    UnknownRequiredMetadata,
    /// The native evidence (payload, encoding, key representation, status,
    /// inline QoS, identity or origin version) disagrees with the record
    /// or with itself.
    InconsistentRecord,
};

/// Decodes `bytes`, which the result borrows, and checks it is installable.
pub fn decode(bytes: []const u8) DecodeError!Record {
    if (bytes.len < fixed_len + 4) return error.MalformedRecord;
    const kind = std.enums.fromInt(RecordKind, std.mem.readInt(u16, bytes[32..34], .little)) orelse return error.UnknownKind;
    const change = std.enums.fromInt(ChangeKind, std.mem.readInt(u16, bytes[off_change..][0..2], .little)) orelse return error.UnknownKind;
    const encoding = std.enums.fromInt(DiscoveryEncoding, std.mem.readInt(u16, bytes[off_encoding..][0..2], .little)) orelse return error.UnknownKind;
    if (!allZero(bytes[50..off_revision]) or !allZero(bytes[off_has_sequence + 1 .. off_sequence])) return error.MalformedRecord;
    const has_sequence = switch (bytes[off_has_sequence]) {
        0 => false,
        1 => true,
        else => return error.MalformedRecord,
    };
    var at: usize = fixed_len;
    const metadata = try sequence(bytes, &at, max_metadata);
    const pad_end = std.mem.alignForward(usize, at, 4);
    if (pad_end > bytes.len or !allZero(bytes[at..pad_end])) return error.MalformedRecord;
    at = pad_end;
    const payload = try sequence(bytes, &at, max_payload);
    if (at != bytes.len) return error.MalformedRecord;

    const sequence_number = std.mem.readInt(i64, bytes[off_sequence..][0..8], .little);
    const writer_guid = bytes[off_writer..][0..16].*;
    if (!has_sequence and (sequence_number != 0 or !allZero(&writer_guid))) return error.InvalidNativeSequence;
    if (has_sequence and sequence_number < 0) return error.InvalidNativeSequence;

    const r: Record = .{
        .key = .{
            .participant_guid = bytes[0..16].*,
            .incarnation = bytes[16..32].*,
            .kind = kind,
            .entity_guid = bytes[34..50].*,
        },
        .revision = std.mem.readInt(u64, bytes[off_revision..][0..8], .little),
        .change = change,
        .encoding = encoding,
        .protocol_version = bytes[off_protocol..][0..2].*,
        .vendor_id = bytes[off_vendor..][0..2].*,
        .native = if (has_sequence) .{ .writer_guid = writer_guid, .sequence = sequence_number } else null,
        .metadata = metadata,
        .payload = payload,
    };
    if (!r.version().valid()) return error.InvalidVersion;
    try check(r);
    return r;
}

fn sequence(bytes: []const u8, at: *usize, max: usize) DecodeError![]const u8 {
    if (bytes.len - at.* < 4) return error.MalformedRecord;
    const len = std.mem.readInt(u32, bytes[at.*..][0..4], .little);
    at.* += 4;
    if (len > max or len > bytes.len - at.*) return error.MalformedRecord;
    defer at.* += len;
    return bytes[at.*..][0..len];
}

fn allZero(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0);
}

/// What a record's metadata says, its known entries checked.
const Metadata = struct {
    key_representation: ?KeyRepresentation = null,
    status_info: ?[4]u8 = null,
    inline_qos: ?InlineQos = null,
};

/// A retained inline QoS ParameterList.
const InlineQos = struct {
    list: []const u8,
    endian: std.builtin.Endian,

    fn find(self: InlineQos, pid: u16) DecodeError!?introduction.Parameter {
        return introduction.findParameter(self.list, self.endian, pid) catch error.InconsistentRecord;
    }
};

fn parseMetadata(list: []const u8) DecodeError!Metadata {
    // XCDR2 heads a sequence of structs with its length in bytes.
    if (list.len < 8 or std.mem.readInt(u32, list[0..4], .little) != list.len - 4) return error.MalformedMetadata;
    const count = std.mem.readInt(u32, list[4..8], .little);
    if (count > max_metadata_entries) return error.MalformedMetadata;
    var md: Metadata = .{};
    var at: usize = 8;
    var last_tag: ?u16 = null;
    for (0..count) |_| {
        // Each member aligns to its own size, from the list's first byte.
        const tag_at = std.mem.alignForward(usize, at, 2);
        if (tag_at + 3 > list.len) return error.MalformedMetadata;
        const len_at = std.mem.alignForward(usize, tag_at + 3, 4);
        if (len_at + 4 > list.len) return error.MalformedMetadata;
        if (!allZero(list[at..tag_at]) or !allZero(list[tag_at + 3 .. len_at])) return error.MalformedMetadata;
        const tag = std.mem.readInt(u16, list[tag_at..][0..2], .little);
        const required = switch (list[tag_at + 2]) {
            0 => false,
            1 => true,
            else => return error.MalformedMetadata,
        };
        const len = std.mem.readInt(u32, list[len_at..][0..4], .little);
        at = len_at + 4;
        if (len > list.len - at) return error.MalformedMetadata;
        const value = list[at..][0..len];
        at += len;
        if (last_tag) |t| if (tag <= t) return error.MalformedMetadata;
        last_tag = tag;
        switch (tag) {
            schema.METADATA_KEY_REPRESENTATION => {
                if (!required or len != 2) return error.MalformedMetadata;
                md.key_representation = std.enums.fromInt(KeyRepresentation, std.mem.readInt(u16, value[0..2], .little)) orelse
                    return error.MalformedMetadata;
            },
            schema.METADATA_STATUS_INFO => {
                if (!required or len != 4) return error.MalformedMetadata;
                md.status_info = value[0..4].*;
            },
            schema.METADATA_INLINE_QOS => {
                if (!required or len < 1) return error.MalformedMetadata;
                const endian: std.builtin.Endian = switch (value[0]) {
                    0 => .big,
                    1 => .little,
                    else => return error.MalformedMetadata,
                };
                const qos: InlineQos = .{ .list = value[1..], .endian = endian };
                // Well formed through its sentinel, with nothing after it.
                if (try listLen(qos) != qos.list.len) return error.MalformedMetadata;
                md.inline_qos = qos;
            },
            else => if (required) return error.UnknownRequiredMetadata,
        }
    }
    if (at != list.len) return error.MalformedMetadata;
    return md;
}

/// The length of `qos`'s ParameterList through its sentinel.
fn listLen(qos: InlineQos) DecodeError!usize {
    var at: usize = 0;
    while (true) {
        if (qos.list.len - at < 4) return error.MalformedMetadata;
        const id = std.mem.readInt(u16, qos.list[at..][0..2], qos.endian);
        const len = std.mem.readInt(u16, qos.list[at + 2 ..][0..2], qos.endian);
        at += 4;
        if (id == PidTable.SENTINEL) return at;
        if (len % 4 != 0 or len > qos.list.len - at) return error.MalformedMetadata;
        at += len;
    }
}

/// The record's native evidence agrees with it and with itself.
fn check(r: Record) DecodeError!void {
    const md = try parseMetadata(r.metadata);
    if (r.payload.len == 0 and md.key_representation == null) {
        // A removal the broker client made without a native sample: its key
        // and version are all there is.
        if (r.change != .remove or md.status_info != null or md.inline_qos != null or r.native != null)
            return error.InconsistentRecord;
        return;
    }
    const representation = md.key_representation orelse return error.InconsistentRecord;
    switch (representation) {
        .full_data, .key_only => if (DiscoveryEncoding.ofPayload(r.payload) != r.encoding) return error.InconsistentRecord,
        .inline_hash => {
            if (r.payload.len != 0) return error.InconsistentRecord;
            const qos = md.inline_qos orelse return error.InconsistentRecord;
            const hash = try qos.find(@backingInt(ParameterId.key_hash)) orelse return error.InconsistentRecord;
            if (hash.value.len != 16) return error.InconsistentRecord;
        },
    }
    // Only a full sample installs an endpoint or participant.
    if (r.change == .upsert and representation != .full_data) return error.InconsistentRecord;

    if (md.inline_qos) |qos| {
        if (try qos.find(@backingInt(ParameterId.status_info))) |status| {
            const ours = md.status_info orelse return error.InconsistentRecord;
            if (!std.mem.eql(u8, status.value, &ours)) return error.InconsistentRecord;
        }
        if (try qos.find(origin.pid)) |p| try expectVersion(r, p.value, qos.endian);
    }

    if (representation == .inline_hash) return;
    const guid_pid = if (r.key.kind == .participant) PidTable.PARTICIPANT_GUID else PidTable.ENDPOINT_GUID;
    const guid = introduction.findPayloadParameter(r.payload, guid_pid) catch return error.InconsistentRecord;
    const g = guid orelse return error.InconsistentRecord;
    if (!std.mem.eql(u8, g.value, &r.key.entity_guid)) return error.InconsistentRecord;
    if (representation == .full_data) {
        const p = introduction.findPayloadParameter(r.payload, origin.pid) catch return error.InconsistentRecord;
        // A full zzdds sample carries its version (coexistence.md#placement).
        try expectVersion(r, (p orelse return error.InconsistentRecord).value, g.endian);
    }
}

fn expectVersion(r: Record, value: []const u8, endian: std.builtin.Endian) DecodeError!void {
    const v = origin.Version.decode(value, endian) catch return error.InconsistentRecord;
    if (!std.meta.eql(v, r.version())) return error.InconsistentRecord;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const zidl_cdr = @import("zidl_cdr");

/// The generated decoder's view of `bytes`.
fn generatedView(bytes: []const u8, buf: []u8) !schema.OriginRecord.View {
    @memset(buf[0..4], 0);
    @memcpy(buf[4..][0..bytes.len], bytes);
    var reader: zidl_cdr.CdrReader = .{
        .data = buf[0 .. 4 + bytes.len],
        .pos = 4,
        .byte_order = .little,
        .xcdr_version = .xcdr2,
        .is_pl_cdr = false,
    };
    var view: schema.OriginRecord.View = .{};
    try schema.OriginRecord.deserializeView(&view, &reader, std.mem.Allocator.failing);
    try testing.expectEqual(reader.data.len, reader.pos);
    return view;
}

const test_participant: [16]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 0, 0, 1, 0xc1 };
const test_writer: [16]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 0, 0, 1, 0x03 };
const test_incarnation: [16]u8 = @splat(0x5a);

/// A little SEDP-like sample: PID_ENDPOINT_GUID, then the origin version.
fn testPayload(buf: []u8, guid: [16]u8, guid_pid: u16, version: ?origin.Version, endian: std.builtin.Endian) []const u8 {
    buf[0..4].* = .{ 0, if (endian == .little) 0x03 else 0x02, 0, 0 };
    var at: usize = 4;
    std.mem.writeInt(u16, buf[at..][0..2], guid_pid, endian);
    std.mem.writeInt(u16, buf[at + 2 ..][0..2], 16, endian);
    buf[at + 4 ..][0..16].* = guid;
    at += 20;
    if (version) |v| {
        buf[at..][0..origin.param_len].* = v.encode(endian);
        at += origin.param_len;
    }
    std.mem.writeInt(u16, buf[at..][0..2], PidTable.SENTINEL, endian);
    std.mem.writeInt(u16, buf[at + 2 ..][0..2], 0, endian);
    return buf[0 .. at + 4];
}

fn testRecord(payload: []const u8) Record {
    return .{
        .key = .{ .participant_guid = test_participant, .incarnation = test_incarnation, .kind = .writer, .entity_guid = test_writer },
        .revision = 7,
        .change = .upsert,
        .encoding = .pl_cdr_le,
        .protocol_version = .{ 2, 5 },
        .vendor_id = .{ 0x01, 0x1b },
        .metadata = &metadata_full_data,
        .payload = payload,
    };
}

test "a record encodes as the generated decoder reads it, and decodes back" {
    var pbuf: [128]u8 = undefined;
    var r = testRecord(testPayload(&pbuf, test_writer, PidTable.ENDPOINT_GUID, .{ .incarnation = test_incarnation, .revision = 7 }, .little));
    r.native = .{ .writer_guid = @splat(9), .sequence = 3 };
    const bytes = try encode(testing.allocator, r);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(encodedLen(r), bytes.len);

    var vbuf: [512]u8 = undefined;
    const view = try generatedView(bytes, &vbuf);
    try testing.expectEqualSlices(u8, &test_participant, &view.entity.participant_guid);
    try testing.expectEqualSlices(u8, &test_incarnation, &view.entity.incarnation_id);
    try testing.expectEqual(@as(u16, schema.RECORD_WRITER), view.entity.record_kind);
    try testing.expectEqualSlices(u8, &test_writer, &view.entity.entity_guid);
    try testing.expectEqual(@as(u64, 7), view.origin_revision);
    try testing.expectEqual(@as(u16, schema.CHANGE_UPSERT), view.change_kind);
    try testing.expectEqual(@as(u16, schema.DISCOVERY_ENCODING_PL_CDR_LE), view.discovery_encoding);
    try testing.expectEqualSlices(u8, &.{ 2, 5 }, view.origin_protocol_version.bytes);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x1b }, view.origin_vendor_id.bytes);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(9)), &view.native_writer_guid);
    try testing.expect(view.has_native_sequence);
    try testing.expectEqual(@as(i64, 3), view.native_sequence);
    try testing.expectEqualSlices(u8, &metadata_full_data, view.change_metadata.bytes);
    try testing.expectEqualSlices(u8, r.payload, view.discovery_payload.bytes);

    const back = try decode(bytes);
    try testing.expect(back.key.eql(r.key));
    try testing.expectEqual(r.revision, back.revision);
    try testing.expectEqual(r.change, back.change);
    try testing.expectEqual(r.encoding, back.encoding);
    try testing.expectEqual(r.protocol_version, back.protocol_version);
    try testing.expectEqual(r.vendor_id, back.vendor_id);
    try testing.expectEqual(r.native.?, back.native.?);
    try testing.expectEqualSlices(u8, r.metadata, back.metadata);
    try testing.expectEqualSlices(u8, r.payload, back.payload);
}

/// `list` reads, whole, as the generated MetadataList.
fn expectGeneratedMetadataList(list: []const u8) !void {
    var buf: [64]u8 = undefined;
    @memset(buf[0..4], 0);
    @memcpy(buf[4..][0..list.len], list);
    var reader: zidl_cdr.CdrReader = .{
        .data = buf[0 .. 4 + list.len],
        .pos = 4,
        .byte_order = .little,
        .xcdr_version = .xcdr2,
        .is_pl_cdr = false,
    };
    var view: schema.MetadataList.View = .{};
    try schema.MetadataList.deserializeView(&view, &reader, testing.allocator);
    defer view.deinit(testing.allocator);
    try testing.expectEqual(reader.data.len, reader.pos);
}

test "the canned metadata lists read as the generated MetadataList" {
    try expectGeneratedMetadataList(&metadata_full_data);
    try expectGeneratedMetadataList(&metadata_empty);
    const md = try parseMetadata(&metadata_full_data);
    try testing.expectEqual(KeyRepresentation.full_data, md.key_representation.?);
    try testing.expectEqual(@as(?KeyRepresentation, null), (try parseMetadata(&metadata_empty)).key_representation);
}

test "a record decodes only with zero padding, known kinds, a valid version and valid native sequence state" {
    var pbuf: [128]u8 = undefined;
    const r = testRecord(testPayload(&pbuf, test_writer, PidTable.ENDPOINT_GUID, .{ .incarnation = test_incarnation, .revision = 7 }, .little));
    const good = try encode(testing.allocator, r);
    defer testing.allocator.free(good);
    _ = try decode(good);
    var bad: [512]u8 = undefined;
    const Case = struct { at: usize, byte: u8, err: DecodeError };
    for ([_]Case{
        .{ .at = 50, .byte = 1, .err = error.MalformedRecord }, // padding before the revision
        .{ .at = 85, .byte = 1, .err = error.MalformedRecord }, // padding after the flag
        .{ .at = off_has_sequence, .byte = 2, .err = error.MalformedRecord },
        .{ .at = 32, .byte = 4, .err = error.UnknownKind },
        .{ .at = off_change, .byte = 3, .err = error.UnknownKind },
        .{ .at = off_encoding, .byte = 3, .err = error.UnknownKind },
        .{ .at = off_sequence, .byte = 1, .err = error.InvalidNativeSequence }, // a sequence while absent
        .{ .at = off_writer, .byte = 1, .err = error.InvalidNativeSequence }, // a writer while absent
    }) |c| {
        @memcpy(bad[0..good.len], good);
        bad[c.at] = c.byte;
        try testing.expectError(c.err, decode(bad[0..good.len]));
    }
    // A zero revision or incarnation.
    @memcpy(bad[0..good.len], good);
    @memset(bad[off_revision..][0..8], 0);
    try testing.expectError(error.InvalidVersion, decode(bad[0..good.len]));
    @memcpy(bad[0..good.len], good);
    @memset(bad[16..32], 0);
    try testing.expectError(error.InvalidVersion, decode(bad[0..good.len]));
    // A negative native sequence.
    var neg = r;
    neg.native = .{ .writer_guid = @splat(9), .sequence = -1 };
    const n = try encode(testing.allocator, neg);
    defer testing.allocator.free(n);
    try testing.expectError(error.InvalidNativeSequence, decode(n));
    // Truncated, trailing, or a length past the end.
    try testing.expectError(error.MalformedRecord, decode(good[0 .. good.len - 1]));
    @memcpy(bad[0..good.len], good);
    bad[good.len] = 0;
    try testing.expectError(error.MalformedRecord, decode(bad[0 .. good.len + 1]));
    try testing.expectError(error.MalformedRecord, decode(good[0..fixed_len]));
}

test "a full sample's identity and origin version must agree with its record" {
    const v: origin.Version = .{ .incarnation = test_incarnation, .revision = 7 };
    const Case = struct { payload: []const u8, ok: bool };
    var other_guid = test_writer;
    other_guid[15] = 0x04;
    var bufs: [6][128]u8 = undefined;
    const cases = [_]Case{
        .{ .payload = testPayload(&bufs[0], test_writer, PidTable.ENDPOINT_GUID, v, .little), .ok = true },
        .{ .payload = testPayload(&bufs[1], test_writer, PidTable.ENDPOINT_GUID, v, .big), .ok = false }, // declared little-endian
        .{ .payload = testPayload(&bufs[2], other_guid, PidTable.ENDPOINT_GUID, v, .little), .ok = false },
        .{ .payload = testPayload(&bufs[3], test_writer, PidTable.ENDPOINT_GUID, null, .little), .ok = false },
        .{ .payload = testPayload(&bufs[4], test_writer, PidTable.ENDPOINT_GUID, .{ .incarnation = test_incarnation, .revision = 8 }, .little), .ok = false },
        .{ .payload = testPayload(&bufs[5], test_writer, PidTable.PARTICIPANT_GUID, v, .little), .ok = false },
    };
    for (cases) |c| {
        const bytes = try encode(testing.allocator, testRecord(c.payload));
        defer testing.allocator.free(bytes);
        if (c.ok) _ = try decode(bytes) else try testing.expectError(error.InconsistentRecord, decode(bytes));
    }
    // A big-endian sample declared big-endian is fine.
    var be = testRecord(testPayload(&bufs[1], test_writer, PidTable.ENDPOINT_GUID, v, .big));
    be.encoding = .pl_cdr_be;
    const bytes = try encode(testing.allocator, be);
    defer testing.allocator.free(bytes);
    _ = try decode(bytes);
    // A participant record names its participant.
    var p = testRecord(testPayload(&bufs[0], test_participant, PidTable.PARTICIPANT_GUID, v, .little));
    p.key.kind = .participant;
    p.key.entity_guid = test_participant;
    const pb = try encode(testing.allocator, p);
    defer testing.allocator.free(pb);
    _ = try decode(pb);
}

/// A MetadataList of `entries`, each (tag, required, value).
fn testMetadata(buf: []u8, entries: []const struct { u16, bool, []const u8 }) []const u8 {
    @memset(buf, 0);
    std.mem.writeInt(u32, buf[4..8], @intCast(entries.len), .little);
    var at: usize = 8;
    for (entries) |e| {
        at = std.mem.alignForward(usize, at, 2);
        std.mem.writeInt(u16, buf[at..][0..2], e[0], .little);
        buf[at + 2] = @intFromBool(e[1]);
        at = std.mem.alignForward(usize, at + 3, 4);
        std.mem.writeInt(u32, buf[at..][0..4], @intCast(e[2].len), .little);
        at += 4;
        @memcpy(buf[at..][0..e[2].len], e[2]);
        at += e[2].len;
    }
    std.mem.writeInt(u32, buf[0..4], @intCast(at - 4), .little);
    return buf[0..at];
}

test "metadata entries are sorted singletons, known ones required and well formed, unknown required ones refused" {
    const full = [_]u8{ 1, 0 };
    const key_only = [_]u8{ 2, 0 };
    const status = [_]u8{ 0, 0, 0, 3 };
    var buf: [128]u8 = undefined;
    const E = struct { u16, bool, []const u8 };
    try testing.expectEqual(KeyRepresentation.key_only, (try parseMetadata(testMetadata(&buf, &[_]E{.{ 1, true, &key_only }}))).key_representation.?);
    // Unknown optional entries are kept and skipped, wherever they sort.
    _ = try parseMetadata(testMetadata(&buf, &[_]E{ .{ 1, true, &full }, .{ 9, false, "abc" }, .{ 10, false, "" } }));
    const Case = struct { entries: []const E, err: DecodeError };
    for ([_]Case{
        .{ .entries = &.{ .{ 1, true, &full }, .{ 1, true, &full } }, .err = error.MalformedMetadata }, // duplicate
        .{ .entries = &.{ .{ 2, true, &status }, .{ 1, true, &full } }, .err = error.MalformedMetadata }, // unsorted
        .{ .entries = &.{.{ 1, false, &full }}, .err = error.MalformedMetadata }, // known, not required
        .{ .entries = &.{.{ 1, true, "\x01" }}, .err = error.MalformedMetadata }, // wrong length
        .{ .entries = &.{.{ 1, true, "\x04\x00" }}, .err = error.MalformedMetadata }, // unknown representation
        .{ .entries = &.{.{ 2, true, "\x00\x00\x00" }}, .err = error.MalformedMetadata },
        .{ .entries = &.{.{ 3, true, "" }}, .err = error.MalformedMetadata }, // no selector
        .{ .entries = &.{.{ 3, true, "\x02\x01\x00\x00\x00" }}, .err = error.MalformedMetadata }, // bad selector
        .{ .entries = &.{.{ 3, true, "\x01\x01\x00\x00\x00\x00" }}, .err = error.MalformedMetadata }, // past the sentinel
        .{ .entries = &.{.{ 3, true, "\x01\x05\x00\x08\x00" }}, .err = error.MalformedMetadata }, // no sentinel
        .{ .entries = &.{.{ 9, true, "abc" }}, .err = error.UnknownRequiredMetadata },
    }) |c| try testing.expectError(c.err, parseMetadata(testMetadata(&buf, c.entries)));
    // The required flag is a boolean, and padding is zero.
    var raw: [18]u8 = undefined;
    @memcpy(&raw, testMetadata(&buf, &[_]E{.{ 1, true, &full }}));
    raw[10] = 2;
    try testing.expectError(error.MalformedMetadata, parseMetadata(&raw));
    raw[10] = 1;
    raw[11] = 1;
    try testing.expectError(error.MalformedMetadata, parseMetadata(&raw));
    // Padding between entries is zero too: after a three-byte value, the
    // next tag aligns past one padding byte.
    var two: [28]u8 = undefined;
    @memcpy(&two, testMetadata(&buf, &[_]E{ .{ 9, false, "abc" }, .{ 10, false, "" } }));
    _ = try parseMetadata(&two);
    two[19] = 1;
    try testing.expectError(error.MalformedMetadata, parseMetadata(&two));
    // A DHEADER that disagrees, a count past what is there, past the limit,
    // or bytes left over.
    try testing.expectError(error.MalformedMetadata, parseMetadata(&.{ 5, 0, 0, 0, 0, 0, 0, 0 }));
    try testing.expectError(error.MalformedMetadata, parseMetadata(&.{ 4, 0, 0, 0, 2, 0, 0, 0 }));
    try testing.expectError(error.MalformedMetadata, parseMetadata(&.{ 4, 0, 0, 0, 65, 0, 0, 0 }));
    try testing.expectError(error.MalformedMetadata, parseMetadata(&.{ 5, 0, 0, 0, 0, 0, 0, 0, 0 }));
    try testing.expectError(error.MalformedMetadata, parseMetadata(&.{ 0, 0, 0, 0 }));
}

test "a removal is installable as a key-only or key-hash sample whose status and version agree, or as a bare key" {
    const v: origin.Version = .{ .incarnation = test_incarnation, .revision = 9 };
    var pbuf: [128]u8 = undefined;
    const key_only = testPayload(&pbuf, test_writer, PidTable.ENDPOINT_GUID, null, .little);
    var mbuf: [256]u8 = undefined;
    const E = struct { u16, bool, []const u8 };
    // Inline QoS: big-endian selector 0, then STATUS_INFO, the version and a sentinel.
    const status = [_]u8{ 0, 0, 0, 3 };
    var qos: [64]u8 = undefined;
    qos[0] = 0;
    std.mem.writeInt(u16, qos[1..3], @backingInt(ParameterId.status_info), .big);
    std.mem.writeInt(u16, qos[3..5], 4, .big);
    qos[5..9].* = status;
    qos[9..][0..origin.param_len].* = v.encode(.big);
    const sentinel_at = 9 + origin.param_len;
    qos[sentinel_at..][0..4].* = .{ 0, 1, 0, 0 };
    const inline_qos = qos[0 .. sentinel_at + 4];

    var r = testRecord(key_only);
    r.change = .remove;
    r.revision = 9;
    r.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x02\x00" }, .{ 2, true, &status }, .{ 3, true, inline_qos } });
    {
        const bytes = try encode(testing.allocator, r);
        defer testing.allocator.free(bytes);
        _ = try decode(bytes);
    }
    // A key-only sample cannot install an upsert.
    {
        var u = r;
        u.change = .upsert;
        const bytes = try encode(testing.allocator, u);
        defer testing.allocator.free(bytes);
        try testing.expectError(error.InconsistentRecord, decode(bytes));
    }
    // The inline version disagrees with the record.
    {
        var w = r;
        w.revision = 10;
        const bytes = try encode(testing.allocator, w);
        defer testing.allocator.free(bytes);
        try testing.expectError(error.InconsistentRecord, decode(bytes));
    }
    // Inline STATUS_INFO without the STATUS_INFO entry, or disagreeing with it.
    {
        var w = r;
        w.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x02\x00" }, .{ 3, true, inline_qos } });
        const bytes = try encode(testing.allocator, w);
        defer testing.allocator.free(bytes);
        try testing.expectError(error.InconsistentRecord, decode(bytes));
        w.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x02\x00" }, .{ 2, true, "\x00\x00\x00\x01" }, .{ 3, true, inline_qos } });
        const b2 = try encode(testing.allocator, w);
        defer testing.allocator.free(b2);
        try testing.expectError(error.InconsistentRecord, decode(b2));
    }
    // Key hash only: empty payload, one 16-byte hash inline.
    {
        var hq: [32]u8 = undefined;
        hq[0] = 1;
        std.mem.writeInt(u16, hq[1..3], @backingInt(ParameterId.key_hash), .little);
        std.mem.writeInt(u16, hq[3..5], 16, .little);
        hq[5..21].* = test_writer;
        hq[21..25].* = .{ 1, 0, 0, 0 };
        var h = r;
        h.payload = &.{};
        h.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x03\x00" }, .{ 3, true, hq[0..25] } });
        const bytes = try encode(testing.allocator, h);
        defer testing.allocator.free(bytes);
        _ = try decode(bytes);
        // Without the hash.
        h.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x03\x00" }, .{ 3, true, "\x01\x01\x00\x00\x00" } });
        const b2 = try encode(testing.allocator, h);
        defer testing.allocator.free(b2);
        try testing.expectError(error.InconsistentRecord, decode(b2));
        // With a payload.
        h.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x03\x00" }, .{ 3, true, hq[0..25] } });
        h.payload = key_only;
        const b3 = try encode(testing.allocator, h);
        defer testing.allocator.free(b3);
        try testing.expectError(error.InconsistentRecord, decode(b3));
    }
    // A bare removal: no payload, an empty list, no native state.
    {
        var b = r;
        b.payload = &.{};
        b.metadata = &metadata_empty;
        const bytes = try encode(testing.allocator, b);
        defer testing.allocator.free(bytes);
        _ = try decode(bytes);
        b.change = .upsert;
        const b2 = try encode(testing.allocator, b);
        defer testing.allocator.free(b2);
        try testing.expectError(error.InconsistentRecord, decode(b2));
        b.change = .remove;
        b.native = .{ .writer_guid = @splat(1), .sequence = 1 };
        const b3 = try encode(testing.allocator, b);
        defer testing.allocator.free(b3);
        try testing.expectError(error.InconsistentRecord, decode(b3));
    }
    // A payload without a key representation.
    {
        var w = r;
        w.metadata = &metadata_empty;
        const bytes = try encode(testing.allocator, w);
        defer testing.allocator.free(bytes);
        try testing.expectError(error.InconsistentRecord, decode(bytes));
    }
}

test "inventory order puts participants first, then sorts by participant, incarnation, kind and entity" {
    const p = Key{ .participant_guid = @splat(9), .incarnation = @splat(9), .kind = .participant, .entity_guid = @splat(9) };
    var w = Key{ .participant_guid = @splat(1), .incarnation = @splat(1), .kind = .writer, .entity_guid = @splat(1) };
    try testing.expect(p.lessThan(w));
    try testing.expect(!w.lessThan(p));
    var r = w;
    r.kind = .reader;
    try testing.expect(w.lessThan(r));
    r.participant_guid[15] = 0; // a lower participant sorts first despite its kind
    try testing.expect(r.lessThan(w));
    r = w;
    r.incarnation[0] = 0;
    r.kind = .reader;
    try testing.expect(r.lessThan(w));
    var w2 = w;
    w2.entity_guid[0] = 2;
    try testing.expect(w.lessThan(w2));
    try testing.expect(!w.lessThan(w));
    w.entity_guid[0] = 0xff;
    try testing.expect(w2.lessThan(w));
}

fn testGuid(g: anytype) [16]u8 {
    return g.prefix.bytes ++ g.entity_id.entity_key ++ [_]u8{g.entity_id.entity_kind};
}

test "real SPDP and SEDP samples make records that decode" {
    const alloc = testing.allocator;
    const spdp = @import("../discovery/spdp.zig");
    const sedp = @import("../discovery/sedp.zig");
    const guid_mod = @import("../rtps/guid.zig");
    const prefix: guid_mod.GuidPrefix = .{ .bytes = @splat(0x25) };
    const participant: guid_mod.Guid = .{ .prefix = prefix, .entity_id = guid_mod.EntityIds.participant };
    const writer: guid_mod.Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    var clock = origin.Clock.init(test_incarnation);
    const p_payload = try spdp.encodeSpdpParticipant(alloc, &.{
        .guid = participant,
        .domain_id = 7,
        .name = "p",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .origin_clock = &clock,
    });
    defer alloc.free(p_payload);
    const w_version = clock.next();
    const w_payload = try sedp.encodeWriterData(alloc, &.{
        .guid = writer,
        .participant_guid = participant,
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
        .origin = w_version,
    });
    defer alloc.free(w_payload);

    const key: Key = .{ .participant_guid = testGuid(participant), .incarnation = test_incarnation, .kind = .participant, .entity_guid = testGuid(participant) };
    const records = [_]Record{
        .{ .key = key, .revision = 1, .change = .upsert, .encoding = .pl_cdr_le, .protocol_version = .{ 2, 5 }, .vendor_id = .{ 1, 0x1b }, .metadata = &metadata_full_data, .payload = p_payload },
        .{
            .key = .{ .participant_guid = key.participant_guid, .incarnation = test_incarnation, .kind = .writer, .entity_guid = testGuid(writer) },
            .revision = w_version.revision,
            .change = .upsert,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = &metadata_full_data,
            .payload = w_payload,
        },
        .{
            .key = .{ .participant_guid = key.participant_guid, .incarnation = test_incarnation, .kind = .writer, .entity_guid = testGuid(writer) },
            .revision = w_version.revision + 1,
            .change = .remove,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = &metadata_empty,
            .payload = &.{},
        },
    };
    for (records) |r| {
        const bytes = try encode(alloc, r);
        defer alloc.free(bytes);
        const back = try decode(bytes);
        try testing.expect(back.key.eql(r.key));
        try testing.expectEqualSlices(u8, r.payload, back.payload);
    }
    // A participant sample cannot stand for the writer, nor a stale revision for either.
    var wrong = records[1];
    wrong.payload = p_payload;
    const wb = try encode(alloc, wrong);
    defer alloc.free(wb);
    try testing.expectError(error.InconsistentRecord, decode(wb));
    var stale = records[0];
    stale.revision = 2;
    const sb = try encode(alloc, stale);
    defer alloc.free(sb);
    try testing.expectError(error.InconsistentRecord, decode(sb));
}

test "malformed native evidence is inconsistent, and oversized sequences are refused" {
    const alloc = testing.allocator;
    var pbuf: [128]u8 = undefined;
    const v: origin.Version = .{ .incarnation = test_incarnation, .revision = 7 };
    const good = testPayload(&pbuf, test_writer, PidTable.ENDPOINT_GUID, v, .little);
    // A ParameterList that runs past its payload.
    var broken: [128]u8 = undefined;
    @memcpy(broken[0..good.len], good);
    std.mem.writeInt(u16, broken[6..8], 200, .little);
    // A version parameter of the wrong length.
    var short: [128]u8 = undefined;
    @memcpy(short[0..good.len], good);
    std.mem.writeInt(u16, short[26..28], 20, .little);
    // Neither encapsulation.
    var raw: [128]u8 = undefined;
    @memcpy(raw[0..good.len], good);
    raw[1] = 0x01;
    for ([_][]const u8{ broken[0..good.len], short[0..good.len], raw[0..good.len] }) |payload| {
        const bytes = try encode(alloc, testRecord(payload));
        defer alloc.free(bytes);
        try testing.expectError(error.InconsistentRecord, decode(bytes));
    }
    // A key hash of the wrong length.
    var mbuf: [128]u8 = undefined;
    const E = struct { u16, bool, []const u8 };
    var h = testRecord(&.{});
    h.change = .remove;
    h.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x03\x00" }, .{ 3, true, "\x01\x70\x00\x04\x00\x01\x02\x03\x04\x01\x00\x00\x00" } });
    const hb = try encode(alloc, h);
    defer alloc.free(hb);
    try testing.expectError(error.InconsistentRecord, decode(hb));
    // An inline list holding a malformed version.
    var q = testRecord(good);
    q.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x01\x00" }, .{ 3, true, "\x01\x03\x80\x04\x00\x00\x00\x00\x00\x01\x00\x00\x00" } });
    const qb = try encode(alloc, q);
    defer alloc.free(qb);
    try testing.expectError(error.InconsistentRecord, decode(qb));
    // Sequences past the schema's bounds are neither written nor read.
    const big = try alloc.alloc(u8, max_payload + 1);
    defer alloc.free(big);
    try testing.expectError(error.SequenceTooLong, encode(alloc, testRecord(big)));
    var m = testRecord(good);
    m.metadata = big[0 .. max_metadata + 1];
    try testing.expectError(error.SequenceTooLong, encode(alloc, m));
    const bytes = try encode(alloc, testRecord(good));
    defer alloc.free(bytes);
    var over: [512]u8 = undefined;
    @memcpy(over[0..bytes.len], bytes);
    std.mem.writeInt(u32, over[fixed_len..][0..4], max_metadata + 1, .little);
    try testing.expectError(error.MalformedRecord, decode(over[0..bytes.len]));
    // Nonzero padding after the metadata.
    var odd = testRecord(good);
    odd.metadata = testMetadata(&mbuf, &[_]E{ .{ 1, true, "\x01\x00" }, .{ 9, false, "a" } });
    const ob = try encode(alloc, odd);
    defer alloc.free(ob);
    _ = try decode(ob);
    @memcpy(over[0..ob.len], ob);
    over[fixed_len + 4 + odd.metadata.len] = 1;
    try testing.expectError(error.MalformedRecord, decode(over[0..ob.len]));
}
