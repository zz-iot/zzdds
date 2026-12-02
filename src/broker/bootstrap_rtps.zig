//! RTPS carriage for broker bootstrap (protocol.md "SPDP-based broker
//! service establishment"): directed SPDP samples carrying the service
//! request or offer in inline QoS, and Frames on the predefined introduction
//! endpoints. Builds and recognises those messages; sends and receives
//! nothing itself.
//!
//! The service parameters and introduction endpoints are zzdds vendor
//! extensions, so only messages from the zzdds vendor ID are recognised.
//! Bootstrap is unfragmented: DATA_FRAG for these endpoints is ignored.

const std = @import("std");
const intro = @import("introduction.zig");
const guid_mod = @import("../rtps/guid.zig");
const header_mod = @import("../rtps/message/header.zig");
const builder_mod = @import("../rtps/message/builder.zig");
const parser = @import("../rtps/message/parser.zig");
const sub = @import("../rtps/message/submessage.zig");
const SequenceNumber = @import("../rtps/sequence_number.zig").SequenceNumber;

const GuidPrefix = guid_mod.GuidPrefix;
const EntityId = guid_mod.EntityId;
const EntityIds = guid_mod.EntityIds;

pub const introduction_writer: EntityId = .{ .entity_key = intro.introduction_writer[0..3].*, .entity_kind = intro.introduction_writer[3] };
pub const introduction_reader: EntityId = .{ .entity_key = intro.introduction_reader[0..3].*, .entity_kind = intro.introduction_reader[3] };

const rtps_header_len = 20;
const info_dst_len = 4 + 12;
/// Submessage header, extraFlags, octetsToInlineQos, reader and writer
/// entity IDs and the sequence number.
const data_fixed_len = 4 + 20;
const sentinel_len = 4;

/// What an introduction message adds around its Frame: the broker's
/// `reply_overhead_bytes` when it sends with `writeIntroduction`.
pub const introduction_overhead = rtps_header_len + info_dst_len + data_fixed_len;

pub const WriteError = error{ NoSpaceLeft, Unaligned };

/// The length of a bootstrap message with `params_len` bytes of inline QoS
/// parameters and a `payload_len`-byte payload, or why there is none: a
/// payload or parameters not 4-aligned, or more than one DATA carries.
pub fn messageLen(params_len: usize, payload_len: usize) WriteError!usize {
    if (payload_len % 4 != 0 or params_len % 4 != 0) return error.Unaligned;
    const content = data_fixed_len - 4 + (if (params_len != 0) params_len + sentinel_len else 0) +| payload_len;
    if (content > std.math.maxInt(u16)) return error.NoSpaceLeft;
    return rtps_header_len + info_dst_len + 4 + content;
}

/// The RTPS message for a directed SPDP sample: INFO_DST to `destination`
/// (unknown while the broker's prefix is not known), then DATA from the
/// SPDP participant writer whose inline QoS is `params` and whose
/// serialized payload is the canonical `sample`. `params` holds encoded
/// little-endian parameters without the sentinel, as
/// `intro.writeParameter(.., .little, ..)` writes them.
pub fn writeDirectedSpdp(out: []u8, sender: GuidPrefix, destination: GuidPrefix, sn: SequenceNumber, params: []const u8, sample: []const u8) WriteError![]u8 {
    return write(out, sender, destination, .{
        .reader_entity_id = EntityIds.spdp_builtin_participant_reader,
        .writer_entity_id = EntityIds.spdp_builtin_participant_writer,
        .writer_sn = sn,
        .inline_qos_params = params,
    }, sample);
}

/// The RTPS message for a bootstrap Frame: INFO_DST to `destination`, then
/// DATA from the introduction writer to the introduction reader with the
/// Frame as its serialized payload.
pub fn writeIntroduction(out: []u8, sender: GuidPrefix, destination: GuidPrefix, sn: SequenceNumber, frame: []const u8) WriteError![]u8 {
    return write(out, sender, destination, .{
        .reader_entity_id = introduction_reader,
        .writer_entity_id = introduction_writer,
        .writer_sn = sn,
    }, frame);
}

fn write(out: []u8, sender: GuidPrefix, destination: GuidPrefix, params: builder_mod.MessageBuilder.DataParams, payload: []const u8) WriteError![]u8 {
    const len = try messageLen(params.inline_qos_params.len, payload.len);
    if (out.len < len) return error.NoSpaceLeft;
    const head = len - payload.len;
    var b = builder_mod.MessageBuilder.init(out[0..head], sender);
    b.addInfoDst(destination);
    b.addData(params, payload);
    std.debug.assert(b.totalLen() == head + payload.len);
    @memcpy(out[head..][0..payload.len], payload);
    return out[0 .. head + payload.len];
}

/// Whether a DATA from the SPDP writer, in a message from `vendor`, is a
/// broker service introduction (a directed request or offer). Ordinary SPDP
/// must not install one as a discovered participant: the broker exchange
/// owns it (protocol.md "Common structure").
pub fn isServiceIntroduction(vendor: header_mod.VendorId, d: sub.DataSubmessage) bool {
    if (!vendor.eql(header_mod.VENDOR_ID)) return false;
    const qos = d.inline_qos orelse return false;
    // The raw list, not `qos.params`: that stops at the caller's slots.
    const endian: std.builtin.Endian = if (d.isLittleEndian()) .little else .big;
    var at: usize = 0;
    while (qos.raw.len - at >= 4) {
        const id = std.mem.readInt(u16, qos.raw[at..][0..2], endian);
        if (id == intro.pid_request or id == intro.pid_offer) return true;
        const len = std.mem.readInt(u16, qos.raw[at + 2 ..][0..2], endian);
        at += 4 + std.mem.alignForward(usize, len, 4);
        if (at > qos.raw.len) break;
    }
    return false;
}

pub const Spdp = struct {
    sender: GuidPrefix,
    /// The inline QoS ParameterList through its sentinel, and its order.
    inline_qos: []const u8,
    endian: std.builtin.Endian,
    /// The service request (0x8005) or offer (0x8006) within it.
    kind: enum { request, offer },
    parameter: intro.Parameter,
    /// The canonical SPDP sample, encapsulation included.
    sample: []const u8,
    /// This sample's share of the message: its DATA submessage and what
    /// precedes it since the previous recognised one.
    credit: usize,
};

pub const Introduction = struct {
    sender: GuidPrefix,
    /// The serialized payload: a Frame, not yet through `wire.preflight`.
    frame: []const u8,
    credit: usize,
};

pub const Received = union(enum) {
    spdp: Spdp,
    introduction: Introduction,
};

/// Walks one received RTPS message for its bootstrap samples addressed to
/// `local` (by INFO_DST, or to no one in particular). Anything else in the
/// message is skipped; a malformed remainder ends the walk.
pub const Reader = struct {
    it: parser.MessageIterator,
    local: GuidPrefix,
    sender: GuidPrefix,
    vendor: header_mod.VendorId,
    addressed: bool = true,
    credited: usize = 0,

    pub fn init(message: []const u8, local: GuidPrefix) error{Invalid}!Reader {
        const it = parser.MessageIterator.init(message) catch return error.Invalid;
        return .{ .it = it, .local = local, .sender = it.header.guid_prefix, .vendor = it.header.vendor_id };
    }

    pub fn next(self: *Reader) ?Received {
        while (true) {
            // Only the raw inline QoS is read, so no per-parameter slots.
            const sm = (self.it.next(&.{}) catch return null) orelse return null;
            switch (sm) {
                .info_dst => |d| self.addressed = d.guid_prefix.eql(GuidPrefix.unknown) or d.guid_prefix.eql(self.local),
                .info_src => |s| {
                    self.sender = s.guid_prefix;
                    self.vendor = .{ .bytes = s.vendor_id };
                },
                .data => |d| if (self.recognise(d)) |r| return r,
                else => {},
            }
        }
    }

    fn recognise(self: *Reader, d: sub.DataSubmessage) ?Received {
        if (!self.addressed or !self.vendor.eql(header_mod.VENDOR_ID)) return null;
        // Replies go back by INFO_DST to the sender, so it must be someone.
        if (self.sender.eql(self.local) or self.sender.eql(GuidPrefix.unknown)) return null;
        if (!d.hasData() or d.isKey()) return null;
        if (d.writer_entity_id.eql(EntityIds.spdp_builtin_participant_writer) and
            (d.reader_entity_id.eql(EntityIds.spdp_builtin_participant_reader) or d.reader_entity_id.eql(EntityIds.unknown)))
        {
            const qos = d.inline_qos orelse return null;
            const endian: std.builtin.Endian = if (d.isLittleEndian()) .little else .big;
            const request = intro.findParameter(qos.raw, endian, intro.pid_request) catch return null;
            const offer = intro.findParameter(qos.raw, endian, intro.pid_offer) catch return null;
            if ((request == null) == (offer == null)) return null;
            return .{ .spdp = .{
                .sender = self.sender,
                .inline_qos = qos.raw,
                .endian = endian,
                .kind = if (request != null) .request else .offer,
                .parameter = request orelse offer.?,
                .sample = d.serialized_payload,
                .credit = self.credit(),
            } };
        }
        if (d.writer_entity_id.eql(introduction_writer) and
            (d.reader_entity_id.eql(introduction_reader) or d.reader_entity_id.eql(EntityIds.unknown)))
        {
            return .{ .introduction = .{ .sender = self.sender, .frame = d.serialized_payload, .credit = self.credit() } };
        }
        return null;
    }

    fn credit(self: *Reader) usize {
        defer self.credited = self.it.pos;
        return self.it.pos - self.credited;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const wire = @import("wire.zig");
const schema = wire.schema;

const client_prefix: GuidPrefix = .{ .bytes = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 } };
const broker_prefix: GuidPrefix = .{ .bytes = .{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27 } };

fn requestParam(buf: []u8) ![]u8 {
    const value: schema.ServiceRequestContext = .{
        .descriptor_version = intro.descriptor_version,
        .service_kind = intro.broker_discovery,
        .admission_attempt = @splat(1),
        .client_nonce = @splat(2),
    };
    return intro.writeParameter(buf, .little, intro.pid_request, value);
}

test "a directed SPDP request reads back as written, with the whole message as credit" {
    var param: [64]u8 = undefined;
    const p = try requestParam(&param);
    const sample = [_]u8{ 0, 3, 0, 0, 1, 0, 0, 0 };
    var buf: [256]u8 = undefined;
    const msg = try writeDirectedSpdp(&buf, client_prefix, GuidPrefix.unknown, 1, p, &sample);

    var r = try Reader.init(msg, broker_prefix);
    const got = r.next().?.spdp;
    try testing.expect(got.sender.eql(client_prefix));
    try testing.expectEqual(.request, got.kind);
    try testing.expectEqual(std.builtin.Endian.little, got.endian);
    try testing.expectEqualSlices(u8, &sample, got.sample);
    // The list as sent, with its sentinel: what the path digest covers.
    try testing.expectEqualSlices(u8, p, got.inline_qos[0..p.len]);
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0 }, got.inline_qos[p.len..]);
    try testing.expectEqualSlices(u8, p[4..], got.parameter.value);
    try testing.expectEqual(msg.len, got.credit);
    try testing.expectEqual(@as(?Received, null), r.next());
}

test "an introduction Frame reads back as written" {
    const frame = [_]u8{ 0, 7, 0, 0 } ++ @as([20]u8, @splat(0xab));
    var buf: [256]u8 = undefined;
    const msg = try writeIntroduction(&buf, broker_prefix, client_prefix, 7, &frame);
    var r = try Reader.init(msg, client_prefix);
    const got = r.next().?.introduction;
    try testing.expect(got.sender.eql(broker_prefix));
    try testing.expectEqualSlices(u8, &frame, got.frame);
    try testing.expectEqual(msg.len, got.credit);
    // The predefined endpoint bytes (docs/design/probes/broker_golden/bootstrap_endpoints.hex).
    try testing.expect(std.mem.find(u8, msg, &.{ 0x7a, 0x00, 0x01, 0x44, 0x7a, 0x00, 0x01, 0x43 }) != null);
}

test "messages for another participant, from another vendor or from ourselves are not recognised" {
    const frame: [8]u8 = @splat(0);
    var buf: [256]u8 = undefined;
    const msg = try writeIntroduction(&buf, broker_prefix, client_prefix, 1, &frame);
    var own: [256]u8 = undefined;
    var ours = try Reader.init(try writeIntroduction(&own, broker_prefix, GuidPrefix.unknown, 1, &frame), broker_prefix);
    try testing.expectEqual(@as(?Received, null), ours.next());
    var third: GuidPrefix = client_prefix;
    third.bytes[0] = 0xff;
    var elsewhere = try Reader.init(msg, third); // INFO_DST names someone else
    try testing.expectEqual(@as(?Received, null), elsewhere.next());
    // Each writer only to its own reader, or to an unknown one.
    var param: [64]u8 = undefined;
    var crossed: [256]u8 = undefined;
    const spdp = try writeDirectedSpdp(&crossed, client_prefix, broker_prefix, 1, try requestParam(&param), &.{ 0, 3, 0, 0 });
    const spdp_reader = std.mem.find(u8, spdp, &EntityIds.spdp_builtin_participant_reader.entity_key).?;
    @memcpy(spdp[spdp_reader..][0..4], &intro.introduction_reader);
    var to_introduction = try Reader.init(spdp, broker_prefix);
    try testing.expectEqual(@as(?Received, null), to_introduction.next());
    @memset(spdp[spdp_reader..][0..4], 0);
    var to_unknown = try Reader.init(spdp, broker_prefix);
    try testing.expect(to_unknown.next().? == .spdp);
    const intro_reader = std.mem.find(u8, msg, &intro.introduction_reader).?;
    msg[intro_reader + 3] = EntityIds.spdp_builtin_participant_reader.entity_kind;
    var to_spdp = try Reader.init(msg, client_prefix);
    try testing.expectEqual(@as(?Received, null), to_spdp.next());
    msg[intro_reader + 3] = intro.introduction_reader[3];
    msg[7] ^= 0xff; // vendor ID
    var vendor = try Reader.init(msg, client_prefix);
    try testing.expectEqual(@as(?Received, null), vendor.next());
    try testing.expectError(error.Invalid, Reader.init(msg[0..10], client_prefix));
}

test "SPDP without exactly one service parameter, or with a bad list, is not a bootstrap sample" {
    var param: [64]u8 = undefined;
    const p = try requestParam(&param);
    var both: [128]u8 = undefined;
    @memcpy(both[0..p.len], p);
    @memcpy(both[p.len..][0..p.len], p);
    std.mem.writeInt(u16, both[p.len..][0..2], intro.pid_offer, .little);
    var bad: [64]u8 = undefined;
    @memcpy(bad[0..p.len], p);
    std.mem.writeInt(u16, bad[2..4], 3, .little); // length not a multiple of four
    const other_pid = [_]u8{ 0x70, 0x00, 0x04, 0x00, 1, 2, 3, 4 };
    const sample = [_]u8{ 0, 3, 0, 0 };
    for ([_][]const u8{ &.{}, &other_pid, both[0 .. 2 * p.len], bad[0..p.len] }) |params| {
        var buf: [256]u8 = undefined;
        const msg = try writeDirectedSpdp(&buf, client_prefix, broker_prefix, 1, params, &sample);
        var r = try Reader.init(msg, broker_prefix);
        try testing.expectEqual(@as(?Received, null), r.next());
    }
}

test "a service introduction is told apart from an ordinary SPDP sample" {
    var param: [64]u8 = undefined;
    const p = try requestParam(&param);
    const status = [_]u8{ 0x71, 0x00, 0x04, 0x00, 0, 0, 0, 0 };
    const sample = [_]u8{ 0, 3, 0, 0 };
    const cases = [_]struct { params: []const u8, vendor: header_mod.VendorId, expected: bool }{
        .{ .params = p, .vendor = header_mod.VENDOR_ID, .expected = true },
        .{ .params = p, .vendor = header_mod.VENDOR_ID_ECLIPSE_CYCLONE, .expected = false },
        .{ .params = &status, .vendor = header_mod.VENDOR_ID, .expected = false },
        .{ .params = &.{}, .vendor = header_mod.VENDOR_ID, .expected = false },
    };
    for (cases) |case| {
        var buf: [256]u8 = undefined;
        const msg = try writeDirectedSpdp(&buf, client_prefix, broker_prefix, 1, case.params, &sample);
        var it = try parser.MessageIterator.init(msg);
        var params: [32]sub.InlineQosParam = undefined;
        _ = try it.next(&params); // INFO_DST
        const d = (try it.next(&params)).?.data;
        try testing.expectEqual(case.expected, isServiceIntroduction(case.vendor, d));
    }
    // Past as many other parameters as the parser has slots for.
    var many: [33 * 8 + 64]u8 = undefined;
    for (0..33) |i| @memcpy(many[i * 8 ..][0..8], &status);
    @memcpy(many[33 * 8 ..][0..p.len], p);
    {
        var buf: [512]u8 = undefined;
        const msg = try writeDirectedSpdp(&buf, client_prefix, broker_prefix, 1, many[0 .. 33 * 8 + p.len], &sample);
        var it = try parser.MessageIterator.init(msg);
        var params: [32]sub.InlineQosParam = undefined;
        _ = try it.next(&params); // INFO_DST
        try testing.expect(isServiceIntroduction(header_mod.VENDOR_ID, (try it.next(&params)).?.data));
    }
    // An offer counts too.
    var offer: [64]u8 = undefined;
    @memcpy(offer[0..p.len], p);
    std.mem.writeInt(u16, offer[0..2], intro.pid_offer, .little);
    var buf: [256]u8 = undefined;
    var it = try parser.MessageIterator.init(try writeDirectedSpdp(&buf, broker_prefix, client_prefix, 1, offer[0..p.len], &sample));
    var params: [32]sub.InlineQosParam = undefined;
    _ = try it.next(&params);
    try testing.expect(isServiceIntroduction(header_mod.VENDOR_ID, (try it.next(&params)).?.data));
}

test "several bootstrap samples in one message share it as credit" {
    var param: [64]u8 = undefined;
    const p = try requestParam(&param);
    const sample = [_]u8{ 0, 3, 0, 0 };
    var one: [256]u8 = undefined;
    const msg = try writeDirectedSpdp(&one, client_prefix, broker_prefix, 1, p, &sample);
    // The same DATA twice after one header and INFO_DST.
    var two: [512]u8 = undefined;
    @memcpy(two[0..msg.len], msg);
    const data = msg[rtps_header_len + info_dst_len ..];
    @memcpy(two[msg.len..][0..data.len], data);
    var r = try Reader.init(two[0 .. msg.len + data.len], broker_prefix);
    const first = r.next().?.spdp;
    const second = r.next().?.spdp;
    try testing.expectEqual(msg.len, first.credit);
    try testing.expectEqual(data.len, second.credit);
    try testing.expectEqual(@as(?Received, null), r.next());
}

/// `msg` with an INFO_SRC from `vendor` and `prefix` inserted after its header.
fn withInfoSrc(out: []u8, msg: []const u8, vendor: [2]u8, prefix: GuidPrefix) []u8 {
    const info_src = [_]u8{ 0x0c, 0x01, 20, 0, 0, 0, 0, 0, 2, 5 } ++ vendor ++ prefix.bytes;
    @memcpy(out[0..rtps_header_len], msg[0..rtps_header_len]);
    @memcpy(out[rtps_header_len..][0..info_src.len], &info_src);
    const rest = msg[rtps_header_len..];
    @memcpy(out[rtps_header_len + info_src.len ..][0..rest.len], rest);
    return out[0 .. msg.len + info_src.len];
}

/// For tests elsewhere: `msg` from a foreign vendor in its header, then a
/// zzdds INFO_SRC naming `prefix`, so only INFO_SRC makes it zzdds's.
pub fn testWithInfoSrc(out: []u8, msg: []u8, prefix: GuidPrefix) error{NoSpaceLeft}![]u8 {
    if (!@import("builtin").is_test) @compileError("tests only");
    if (out.len < msg.len + 24) return error.NoSpaceLeft;
    msg[7] ^= 0xff;
    return withInfoSrc(out, msg, header_mod.VENDOR_ID.bytes, prefix);
}

test "INFO_SRC sets the sender and vendor that recognition checks" {
    const frame: [8]u8 = @splat(0);
    var buf: [256]u8 = undefined;
    const msg = try writeIntroduction(&buf, broker_prefix, client_prefix, 1, &frame);
    const zz = header_mod.VENDOR_ID.bytes;
    const foreign = [2]u8{ zz[0] ^ 0xff, zz[1] };
    var out: [300]u8 = undefined;

    // A zzdds INFO_SRC after a foreign header: recognised, from INFO_SRC's sender.
    var third: GuidPrefix = broker_prefix;
    third.bytes[0] = 0xee;
    msg[7] ^= 0xff;
    var relayed = try Reader.init(withInfoSrc(&out, msg, zz, third), client_prefix);
    try testing.expect(relayed.next().?.introduction.sender.eql(third));
    msg[7] ^= 0xff;
    // A foreign INFO_SRC after a zzdds header, INFO_SRC naming ourselves,
    // or naming no one: not recognised.
    for ([_]struct { [2]u8, GuidPrefix }{
        .{ foreign, third },
        .{ zz, client_prefix },
        .{ zz, GuidPrefix.unknown },
    }) |c| {
        var r = try Reader.init(withInfoSrc(&out, msg, c[0], c[1]), client_prefix);
        try testing.expectEqual(@as(?Received, null), r.next());
    }
    // Nor a header naming no one.
    const unknown = try writeIntroduction(&buf, GuidPrefix.unknown, client_prefix, 1, &frame);
    var anonymous = try Reader.init(unknown, client_prefix);
    try testing.expectEqual(@as(?Received, null), anonymous.next());
}

test "a big-endian directed SPDP request is recognised in its byte order" {
    const value: schema.ServiceRequestContext = .{
        .descriptor_version = intro.descriptor_version,
        .service_kind = intro.broker_discovery,
        .admission_attempt = @splat(1),
        .client_nonce = @splat(2),
    };
    var param: [64]u8 = undefined;
    const p = try intro.writeParameter(&param, .big, intro.pid_request, value);
    const sample = [_]u8{ 0, 2, 0, 0, 0, 1, 0, 0 };
    var buf: [256]u8 = undefined;
    const msg = try writeDirectedSpdp(&buf, client_prefix, GuidPrefix.unknown, 3, p, &sample);
    // Turn the little-endian submessages big-endian: E flags, lengths,
    // octetsToInlineQos, the sequence number and the sentinel.
    const dst = rtps_header_len;
    const data = dst + info_dst_len;
    for ([_]usize{ dst, data }) |at| {
        msg[at + 1] &= ~sub.FLAG_ENDIANNESS;
        std.mem.writeInt(u16, msg[at + 2 ..][0..2], std.mem.readInt(u16, msg[at + 2 ..][0..2], .little), .big);
    }
    std.mem.writeInt(u16, msg[data + 6 ..][0..2], 16, .big);
    std.mem.writeInt(u32, msg[data + 20 ..][0..4], 3, .big);
    const sentinel = data + data_fixed_len + p.len;
    std.mem.writeInt(u16, msg[sentinel..][0..2], 1, .big);

    var r = try Reader.init(msg, broker_prefix);
    const got = r.next().?.spdp;
    try testing.expectEqual(std.builtin.Endian.big, got.endian);
    try testing.expectEqual(.request, got.kind);
    var decoded: schema.ServiceRequestContext = undefined;
    try got.parameter.decode(schema.ServiceRequestContext, &decoded);
    try testing.expectEqual(value.admission_attempt, decoded.admission_attempt);
    try testing.expectEqualSlices(u8, &sample, got.sample);
}

test "DATA_FRAG, DATA without data, key-only DATA and a repeated request are not bootstrap samples" {
    var param: [64]u8 = undefined;
    const p = try requestParam(&param);
    const sample = [_]u8{ 0, 3, 0, 0 };
    var buf: [256]u8 = undefined;
    const msg = try writeDirectedSpdp(&buf, client_prefix, broker_prefix, 1, p, &sample);
    const flags = rtps_header_len + info_dst_len + 1;
    for ([_]u8{ 0, sub.DataFlags.key_flag }) |payload_flag| {
        msg[flags] = (msg[flags] & ~(sub.DataFlags.data_present | sub.DataFlags.key_flag)) | payload_flag;
        var r = try Reader.init(msg, broker_prefix);
        try testing.expectEqual(@as(?Received, null), r.next());
    }

    var twice: [128]u8 = undefined;
    @memcpy(twice[0..p.len], p);
    @memcpy(twice[p.len..][0..p.len], p);
    var r = try Reader.init(try writeDirectedSpdp(&buf, client_prefix, broker_prefix, 1, twice[0 .. 2 * p.len], &sample), broker_prefix);
    try testing.expectEqual(@as(?Received, null), r.next());

    const frame: [8]u8 = @splat(0);
    var frag: [256]u8 = undefined;
    var b = builder_mod.MessageBuilder.init(&frag, client_prefix);
    b.addInfoDst(broker_prefix);
    b.addDataFrag(.{
        .reader_entity_id = introduction_reader,
        .writer_entity_id = introduction_writer,
        .writer_sn = 1,
        .fragment_starting_num = 1,
        .fragments_in_submessage = 1,
        .fragment_size = frame.len,
        .data_size = frame.len,
    }, &frame);
    const head = b.totalLen() - frame.len;
    @memcpy(frag[head..][0..frame.len], &frame);
    var fragmented = try Reader.init(frag[0 .. head + frame.len], broker_prefix);
    try testing.expectEqual(@as(?Received, null), fragmented.next());
}

test "writing refuses unaligned parts and a buffer too small" {
    var buf: [256]u8 = undefined;
    try testing.expectError(error.Unaligned, writeIntroduction(&buf, broker_prefix, client_prefix, 1, &.{ 1, 2, 3 }));
    try testing.expectError(error.Unaligned, writeDirectedSpdp(&buf, client_prefix, broker_prefix, 1, &.{ 1, 2 }, &.{ 0, 3, 0, 0 }));
    const frame: [16]u8 = @splat(0);
    const msg = try writeIntroduction(&buf, broker_prefix, client_prefix, 1, &frame);
    try testing.expectError(error.NoSpaceLeft, writeIntroduction(buf[0 .. msg.len - 1], broker_prefix, client_prefix, 1, &frame));
    const huge = try testing.allocator.alloc(u8, 70_000);
    defer testing.allocator.free(huge);
    @memset(huge, 0);
    try testing.expectError(error.NoSpaceLeft, writeIntroduction(huge, broker_prefix, client_prefix, 1, huge[0..65_536]));
}

const client_admission = @import("client_admission.zig");
const server_admission = @import("server_admission.zig");

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(20000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// docs/design/probes/broker_golden/service_{client,server}_spdp_le.hex.
const golden_client = hex("0003000050001000000102030405060708090a0b0c0d0e0f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");
const golden_server = hex("0003000050001000101112131415161718191a1b1c1d1e1f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");

test "admission runs end to end over these messages" {
    const sec = std.time.ns_per_s;
    var server_prng: std.Random.DefaultPrng = .init(1);
    var server: server_admission.Server = try .init(testing.allocator, .{
        .domain_id = 7,
        .domain_tag = "prod",
        .server_sample = &golden_server,
        .receive_limits = .{ .maximum_frame_bytes = 8192 },
        .min_lease_ns = 1 * sec,
        .max_lease_ns = 30 * sec,
        .establishment_timeout_ns = 5 * sec,
        .admission_retry_window_ns = 2 * sec,
        .cookie_lifetime_ns = 1 * sec,
        .introduction_lifetime_ns = 3 * sec,
        .max_reply_frame_bytes = 1200,
        .reply_overhead_bytes = introduction_overhead,
        .max_pending = 4,
        .max_introductions = 4,
        .max_registrations = 4,
    }, server_prng.random());
    defer server.deinit();
    var client_prng: std.Random.DefaultPrng = .init(2);
    var client: client_admission.Client = .init(.{
        .transport = .udp,
        .domain_id = 7,
        .domain_tag = "prod",
        .guid_prefix = golden_client[8..20].*,
        .incarnation_id = @splat(0x77),
        .client_sample = &golden_client,
        .receive_limits = .{ .maximum_frame_bytes = 4096 },
        .requested_lease_ns = 10 * sec,
        .retransmit_ns = 200 * std.time.ns_per_ms,
        .attempt_timeout_ns = 2 * sec,
        .retry_min_ns = 100 * std.time.ns_per_ms,
        .retry_max_ns = 1 * sec,
    }, client_prng.random());
    const client_pfx: GuidPrefix = .{ .bytes = golden_client[8..20].* };
    const broker_pfx: GuidPrefix = .{ .bytes = golden_server[8..20].* };
    var path: server_admission.Path = .{ .transport = .udp, .generation = 1 };
    path.remote[0] = 1;
    var buf: [2048]u8 = undefined;
    var param_buf: [64]u8 = undefined;

    // Directed request, to a broker whose prefix the client does not know.
    const param = try intro.writeParameter(&param_buf, .little, intro.pid_request, client.start(0).send_request);
    var r = try Reader.init(try writeDirectedSpdp(&buf, client_pfx, GuidPrefix.unknown, 1, param, &golden_client), broker_pfx);
    const request = r.next().?.spdp;
    try testing.expectEqual(.request, request.kind);
    // This minimal sample's request (212 bytes) does not cover the challenge
    // and its wrapping (220): the retransmission adds the credit it needs.
    try testing.expectEqual(server_admission.Reply.none, server.onRequest(0, path, request.sample, request.inline_qos, request.endian, request.credit));
    try testing.expect(client.poll(client.nextDeadline().?) == .send_request);
    const challenge = server.onRequest(1, path, request.sample, request.inline_qos, request.endian, request.credit);
    try testing.expect(challenge.send_frame.len + introduction_overhead <= 2 * request.credit);

    // PATH_CHALLENGE, PATH_RESPONSE, then the offer as directed SPDP.
    r = try Reader.init(try writeIntroduction(&buf, broker_pfx, request.sender, 1, challenge.send_frame), client_pfx);
    var frame = r.next().?.introduction;
    const response = client.onFrame(0, try wire.preflight(frame.frame, frame.frame.len));
    r = try Reader.init(try writeIntroduction(&buf, client_pfx, frame.sender, 1, response.send_frame), broker_pfx);
    frame = r.next().?.introduction;
    const offer = server.onFrame(0, path, try wire.preflight(frame.frame, frame.frame.len));
    r = try Reader.init(try writeDirectedSpdp(&buf, broker_pfx, frame.sender, 1, offer.send_offer, &golden_server), client_pfx);
    const offered = r.next().?.spdp;
    try testing.expectEqual(.offer, offered.kind);

    // REGISTER and ACCEPT on the introduction endpoints.
    const register = client.onOffer(0, offered.sample, offered.parameter);
    r = try Reader.init(try writeIntroduction(&buf, client_pfx, offered.sender, 2, register.send_frame), broker_pfx);
    frame = r.next().?.introduction;
    const accept = server.onFrame(0, path, try wire.preflight(frame.frame, frame.frame.len));
    r = try Reader.init(try writeIntroduction(&buf, broker_pfx, frame.sender, 2, accept.admitted.frame), client_pfx);
    frame = r.next().?.introduction;
    try testing.expectEqual(client_admission.Action.established, client.onFrame(0, try wire.preflight(frame.frame, frame.frame.len)));
    try testing.expect(server.registration(accept.admitted.token) != null);
}
