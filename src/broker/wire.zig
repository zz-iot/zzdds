//! Broker control wire: the fixed Frame wrapper around each serialized broker
//! sample, the operation registry, and bounded borrowed decoding of bodies
//! (docs/design/broker/wire.md). Draft revision 3 (`ZZDBRK03`) is provisional:
//! nothing here is a frozen wire claim.
//!
//! Frame checks are not admission. A Frame that passes `preflight` still needs
//! the operation table's phase, scope, session and semantic checks.
//!
//! Bodies decode into the schema's generated `View` types, which borrow octet
//! and primitive sequences from the received bytes instead of copying them
//! into storage sized for the schema's maxima ("Representation decision").

const std = @import("std");
const zidl_cdr = @import("zidl_cdr");

/// The generated broker schema (`idl/broker_wire.idl`).
pub const schema = @import("zzdds_broker_generated").BrokerWireDraft;

pub const magic = "ZZDBRK03";
pub const major_version: u16 = 1;
/// The only minor this build speaks; bootstrap requests use it too.
pub const baseline_minor: u16 = 0;
pub const body_encoding: u16 = schema.BODY_ENCODING_XCDR2_LE;
/// Bytes before the body: encapsulation (4), magic (8), version (4),
/// operation (2), encoding (2) and body length (4).
pub const header_len: usize = 24;
/// The schema's ceiling on a Frame body (`BodyBytes`).
pub const max_body_len: usize = 1048576;

/// Outer encapsulation: final XCDR2 little-endian, reserved options zero.
const encapsulation = [3]u8{ 0x00, 0x07, 0x00 };

/// The operation registry (wire.md "Operation registry"). Codes 1–3 and
/// 21–24 are retired or reserved and do not decode.
pub const Operation = enum(u16) {
    accept = schema.OP_ACCEPT,
    origin_begin = schema.OP_ORIGIN_BEGIN,
    origin_record = schema.OP_ORIGIN_RECORD,
    origin_end = schema.OP_ORIGIN_END,
    mutate = schema.OP_MUTATE,
    commit = schema.OP_COMMIT,
    reject = schema.OP_REJECT,
    view_request = schema.OP_VIEW_REQUEST,
    snapshot_begin = schema.OP_SNAPSHOT_BEGIN,
    snapshot_record = schema.OP_SNAPSHOT_RECORD,
    snapshot_end = schema.OP_SNAPSHOT_END,
    delta = schema.OP_DELTA,
    applied = schema.OP_APPLIED,
    view_sync = schema.OP_VIEW_SYNC,
    resync_required = schema.OP_RESYNC_REQUIRED,
    lease_challenge = schema.OP_LEASE_CHALLENGE,
    lease_proof = schema.OP_LEASE_PROOF,
    close = schema.OP_CLOSE,
    closed = schema.OP_CLOSED,
    status = schema.OP_STATUS,
    @"error" = schema.OP_ERROR,
    admission_reject = schema.OP_ADMISSION_REJECT,
    path_challenge = schema.OP_PATH_CHALLENGE,
    path_response = schema.OP_PATH_RESPONSE,
    register = schema.OP_REGISTER,
    freshness_query = schema.OP_FRESHNESS_QUERY,
    freshness_marker = schema.OP_FRESHNESS_MARKER,

    /// The operation a registry code names, or null for a retired,
    /// reserved or unassigned code.
    pub fn fromCode(code: u16) ?Operation {
        return std.enums.fromInt(Operation, code);
    }

    /// How the operation's body is laid out in the Frame.
    pub fn mapping(self: Operation) Mapping {
        return switch (self) {
            .accept, .admission_reject, .path_challenge, .path_response, .register => .bootstrap,
            else => .established,
        };
    }
};

/// Bootstrap bodies are their mutable type's encoding, directly in the
/// Frame. Every other operation's body is a final positional `Envelope`
/// whose `operation_body` holds the operation's final encoding.
pub const Mapping = enum { bootstrap, established };

pub const FrameError = error{
    /// Truncated, trailing or impossible lengths, a wrong encapsulation, a
    /// wrong magic (an incompatible framing), or nonzero reserved bits or
    /// padding.
    InvalidFrame,
    /// Larger than the caller's limit, or a body over the schema's ceiling.
    FrameTooLarge,
    /// Protocol major or selected minor this build does not speak.
    UnsupportedVersion,
    UnsupportedEncoding,
    /// A retired, reserved or unassigned operation code.
    UnknownOperation,
};

/// A Frame that passed `preflight`, borrowing the received bytes.
pub const Frame = struct {
    operation: Operation,
    minor_version: u16,
    /// The whole serialized sample `preflight` checked.
    bytes: []const u8,

    pub fn body(self: Frame) []const u8 {
        const n = std.mem.readInt(u32, self.bytes[20..24], .little);
        return self.bytes[header_len..][0..n];
    }
};

/// Checks a complete serialized broker sample's Frame without decoding its
/// body: exact length against `max_frame_bytes` (wrapper bytes included),
/// encapsulation, magic, version, operation, encoding and padding.
pub fn preflight(bytes: []const u8, max_frame_bytes: usize) FrameError!Frame {
    if (bytes.len > max_frame_bytes) return error.FrameTooLarge;
    if (bytes.len < header_len) return error.InvalidFrame;
    if (!std.mem.eql(u8, bytes[0..3], &encapsulation)) return error.InvalidFrame;
    const pad_count = bytes[3];
    if (pad_count > 3) return error.InvalidFrame;
    if (!std.mem.eql(u8, bytes[4..12], magic)) return error.InvalidFrame;
    const n: usize = std.mem.readInt(u32, bytes[20..24], .little);
    if (n > max_body_len) return error.FrameTooLarge;
    const room = bytes.len - header_len;
    if (n > room or room - n != pad_count or pad_count != padding(n)) return error.InvalidFrame;
    for (bytes[header_len + n ..]) |b| if (b != 0) return error.InvalidFrame;
    if (std.mem.readInt(u16, bytes[12..14], .little) != major_version) return error.UnsupportedVersion;
    const minor = std.mem.readInt(u16, bytes[14..16], .little);
    if (minor != baseline_minor) return error.UnsupportedVersion;
    if (std.mem.readInt(u16, bytes[18..20], .little) != body_encoding) return error.UnsupportedEncoding;
    const operation = Operation.fromCode(std.mem.readInt(u16, bytes[16..18], .little)) orelse return error.UnknownOperation;
    return .{ .operation = operation, .minor_version = minor, .bytes = bytes };
}

/// Terminal zero padding after an `n`-byte body, to a 4-byte boundary.
pub fn padding(n: usize) u2 {
    return @intCast((4 - n % 4) % 4);
}

/// The size of a Frame around an `n`-byte body.
pub fn frameLen(n: usize) error{FrameTooLarge}!usize {
    if (n > max_body_len) return error.FrameTooLarge;
    return header_len + n + padding(n);
}

/// Writes the Frame header for an `n`-byte body that the caller places at
/// `out[header_len..][0..n]`, and its terminal padding; returns the whole
/// Frame. `out` must hold `frameLen(n)` bytes.
pub fn finishFrame(out: []u8, operation: Operation, n: usize) error{ FrameTooLarge, NoSpaceLeft }![]u8 {
    const len = try frameLen(n);
    if (out.len < len) return error.NoSpaceLeft;
    out[0..3].* = encapsulation;
    out[3] = padding(n);
    out[4..12].* = magic.*;
    std.mem.writeInt(u16, out[12..14], major_version, .little);
    std.mem.writeInt(u16, out[14..16], baseline_minor, .little);
    std.mem.writeInt(u16, out[16..18], @backingInt(operation), .little);
    std.mem.writeInt(u16, out[18..20], body_encoding, .little);
    std.mem.writeInt(u32, out[20..24], @intCast(n), .little);
    @memset(out[header_len + n .. len], 0);
    return out[0..len];
}

/// Copies `payload` into `out` as an `operation` Frame's body.
pub fn encodeFrame(out: []u8, operation: Operation, payload: []const u8) error{ FrameTooLarge, NoSpaceLeft }![]u8 {
    const len = try frameLen(payload.len);
    if (out.len < len) return error.NoSpaceLeft;
    @memcpy(out[header_len..][0..payload.len], payload);
    return finishFrame(out, operation, payload.len);
}

/// Serializes `value`, the operation's body type, as an `operation` Frame
/// into `out`. A full `out` is `error.NoSpaceLeft`.
pub fn writeFrame(out: []u8, operation: Operation, value: anytype) ![]u8 {
    if (out.len < header_len) return error.NoSpaceLeft;
    var w = zidl_cdr.RuntimeWriter.initFixed(out[header_len..], .xcdr2, .little);
    @TypeOf(value).serialize(&w, value) catch |e| return if (e == error.Overflow) error.NoSpaceLeft else e;
    return finishFrame(out, operation, w.len);
}

/// Serializes an established `operation` Frame into `out`: the final
/// `Envelope` (`request_id`, `required_features`) around `body`, the
/// operation's body type, encoded as an independent blob. A full `out` is
/// `error.NoSpaceLeft`.
pub fn writeEnvelope(out: []u8, operation: Operation, request_id: schema.Id128, required_features: []const u32, body: anytype) ![]u8 {
    std.debug.assert(operation.mapping() == .established);
    if (required_features.len > 128) return error.SequenceTooLong;
    const fixed = 16 + 4 + 4 * required_features.len + 4;
    if (out.len < header_len + fixed) return error.NoSpaceLeft;
    const env = out[header_len..];
    env[0..16].* = request_id;
    std.mem.writeInt(u32, env[16..20], @intCast(required_features.len), .little);
    for (required_features, 0..) |f, k| std.mem.writeInt(u32, env[20 + 4 * k ..][0..4], f, .little);
    // The body aligns from its own first byte; `fixed` is a multiple of 4.
    var w = zidl_cdr.RuntimeWriter.initFixed(env[fixed..], .xcdr2, .little);
    @TypeOf(body).serialize(&w, body) catch |e| return if (e == error.Overflow) error.NoSpaceLeft else e;
    std.mem.writeInt(u32, env[fixed - 4 ..][0..4], @intCast(w.len), .little);
    return finishFrame(out, operation, fixed + w.len);
}

/// An established `operation` Frame, allocated: the final `Envelope`
/// (`request_id`, no required features) around a body given as the
/// concatenation of `parts`, the operation's final encoding aligned from its
/// own first byte. For bodies whose generated types are too large to build,
/// such as records.
pub fn allocEnvelope(alloc: std.mem.Allocator, operation: Operation, request_id: schema.Id128, parts: []const []const u8) error{ OutOfMemory, FrameTooLarge }![]u8 {
    std.debug.assert(operation.mapping() == .established);
    var body_len: usize = 0;
    for (parts) |p| body_len += p.len;
    const fixed = 16 + 4 + 4;
    if (body_len > max_body_len - fixed) return error.FrameTooLarge;
    const n = fixed + body_len;
    const out = try alloc.alloc(u8, try frameLen(n));
    const env = out[header_len..];
    env[0..16].* = request_id;
    std.mem.writeInt(u32, env[16..20], 0, .little);
    std.mem.writeInt(u32, env[20..24], @intCast(body_len), .little);
    var at: usize = fixed;
    for (parts) |p| {
        @memcpy(env[at..][0..p.len], p);
        at += p.len;
    }
    return finishFrame(out, operation, n) catch unreachable;
}

// Decoding adds to the generated decoders' errors `error.WrongOperation`
// (the Frame's operation has the other body mapping) and
// `error.TrailingBytes` (a body not consumed exactly).

const Reader = zidl_cdr.CdrReader;

/// A reader over `region`, a range of `whole`, whose alignment origin is
/// `region`'s first byte: each independently serialized blob aligns from
/// its own byte zero (wire.md "Body origins and exact bytes"). The reader
/// keeps its origin four bytes into its data, so it starts four bytes
/// before `region`, which a Frame body and anything nested in it always
/// have.
fn blobReader(whole: []const u8, region: []const u8, strict: bool) error{InvalidFrame}!Reader {
    const start = @intFromPtr(region.ptr) -% @intFromPtr(whole.ptr);
    if (start < 4 or start > whole.len or region.len > whole.len - start) return error.InvalidFrame;
    return .{
        .data = whole[start - 4 .. start + region.len],
        .pos = 4,
        .byte_order = .little,
        .xcdr_version = .xcdr2,
        .is_pl_cdr = false,
        .strict_validation = strict,
    };
}

/// Decodes a bootstrap body (ACCEPT, ADMISSION_REJECT, PATH_CHALLENGE,
/// PATH_RESPONSE or REGISTER) into `out`, which borrows `frame.bytes`.
/// Mutable members are checked strictly: a duplicate, a member read past its
/// length, a missing required member or an unknown must-understand member
/// fails, and the body must be consumed exactly. On failure `out` owns
/// nothing.
pub fn decodeBootstrap(comptime T: type, frame: Frame, out: *T.View, allocator: std.mem.Allocator) !void {
    if (frame.operation.mapping() != .bootstrap) return error.WrongOperation;
    var reader = try blobReader(frame.bytes, frame.body(), true);
    try T.deserializeView(out, &reader, allocator);
    if (reader.pos != reader.data.len) {
        out.deinit(allocator);
        return error.TrailingBytes;
    }
}

/// An established Frame's `Envelope`, borrowing the Frame's bytes.
pub const Envelope = struct {
    frame: Frame,
    request_id: schema.Id128,
    /// Required feature IDs, in the stream's (little-endian) byte order.
    required_features: zidl_cdr.cdr_primitives.PrimitivesView,
    /// The operation's own final encoding, an independent blob.
    operation_body: []const u8,

    /// Decodes the operation body as `T`, which must consume it exactly.
    /// `out` borrows the Frame's bytes; on failure it owns nothing.
    pub fn decodeBody(self: Envelope, comptime T: type, out: *T.View, allocator: std.mem.Allocator) !void {
        try decodeFinal(T, self.frame.bytes, self.operation_body, out, allocator);
    }
};

/// Decodes an established Frame's final positional `Envelope`, which must
/// consume the Frame body exactly.
pub fn decodeEnvelope(frame: Frame) !Envelope {
    if (frame.operation.mapping() != .established) return error.WrongOperation;
    var view: schema.Envelope.View = .{};
    // The Envelope view owns nothing: its sequences borrow the Frame.
    try decodeFinal(schema.Envelope, frame.bytes, frame.body(), &view, std.mem.Allocator.failing);
    return .{
        .frame = frame,
        .request_id = view.request_id,
        .required_features = view.required_features,
        .operation_body = view.operation_body.bytes,
    };
}

fn decodeFinal(comptime T: type, whole: []const u8, region: []const u8, out: *T.View, allocator: std.mem.Allocator) !void {
    var reader = try blobReader(whole, region, false);
    try T.deserializeView(out, &reader, allocator);
    if (reader.pos != reader.data.len) {
        out.deinit(allocator);
        return error.TrailingBytes;
    }
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the registry decodes active codes and refuses retired and reserved ones" {
    for ([_]u16{ 0, 1, 2, 3, 21, 22, 23, 24, 35, 0xffff }) |code| {
        try testing.expectEqual(@as(?Operation, null), Operation.fromCode(code));
    }
    var active: usize = 0;
    for (0..64) |code| {
        if (Operation.fromCode(@intCast(code))) |op| {
            active += 1;
            try testing.expectEqual(@as(u16, @intCast(code)), @backingInt(op));
        }
    }
    try testing.expectEqual(@as(usize, 27), active);
    for ([_]Operation{ .accept, .admission_reject, .path_challenge, .path_response, .register }) |op| {
        try testing.expectEqual(Mapping.bootstrap, op.mapping());
    }
    try testing.expectEqual(Mapping.established, Operation.view_sync.mapping());
    try testing.expectEqual(Mapping.established, Operation.@"error".mapping());
}

test "frame lengths pad each body to four bytes" {
    try testing.expectEqual(@as(usize, 24), try frameLen(0));
    try testing.expectEqual(@as(usize, 28), try frameLen(1));
    try testing.expectEqual(@as(usize, 28), try frameLen(3));
    try testing.expectEqual(@as(usize, 28), try frameLen(4));
    try testing.expectEqual(@as(usize, 24 + max_body_len), try frameLen(max_body_len));
    try testing.expectError(error.FrameTooLarge, frameLen(max_body_len + 1));
    var small: [27]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, encodeFrame(&small, .status, &.{ 1, 2, 3 }));
}

test "preflight refuses each malformed header field and limit" {
    var buf: [32]u8 = undefined;
    const frame = try encodeFrame(&buf, .status, &.{ 0x10, 0x20, 0x30 });
    const ok = try preflight(frame, frame.len);
    try testing.expectEqual(Operation.status, ok.operation);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30 }, ok.body());

    try testing.expectError(error.FrameTooLarge, preflight(frame, frame.len - 1));
    try testing.expectError(error.InvalidFrame, preflight(frame[0 .. frame.len - 1], frame.len));
    try testing.expectError(error.InvalidFrame, preflight(frame[0..23], 64));

    const Case = struct { offset: usize, value: u8, err: FrameError };
    for ([_]Case{
        .{ .offset = 0, .value = 0x80, .err = error.InvalidFrame }, // encapsulation
        .{ .offset = 1, .value = 0x0b, .err = error.InvalidFrame }, // mutable encapsulation
        .{ .offset = 2, .value = 1, .err = error.InvalidFrame }, // reserved options
        .{ .offset = 3, .value = 0, .err = error.InvalidFrame }, // padding count
        .{ .offset = 3, .value = 0x81, .err = error.InvalidFrame }, // reserved bits
        .{ .offset = 11, .value = '2', .err = error.InvalidFrame }, // draft-2 magic
        .{ .offset = 12, .value = 2, .err = error.UnsupportedVersion },
        .{ .offset = 14, .value = 1, .err = error.UnsupportedVersion },
        .{ .offset = 16, .value = 21, .err = error.UnknownOperation }, // retired presence
        .{ .offset = 16, .value = 2, .err = error.UnknownOperation }, // retired bootstrap
        .{ .offset = 18, .value = 2, .err = error.UnsupportedEncoding },
        .{ .offset = 20, .value = 4, .err = error.InvalidFrame }, // body overruns
        .{ .offset = 20, .value = 2, .err = error.InvalidFrame }, // padding mismatch
        .{ .offset = 27, .value = 1, .err = error.InvalidFrame }, // nonzero padding
    }) |c| {
        const saved = frame[c.offset];
        frame[c.offset] = c.value;
        try testing.expectError(c.err, preflight(frame, frame.len));
        frame[c.offset] = saved;
    }
    std.mem.writeInt(u32, frame[20..24], 0xffffffff, .little);
    try testing.expectError(error.FrameTooLarge, preflight(frame, frame.len));
}

test "a frame with trailing bytes is refused" {
    var buf: [32]u8 = @splat(0);
    const frame = try encodeFrame(&buf, .close, &.{ 1, 2, 3, 4 });
    try testing.expectError(error.InvalidFrame, preflight(buf[0 .. frame.len + 4], 64));
}

/// Decodes hex at comptime (independent vectors from
/// docs/design/probes/broker_golden).
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(10000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// view_sync_frame.hex: VIEW_SYNC, request ID 0x33.., no features,
// ViewSync{ view_generation = 5, ready_through_delivery_seq = 23 }.
const view_sync_frame = hex("000700005a5a4442524b303301000000110001002800000033333333333333333333333333333333000000001000000005000000000000001700000000000000");
// padding_frame.hex: STATUS with a 3-byte body.
const padding_frame = hex("000700015a5a4442524b3033010000001b0001000300000010203000");
// admission_reject_frame.hex: ADMISSION_REJECT of a retired OPEN.
const admission_reject_frame = hex("000700005a5a4442524b3033010000001d0001007800000074000000010000c01000000011111111111111111111111111111111020000c0100000002222222222222222222222222222222203000090030000000400009004000000050000b000e1f50500000000060000c0200000003333333333333333333333333333333333333333333333333333333333333333");

test "golden frames pass preflight and re-encode byte for byte" {
    var buf: [256]u8 = undefined;
    const sync = try preflight(&view_sync_frame, view_sync_frame.len);
    try testing.expectEqual(Operation.view_sync, sync.operation);
    try testing.expectEqualSlices(u8, &view_sync_frame, try encodeFrame(&buf, .view_sync, sync.body()));
    const status = try preflight(&padding_frame, padding_frame.len);
    try testing.expectEqual(Operation.status, status.operation);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30 }, status.body());
    try testing.expectEqualSlices(u8, &padding_frame, try encodeFrame(&buf, .status, status.body()));
    const reject = try preflight(&admission_reject_frame, admission_reject_frame.len);
    try testing.expectEqualSlices(u8, &admission_reject_frame, try encodeFrame(&buf, .admission_reject, reject.body()));
}

test "an established frame's envelope and operation body decode in place" {
    const frame = try preflight(&view_sync_frame, view_sync_frame.len);
    const env = try decodeEnvelope(frame);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x33)), &env.request_id);
    try testing.expectEqual(@as(usize, 0), env.required_features.count());
    try testing.expectEqual(@as(usize, 16), env.operation_body.len);
    // Borrowed, not copied.
    try testing.expect(@intFromPtr(env.operation_body.ptr) > @intFromPtr(&view_sync_frame));
    var sync: schema.ViewSync.View = .{};
    defer sync.deinit(testing.allocator);
    try env.decodeBody(schema.ViewSync, &sync, testing.allocator);
    try testing.expectEqual(@as(u64, 5), sync.view_generation);
    try testing.expectEqual(@as(u64, 23), sync.ready_through_delivery_seq);
    var accept: schema.AcceptReply.View = .{};
    try testing.expectError(error.WrongOperation, decodeBootstrap(schema.AcceptReply, frame, &accept, testing.allocator));
}

test "an envelope written around an operation body is the golden frame's bytes" {
    var buf: [256]u8 = undefined;
    const sync: schema.ViewSync = .{ .view_generation = 5, .ready_through_delivery_seq = 23 };
    try testing.expectEqualSlices(u8, &view_sync_frame, try writeEnvelope(&buf, .view_sync, @splat(0x33), &.{}, sync));

    // Required features before a body that needs padding at its end.
    const request: schema.ViewRequest = .{ .view_mode = schema.VIEW_ALL, .view_generation = 9 };
    const frame = try preflight(try writeEnvelope(&buf, .view_request, @splat(1), &.{ 2, 6 }, request), buf.len);
    const env = try decodeEnvelope(frame);
    try testing.expectEqual(@as(usize, 2), env.required_features.count());
    var view: schema.ViewRequest.View = .{};
    defer view.deinit(testing.allocator);
    try env.decodeBody(schema.ViewRequest, &view, testing.allocator);
    try testing.expectEqual(schema.VIEW_ALL, view.view_mode);
    try testing.expectEqual(@as(u64, 9), view.view_generation);

    try testing.expectError(error.NoSpaceLeft, writeEnvelope(buf[0..100], .view_request, @splat(1), &.{}, request));
    try testing.expectError(error.NoSpaceLeft, writeEnvelope(buf[0..40], .view_request, @splat(1), &.{}, request));
}

test "established bodies must be consumed exactly" {
    var buf: [128]u8 = @splat(0);
    // An Envelope whose operation body is 24 bytes: ViewSync takes 16.
    var body: [48]u8 = @splat(0);
    std.mem.writeInt(u32, body[20..24], 24, .little);
    std.mem.writeInt(u64, body[24..32], 5, .little);
    const frame = try preflight(try encodeFrame(&buf, .view_sync, &body), buf.len);
    const env = try decodeEnvelope(frame);
    var sync: schema.ViewSync.View = .{};
    try testing.expectError(error.TrailingBytes, env.decodeBody(schema.ViewSync, &sync, testing.allocator));
    // Bytes after the Envelope itself.
    var longer: [52]u8 = @splat(0);
    @memcpy(longer[0..40], view_sync_frame[24..64]);
    const extra = try preflight(try encodeFrame(&buf, .view_sync, &longer), buf.len);
    try testing.expectError(error.TrailingBytes, decodeEnvelope(extra));
    // A truncated Envelope.
    const short = try preflight(try encodeFrame(&buf, .view_sync, view_sync_frame[24..60]), buf.len);
    try testing.expectError(error.EndOfStream, decodeEnvelope(short));
}

test "a bootstrap body decodes strictly in place" {
    const alloc = testing.allocator;
    const frame = try preflight(&admission_reject_frame, admission_reject_frame.len);
    try testing.expectError(error.WrongOperation, decodeEnvelope(frame));
    var reject: schema.AdmissionReject.View = .{};
    defer reject.deinit(alloc);
    try decodeBootstrap(schema.AdmissionReject, frame, &reject, alloc);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x11)), &reject.admission_attempt);
    try testing.expectEqual(schema.RESERVED_OP_OPEN, reject.rejected_operation);
    try testing.expectEqual(schema.ERROR_OWNER_CONFLICT, reject.reason);
    try testing.expectEqual(@as(u64, 100000000), reject.retry_after_ns);

    var bad = admission_reject_frame;
    // Member 2's header renamed to member 1: a duplicate.
    bad[52] = 1;
    var dup: schema.AdmissionReject.View = .{};
    try testing.expectError(error.DuplicateMember, decodeBootstrap(schema.AdmissionReject, try preflight(&bad, bad.len), &dup, alloc));
    bad = admission_reject_frame;
    // Member 6 renamed to an unknown must-understand member 9.
    bad[104] = 9;
    var unknown: schema.AdmissionReject.View = .{};
    try testing.expectError(error.UnknownMustUnderstand, decodeBootstrap(schema.AdmissionReject, try preflight(&bad, bad.len), &unknown, alloc));

    // Member 6 left out: required, so strict decoding refuses it.
    var buf: [256]u8 = @splat(0);
    var missing: [80]u8 = undefined;
    @memcpy(&missing, admission_reject_frame[24..104]);
    std.mem.writeInt(u32, missing[0..4], 76, .little);
    const short = try preflight(try encodeFrame(&buf, .admission_reject, &missing), buf.len);
    var absent: schema.AdmissionReject.View = .{};
    try testing.expectError(error.MissingRequiredMember, decodeBootstrap(schema.AdmissionReject, short, &absent, alloc));

    // Four bytes after the body's DHEADER extent.
    var longer: [124]u8 = @splat(0);
    @memcpy(longer[0..120], admission_reject_frame[24..]);
    const trailing = try preflight(try encodeFrame(&buf, .admission_reject, &longer), buf.len);
    var extra: schema.AdmissionReject.View = .{};
    try testing.expectError(error.TrailingBytes, decodeBootstrap(schema.AdmissionReject, trailing, &extra, alloc));
}

// docs/design/probes/broker_golden/register_frame.hex and
// freshness_marker_body.hex.
const register_frame = hex("000700005a5a4442524b30330100000020000100500100004c010000010000c01000000003030303030303030303030303030303020000c01000000001010101010101010101010101010101030000c01000000002020202020202020202020202020202040000c010000000060000007265616c6d00000007000000050000c0100000000707070707070707070707070707070706000090010000000700009001000000080000900000000009000090010000000a000090010000000b0000c004000000000000000c0000c0300000000010000000080000000001000000000000000100000000002000000004000000002000000000000020000000002000000d0000b000e40b54020000000e000090010000000f0000c04c00000048000000020000000100080808080808080808080808080808080909090909090909090909090909090902000a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b");
const freshness_marker_body = hex("0800000000000000030303030303030303030303030303031b0000000000000020a10700000000005400000002000000040404040404040404040404040404040505050505050505050505050505050540e201000000000006060606060606060606060606060606070707070707070707070707070707070000000000000000");

test "struct sequences decode into the view without allocating, and a cut-off decode resets it" {
    // Broker views hold struct sequences in bounded inline arrays, so a
    // decoder that may not allocate at all still succeeds.
    const no_alloc = std.mem.Allocator.failing;
    var buf: [512]u8 = @splat(0);

    var reg: schema.RegisterRequest.View = .{};
    try decodeBootstrap(schema.RegisterRequest, try preflight(&register_frame, register_frame.len), &reg, no_alloc);
    const pairs = reg.control_endpoints.slice();
    try testing.expectEqual(@as(usize, 2), pairs.len);
    try testing.expectEqual(schema.CHANNEL_CONTROL, pairs[0].channel_class);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(9)), &pairs[0].reader_guid);
    try testing.expectEqual(schema.CHANNEL_STATE, pairs[1].channel_class);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x0a)), &pairs[1].writer_guid);
    // Cut off inside the second endpoint pair, with the body's and member
    // 15's lengths shortened to match, so decoding reaches the sequence:
    // the view is reset.
    var register_body = register_frame[header_len..].*;
    const member15 = std.mem.find(u8, &register_body, &.{ 0x0f, 0x00, 0x00, 0xc0 }).?;
    std.mem.writeInt(u32, register_body[0..4], std.mem.readInt(u32, register_body[0..4], .little) - 16, .little);
    std.mem.writeInt(u32, register_body[member15 + 4 ..][0..4], 0x4c - 16, .little);
    const cut = try preflight(try encodeFrame(&buf, .register, register_body[0 .. register_body.len - 16]), buf.len);
    try testing.expectError(error.EndOfStream, decodeBootstrap(schema.RegisterRequest, cut, &reg, no_alloc));
    try testing.expectEqual(@as(usize, 0), reg.control_endpoints.len);
    try testing.expectEqual(@as(usize, 0), reg.scope.domain_tag.len);

    // An established FRESHNESS_MARKER: Envelope (request ID, no required
    // features, operation body) around the golden marker.
    var envelope: [24 + freshness_marker_body.len]u8 = @splat(0);
    envelope[0..16].* = @splat(0x44);
    std.mem.writeInt(u32, envelope[20..24], freshness_marker_body.len, .little);
    envelope[24..].* = freshness_marker_body;
    const env = try decodeEnvelope(try preflight(try encodeFrame(&buf, .freshness_marker, &envelope), buf.len));
    var marker: schema.FreshnessMarker.View = .{};
    try env.decodeBody(schema.FreshnessMarker, &marker, no_alloc);
    try testing.expectEqual(@as(usize, 2), marker.exceptions.len);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(6)), &marker.exceptions.slice()[1].participant_guid);
    // The operation body cut off inside the second exception, its sequence
    // length shortened to match.
    std.mem.writeInt(u32, envelope[20..24], freshness_marker_body.len - 20, .little);
    std.mem.writeInt(u32, envelope[24 + 40 ..][0..4], 0x54 - 20, .little);
    const short = try decodeEnvelope(try preflight(try encodeFrame(&buf, .freshness_marker, envelope[0 .. envelope.len - 20]), buf.len));
    try testing.expectError(error.EndOfStream, short.decodeBody(schema.FreshnessMarker, &marker, no_alloc));
    try testing.expectEqual(@as(usize, 0), marker.exceptions.len);
    try testing.expectEqual(@as(u64, 0), marker.view_generation);
}

test "writeFrame serializes a body type into the golden REGISTER Frame" {
    // The probe's registrationFixture (docs/design/probes/broker_wire_codec.zig).
    var req: schema.RegisterRequest = .{
        .introduction_id = @splat(3),
        .admission_attempt = @splat(1),
        .client_nonce = @splat(2),
        .incarnation_id = @splat(7),
        .service_kind = 1,
        .selected_major = 1,
        .selected_encoding = 1,
        .discovery_profile = 1,
        .requested_view_mode = 1,
        .requested_lease_ns = 10_000_000_000,
        .receive_limits = .{
            .maximum_frame_bytes = 4096,
            .maximum_record_bytes = 2048,
            .maximum_inventory_bytes = 65536,
            .maximum_view_bytes = 65536,
            .maximum_records = 32,
            .maximum_orphan_items = 4,
            .maximum_orphan_bytes = 8192,
            .maximum_freshness_exceptions = 32,
            .maximum_freshness_marker_bytes = 8192,
        },
    };
    req.scope.domain_tag = try @FieldType(schema.ScopeValue, "domain_tag").fromSlice("realm");
    req.scope.domain_id = 7;
    req.control_endpoints.appendAssumeCapacity(.{ .channel_class = 1, .writer_guid = @splat(8), .reader_guid = @splat(9) });
    req.control_endpoints.appendAssumeCapacity(.{ .channel_class = 2, .writer_guid = @splat(10), .reader_guid = @splat(11) });
    var buf: [512]u8 = undefined;
    try testing.expectEqualSlices(u8, &register_frame, try writeFrame(&buf, .register, req));
    try testing.expectError(error.NoSpaceLeft, writeFrame(buf[0..100], .register, req));
    try testing.expectError(error.NoSpaceLeft, writeFrame(buf[0..10], .register, req));
}

test "a blob reader refuses a region outside its frame" {
    const whole = view_sync_frame;
    try testing.expectError(error.InvalidFrame, blobReader(&whole, whole[0..8], false));
    const other: [8]u8 = @splat(0);
    try testing.expectError(error.InvalidFrame, blobReader(&whole, &other, false));
    try testing.expectError(error.InvalidFrame, blobReader(whole[0..30], whole[24..40], false));
}

test "decoded views do not scale with the schema's sequence ceilings" {
    // A Frame body may be 1 MiB and an origin record's payload 512 KiB; the
    // views that borrow them stay small (wire.md "Representation decision").
    try testing.expect(@sizeOf(schema.Envelope.View) < 256);
    try testing.expect(@sizeOf(schema.OriginRecord.View) < 4096);
    try testing.expect(@sizeOf(schema.RegisterRequest.View) < 16384);
}
