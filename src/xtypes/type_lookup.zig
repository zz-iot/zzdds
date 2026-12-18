//! The TypeLookup service's request and reply (DDS-XTypes 1.3 §7.6.3.3.3),
//! in XCDR2. The specification leaves `TypeLookup_Request`, `TypeLookup_Reply`
//! and their headers unannotated, which would make them appendable; they are
//! encoded @final, as implementations encode them, and the call and return
//! unions and the result @appendable.
//!
//! zzdds is a server: it decodes requests, either endianness, and encodes
//! replies little-endian. `getTypes` answers with the TypeObjects the
//! registry has, `getTypeDependencies` with what registered topic types
//! depend on, all at once (no continuation point).

const std = @import("std");
const wire = @import("wire.zig");
const metadata = @import("metadata.zig");

const TypeKey = wire.TypeKey;
const Reader = wire.Reader;
const Writer = wire.Writer;

/// `@hashid` of the operations and of the members of their In and Out
/// structs (1.3 §7.6.3.3.3).
pub const GET_TYPES_HASH: u32 = 0x018252d3;
pub const GET_DEPENDENCIES_HASH: u32 = 0x05aafb31;
const ID_TYPE_IDS: u32 = 0x0c536065;
const ID_TYPES: u32 = 0x02804ad1;
const ID_COMPLETE_TO_MINIMAL: u32 = 0x0b8e6577;
const ID_DEPENDENT_TYPEIDS: u32 = 0x0ba4dfc9;
const ID_CONTINUATION_POINT: u32 = 0x0508e3d2;

/// DDS::RPC::InstanceName is a string<255>.
const max_instance_name = 255;

/// The RTPS SampleIdentity of a request, echoed in its reply.
pub const SampleIdentity = struct {
    writer_guid: [16]u8,
    sequence_high: i32,
    sequence_low: u32,
};

pub const Operation = enum { get_types, get_dependencies };

pub const Request = struct {
    id: SampleIdentity,
    operation: Operation,
    /// The identifiers that name types with TypeObjects; those describing
    /// their types themselves are left out.
    type_ids: []TypeKey,
    /// The GUID prefix of the participant the request is for, from its
    /// instance name; null when that doesn't name one.
    target: ?[12]u8 = null,

    pub fn deinit(self: Request, alloc: std.mem.Allocator) void {
        alloc.free(self.type_ids);
    }
};

pub const DecodeError = wire.Error || error{ UnsupportedEncoding, OutOfMemory };

/// Decodes a serialized `TypeLookup_Request` with its encapsulation header.
/// Null for an operation this service doesn't know.
pub fn decodeRequest(alloc: std.mem.Allocator, payload: []const u8) DecodeError!?Request {
    if (payload.len < 4) return error.Truncated;
    // XCDR2 only, as implementations send these: CDR2, D_CDR2 or PL_CDR2,
    // odd ids little-endian.
    const rep = std.mem.readInt(u16, payload[0..2], .big);
    if (rep < 0x0006 or rep > 0x000b) return error.UnsupportedEncoding;
    var r: Reader = .{ .buf = payload, .pos = 4, .origin = 4, .big = rep % 2 == 0 };

    // RequestHeader: SampleIdentity, InstanceName.
    var id: SampleIdentity = undefined;
    @memcpy(&id.writer_guid, try r.bytes(16));
    id.sequence_high = try r.i32_();
    id.sequence_low = try r.u32_();
    const target = targetPrefix(try r.string(max_instance_name));

    // TypeLookup_Call, an @appendable union, switch(long).
    const call_end = try r.dheader();
    const operation: Operation = switch (try r.u32_()) {
        GET_TYPES_HASH => .get_types,
        GET_DEPENDENCIES_HASH => .get_dependencies,
        else => return null,
    };
    // TypeLookup_getTypes_In and TypeLookup_getTypeDependencies_In are
    // @mutable; both have `type_ids`. The continuation point is ignored:
    // replies are never split.
    const in_end = try r.dheader();
    if (in_end > call_end) return error.Invalid;
    var type_ids: []TypeKey = &.{};
    errdefer alloc.free(type_ids);
    while (try wire.nextMember(&r, in_end)) |m| {
        if (m.id == ID_TYPE_IDS) {
            r.pos = m.start;
            alloc.free(type_ids);
            type_ids = &.{};
            type_ids = try readTypeIds(alloc, &r, m.end);
        }
        try r.skipTo(m.end);
    }
    return .{ .id = id, .operation = operation, .type_ids = type_ids, .target = target };
}

/// Requests go to every matched server; the instance name says which one
/// should answer: "dds.builtin.TOS." and the server participant's GUID in
/// lower-case hex (1.3 §7.6.3.3.4). Implementations send all 32 digits, so
/// only the first 24, the GUID prefix, are read.
fn targetPrefix(instance_name: []const u8) ?[12]u8 {
    const prefix = "dds.builtin.TOS.";
    if (!std.mem.startsWith(u8, instance_name, prefix)) return null;
    const digits = instance_name[prefix.len..];
    if (digits.len < 24) return null;
    var out: [12]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, digits[0..24]) catch return null;
    return out;
}

/// sequence<TypeIdentifier>: elements aren't primitive, so a DHEADER first.
fn readTypeIds(alloc: std.mem.Allocator, r: *Reader, end: usize) DecodeError![]TypeKey {
    const seq_end = try r.dheader();
    if (seq_end > end) return error.Invalid;
    const n = try r.u32_();
    if (r.pos > seq_end or n > seq_end - r.pos) return error.Invalid; // each at least a byte
    var keys: std.ArrayList(TypeKey) = .empty;
    errdefer keys.deinit(alloc);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (try wire.readIdentifier(r)) |k| try keys.append(alloc, k);
    }
    if (r.pos > seq_end) return error.Invalid;
    return keys.toOwnedSlice(alloc);
}

/// Encodes the reply to `req`, with its encapsulation header.
pub fn encodeReply(alloc: std.mem.Allocator, registry: *metadata.Registry, req: *const Request) ![]u8 {
    var w: Writer = .{ .origin = 4 };
    errdefer w.deinit(alloc);
    // CDR2 little-endian; the options are set below.
    try w.bytes(alloc, &.{ 0x00, 0x07, 0x00, 0x00 });

    // ReplyHeader: the request's SampleIdentity, and REMOTE_EX_OK.
    try w.bytes(alloc, &req.id.writer_guid);
    try w.i32_(alloc, req.id.sequence_high);
    try w.u32_(alloc, req.id.sequence_low);
    try w.u32_(alloc, 0);

    // TypeLookup_Return, then the operation's Result: @appendable unions.
    const ret = try w.reserve(alloc);
    try w.u32_(alloc, switch (req.operation) {
        .get_types => GET_TYPES_HASH,
        .get_dependencies => GET_DEPENDENCIES_HASH,
    });
    const result = try w.reserve(alloc);
    try w.i32_(alloc, 0); // DDS_RETCODE_OK
    const out = try w.reserve(alloc); // the Out struct is @mutable
    switch (req.operation) {
        .get_types => {
            const types = try w.member(alloc, ID_TYPES);
            try registry.writeTypes(&w, alloc, req.type_ids);
            w.patch(types);
            // A minimal request gets minimal objects, so there is nothing
            // to map.
            const c2m = try w.member(alloc, ID_COMPLETE_TO_MINIMAL);
            const seq = try w.reserve(alloc);
            try w.u32_(alloc, 0);
            w.patch(seq);
            w.patch(c2m);
        },
        .get_dependencies => {
            const deps = try w.member(alloc, ID_DEPENDENT_TYPEIDS);
            try registry.writeDependencies(&w, alloc, req.type_ids);
            w.patch(deps);
            // No continuation point: everything is in this reply, and then
            // there shall be none (1.3 §7.6.3.3.4.1).
        },
    }
    w.patch(out);
    w.patch(result);
    w.patch(ret);

    // The payload is padded to 4 bytes, and the options' low bits say by
    // how much (1.3 §7.6.3.1.2).
    const pad = (4 - (w.buf.items.len - 4) % 4) % 4;
    try w.buf.appendNTimes(alloc, 0, pad);
    w.buf.items[3] = @intCast(pad);
    return w.buf.toOwnedSlice(alloc);
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Encodes a request as a client would: `big` for big-endian.
fn testRequest(alloc: std.mem.Allocator, operation: u32, ids: []const TypeKey, big: bool) ![]u8 {
    var w: Writer = .{ .origin = 4 };
    errdefer w.deinit(alloc);
    try w.bytes(alloc, &.{ 0x00, 0x07, 0x00, 0x00 });
    try w.bytes(alloc, &@as([16]u8, @splat(0xAB)));
    try w.i32_(alloc, 0);
    try w.u32_(alloc, 42);
    try w.u32_(alloc, 5);
    try w.bytes(alloc, "inst\x00");
    const call = try w.reserve(alloc);
    try w.u32_(alloc, operation);
    const in = try w.reserve(alloc);
    if (operation == GET_DEPENDENCIES_HASH) {
        // An unknown member first: skipped.
        const cp = try w.member(alloc, ID_CONTINUATION_POINT);
        try w.u32_(alloc, 0);
        w.patch(cp);
    }
    const m = try w.member(alloc, ID_TYPE_IDS);
    const seq = try w.reserve(alloc);
    try w.u32_(alloc, @intCast(ids.len + 1));
    try w.u8_(alloc, 0x04); // TK_INT32: describes itself, left out
    for (ids) |k| try wire.writeIdentifier(&w, alloc, k);
    w.patch(seq);
    w.patch(m);
    w.patch(in);
    w.patch(call);
    const bytes = try w.buf.toOwnedSlice(alloc);
    if (big) {
        // Every word this test writes is a u32 at a 4-byte offset; swap
        // them where they are lengths and numbers, not the byte runs.
        bytes[1] = 0x06;
        swapWordsAt(bytes, &.{ 20, 24, 28 });
        swapLengths(bytes, 40, ids);
    }
    return bytes;
}

fn swapWordsAt(bytes: []u8, offsets: []const usize) void {
    for (offsets) |o| std.mem.reverse(u8, bytes[o..][0..4]);
}

/// Swaps the DHEADERs, discriminator, EMHEADERs and counts after the
/// instance name, for requests of hash identifiers.
fn swapLengths(bytes: []u8, start: usize, ids: []const TypeKey) void {
    _ = ids;
    var o = start;
    // call DHEADER, operation, In DHEADER
    swapWordsAt(bytes, &.{ o, o + 4, o + 8 });
    o += 12;
    const op = std.mem.readInt(u32, bytes[start + 4 ..][0..4], .big);
    if (op == GET_DEPENDENCIES_HASH) {
        swapWordsAt(bytes, &.{ o, o + 4, o + 8 });
        o += 12;
    }
    // EMHEADER, NEXTINT, sequence DHEADER, count
    swapWordsAt(bytes, &.{ o, o + 4, o + 8, o + 12 });
}

test "a getTypes request is decoded, either endianness, and its reply carries the known types" {
    const alloc = testing.allocator;
    const md = try metadata.TestMetadata.build(alloc, &.{
        .{ .key = metadata.testHash(wire.EK_MINIMAL, 1), .object = "topic" },
        .{ .key = metadata.testHash(wire.EK_MINIMAL, 2), .object = "dep" },
    }, &.{.{ .key = metadata.testHash(wire.EK_COMPLETE, 1), .object = "complete" }});
    defer md.deinit(alloc);
    var reg = metadata.Registry.init(alloc);
    defer reg.deinit();
    try reg.register("T", md.type_information, md.type_objects);

    for ([_]bool{ false, true }) |big| {
        const ids = [_]TypeKey{ metadata.testHash(wire.EK_MINIMAL, 2), metadata.testHash(wire.EK_MINIMAL, 9) };
        const payload = try testRequest(alloc, GET_TYPES_HASH, &ids, big);
        defer alloc.free(payload);
        const req = (try decodeRequest(alloc, payload)).?;
        defer req.deinit(alloc);
        try testing.expectEqual(Operation.get_types, req.operation);
        try testing.expectEqual(@as(u32, 42), req.id.sequence_low);
        try testing.expect(req.target == null);
        try testing.expectEqual(@as(usize, 2), req.type_ids.len);
        try testing.expect(req.type_ids[0].eql(ids[0]));

        const reply = try encodeReply(alloc, &reg, &req);
        defer alloc.free(reply);
        try testing.expectEqualSlices(u8, &.{ 0x00, 0x07, 0x00 }, reply[0..3]);
        try testing.expectEqual(@as(usize, 0), reply.len % 4);
        var r: Reader = .{ .buf = reply, .pos = 4, .origin = 4 };
        try testing.expectEqualSlices(u8, &req.id.writer_guid, try r.bytes(16));
        _ = try r.i32_();
        try testing.expectEqual(@as(u32, 42), try r.u32_());
        try testing.expectEqual(@as(u32, 0), try r.u32_()); // REMOTE_EX_OK
        _ = try r.dheader();
        try testing.expectEqual(GET_TYPES_HASH, try r.u32_());
        _ = try r.dheader();
        try testing.expectEqual(@as(u32, 0), try r.u32_());
        const out_end = try r.dheader();
        const types = (try wire.nextMember(&r, out_end)).?;
        try testing.expectEqual(ID_TYPES, types.id);
        _ = try r.dheader();
        try testing.expectEqual(@as(u32, 1), try r.u32_());
        try testing.expect((try wire.readIdentifier(&r)).?.eql(ids[0]));
        try r.alignTo(4);
        const obj_end = try r.dheader();
        try testing.expectEqualStrings("dep", r.buf[r.pos..obj_end]);
        try r.skipTo(types.end);
        const c2m = (try wire.nextMember(&r, out_end)).?;
        try testing.expectEqual(ID_COMPLETE_TO_MINIMAL, c2m.id);
        try r.skipTo(c2m.end);
        try testing.expect((try wire.nextMember(&r, out_end)) == null);
    }
}

test "a getTypeDependencies reply lists the topic type's dependencies" {
    const alloc = testing.allocator;
    const md = try metadata.TestMetadata.build(alloc, &.{
        .{ .key = metadata.testHash(wire.EK_MINIMAL, 1), .object = "topic" },
        .{ .key = metadata.testHash(wire.EK_MINIMAL, 2), .object = "dep" },
    }, &.{.{ .key = metadata.testHash(wire.EK_COMPLETE, 1), .object = "complete" }});
    defer md.deinit(alloc);
    var reg = metadata.Registry.init(alloc);
    defer reg.deinit();
    try reg.register("T", md.type_information, md.type_objects);

    const payload = try testRequest(alloc, GET_DEPENDENCIES_HASH, &.{metadata.testHash(wire.EK_MINIMAL, 1)}, false);
    defer alloc.free(payload);
    const req = (try decodeRequest(alloc, payload)).?;
    defer req.deinit(alloc);
    try testing.expectEqual(Operation.get_dependencies, req.operation);
    const reply = try encodeReply(alloc, &reg, &req);
    defer alloc.free(reply);

    var r: Reader = .{ .buf = reply, .pos = 4 + 16 + 12, .origin = 4 };
    _ = try r.dheader();
    try testing.expectEqual(GET_DEPENDENCIES_HASH, try r.u32_());
    _ = try r.dheader();
    _ = try r.u32_();
    const out_end = try r.dheader();
    const deps = (try wire.nextMember(&r, out_end)).?;
    try testing.expectEqual(ID_DEPENDENT_TYPEIDS, deps.id);
    _ = try r.dheader();
    try testing.expectEqual(@as(u32, 1), try r.u32_());
    _ = try r.dheader();
    try testing.expect((try wire.readIdentifier(&r)).?.eql(metadata.testHash(wire.EK_MINIMAL, 2)));
    try testing.expectEqual(@as(u32, 4 + "dep".len), try r.u32_());
    try r.skipTo(deps.end);
    // The reply is complete, so it has no continuation point.
    try testing.expect((try wire.nextMember(&r, out_end)) == null);
}

test "a request's instance name gives the participant it is for" {
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x0f, 0x57, 0xa0, 0x18, 0x00, 0xfe, 0x30, 0, 0, 0, 0 }, &targetPrefix("dds.builtin.TOS.010f57a01800fe3000000000000001c1").?);
    // Only the GUID prefix matters: the entity id may be left out.
    try testing.expect(targetPrefix("dds.builtin.TOS.010f57a01800fe3000000000") != null);
    // Anything else names no participant, and any server may answer.
    try testing.expect(targetPrefix("") == null);
    try testing.expect(targetPrefix("inst") == null);
    try testing.expect(targetPrefix("dds.builtin.TOS.010f57a0") == null);
    try testing.expect(targetPrefix("dds.builtin.TOS.010f57a01800fe30000000zz") == null);
}

test "requests that aren't XCDR2, are cut short, or name another operation" {
    const alloc = testing.allocator;
    const payload = try testRequest(alloc, GET_TYPES_HASH, &.{metadata.testHash(wire.EK_MINIMAL, 1)}, false);
    defer alloc.free(payload);
    // Every request cut short fails, freeing what it took.
    var i: usize = 0;
    while (i < payload.len) : (i += 1) {
        if (decodeRequest(alloc, payload[0..i])) |maybe| {
            if (maybe) |req| req.deinit(alloc);
            return error.TestExpectedError;
        } else |_| {}
    }
    var xcdr1 = try alloc.dupe(u8, payload);
    defer alloc.free(xcdr1);
    xcdr1[1] = 0x01;
    try testing.expectError(error.UnsupportedEncoding, decodeRequest(alloc, xcdr1));

    const other = try testRequest(alloc, 0x1234, &.{}, false);
    defer alloc.free(other);
    try testing.expect((try decodeRequest(alloc, other)) == null);
}

test "decoding a request failing to allocate frees what it took" {
    const alloc = testing.allocator;
    const payload = try testRequest(alloc, GET_TYPES_HASH, &.{ metadata.testHash(wire.EK_MINIMAL, 1), metadata.testHash(wire.EK_MINIMAL, 2) }, false);
    defer alloc.free(payload);
    const Ctx = struct {
        fn run(a: std.mem.Allocator, p: []const u8) !void {
            const req = (try decodeRequest(a, p)).?;
            req.deinit(a);
        }
    };
    try testing.checkAllAllocationFailures(alloc, Ctx.run, .{payload});
}
