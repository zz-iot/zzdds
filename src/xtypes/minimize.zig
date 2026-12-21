//! The minimal TypeObject of a complete one (DDS-XTypes 1.3 §7.3.4.4,
//! Annex B). A TypeLookup server asked for a minimal TypeObject may send the
//! complete one instead (§7.6.3.3.4.2), from which the receiver reconstructs
//! the minimal one: names become their name hashes, type details and
//! annotations are left out, and each complete identifier becomes the
//! minimal identifier of the same type. Members keep their order (§7.3.4.5).
//!
//! The result is XCDR2 little-endian from its DHEADER, as identifiers hash
//! it. Only XCDR2 little-endian is read.

const std = @import("std");
const wire = @import("wire.zig");
const type_object = @import("type_object.zig");

const TypeKey = wire.TypeKey;
const Reader = wire.Reader;
const Writer = wire.Writer;
const to = type_object;

pub const Error = type_object.Error || error{Unmapped};

/// The minimal identifier of the type a complete identifier names, or null
/// when it isn't known.
pub const Map = struct {
    ctx: *anyopaque,
    mapFn: *const fn (ctx: *anyopaque, complete: TypeKey) error{OutOfMemory}!?TypeKey,

    fn map(self: Map, complete: TypeKey) Error!TypeKey {
        return (try self.mapFn(self.ctx, complete)) orelse error.Unmapped;
    }
};

/// A member name's hash: the first 4 bytes of the MD5 of its UTF-8, with
/// no NUL (Annex B, NameHash).
pub fn nameHash(name: []const u8) [4]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(name, &digest, .{});
    return digest[0..4].*;
}

/// The longest MemberName.
const max_name = 256;
/// Deepest nesting of plain collection identifiers converted.
const max_depth = 32;

/// The minimal TypeObject of the complete TypeObject `complete`, from its
/// DHEADER; caller owns it. Unmapped when `map` lacks an identifier the
/// object names.
pub fn minimize(alloc: std.mem.Allocator, complete: []const u8, m: Map) Error![]u8 {
    var w: Writer = .{};
    errdefer w.deinit(alloc);
    try convert(alloc, complete, m, &w);
    return w.buf.toOwnedSlice(alloc);
}

/// The complete identifiers `complete`, a complete TypeObject, names
/// directly, each once, appended to `out`.
pub fn references(alloc: std.mem.Allocator, complete: []const u8, out: *std.ArrayList(TypeKey)) type_object.Error!void {
    const Collect = struct {
        alloc: std.mem.Allocator,
        out: *std.ArrayList(TypeKey),

        fn record(ctx: *anyopaque, k: TypeKey) error{OutOfMemory}!?TypeKey {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (self.out.items) |o| {
                if (o.eql(k)) return k;
            }
            try self.out.append(self.alloc, k);
            return k;
        }
    };
    var c: Collect = .{ .alloc = alloc, .out = out };
    var w: Writer = .{};
    defer w.deinit(alloc);
    convert(alloc, complete, .{ .ctx = &c, .mapFn = Collect.record }, &w) catch |err| return switch (err) {
        error.Unmapped => unreachable, // every identifier maps to itself
        else => |e| e,
    };
}

fn convert(alloc: std.mem.Allocator, complete: []const u8, m: Map, w: *Writer) Error!void {
    var r: Reader = .{ .buf = complete };
    const end = try r.dheader(); // TypeObject is @appendable
    if (try r.u8_() != wire.EK_COMPLETE) return error.Invalid;
    const object = try w.reserve(alloc);
    try w.u8_(alloc, wire.EK_MINIMAL);
    const kind = try r.u8_();
    try w.u8_(alloc, kind);
    var c: Converter = .{ .alloc = alloc, .r = &r, .w = w, .map = m };
    switch (kind) {
        to.TK_ALIAS => try c.alias(),
        to.TK_STRUCTURE => try c.structure(),
        to.TK_UNION => try c.union_(),
        to.TK_ENUM => try c.enumeration(),
        to.TK_BITMASK => try c.bitmask(),
        to.TK_BITSET => try c.bitset(),
        to.TK_SEQUENCE => try c.sequence(),
        to.TK_ARRAY => try c.array(),
        to.TK_MAP => try c.map_(),
        // Annotation types are named only by annotations, which minimal
        // TypeObjects leave out.
        else => return error.Invalid,
    }
    if (r.pos > end) return error.Invalid;
    w.patch(object);
}

const Converter = struct {
    alloc: std.mem.Allocator,
    r: *Reader,
    w: *Writer,
    map: Map,

    fn copyU16(c: *Converter) Error!void {
        try c.w.u16_(c.alloc, try c.r.u16_());
    }

    fn copyU32(c: *Converter) Error!void {
        try c.w.u32_(c.alloc, try c.r.u32_());
    }

    /// CompleteMemberDetail (@final) as MinimalMemberDetail: the name's
    /// hash. The annotations after the name are skipped by the caller, which
    /// moves to the end of the enclosing @appendable member.
    fn detail(c: *Converter) Error!void {
        try c.w.bytes(c.alloc, &nameHash(try c.r.string(max_name)));
    }

    /// A sequence length, checked against the bytes left before `end`.
    fn count(c: *Converter, end: usize, min_size: usize) Error!u32 {
        const n = try c.r.u32_();
        if (c.r.pos > end or n > (end - c.r.pos) / min_size) return error.Invalid;
        try c.w.u32_(c.alloc, n);
        return n;
    }

    fn identifier(c: *Converter) Error!void {
        return c.identifierDepth(0);
    }

    fn identifierDepth(c: *Converter, depth: usize) Error!void {
        if (depth > max_depth) return error.Invalid;
        const start = c.r.pos;
        const d = try c.r.u8_();
        switch (d) {
            wire.EK_COMPLETE, wire.TI_STRONGLY_CONNECTED_COMPONENT => {
                c.r.pos = start;
                const k = (try wire.readIdentifier(c.r)).?;
                if (k.kind() != wire.EK_COMPLETE) return error.Invalid;
                try wire.writeIdentifier(c.w, c.alloc, try c.map.map(k));
            },
            // The primitives and characters describe themselves. A complete
            // TypeObject names no minimal identifier.
            0x01...0x0D, to.TK_CHAR8, to.TK_CHAR16 => try c.w.u8_(c.alloc, d),
            0x70, 0x72 => { // strings with an SBound
                try c.w.u8_(c.alloc, d);
                try c.w.u8_(c.alloc, try c.r.u8_());
            },
            0x71, 0x73 => { // strings with an LBound
                try c.w.u8_(c.alloc, d);
                try c.copyU32();
            },
            0x80, 0x81, 0x90, 0x91, 0xA0, 0xA1 => {
                try c.w.u8_(c.alloc, d);
                // PlainCollectionHeader: the element's equivalence kind,
                // complete or both, then its CollectionElementFlag.
                const eq = try c.r.u8_();
                try c.w.u8_(c.alloc, switch (eq) {
                    wire.EK_COMPLETE => wire.EK_MINIMAL,
                    wire.EK_BOTH => wire.EK_BOTH,
                    else => return error.Invalid,
                });
                try c.copyU16();
                switch (d) {
                    0x80, 0xA0 => try c.w.u8_(c.alloc, try c.r.u8_()), // SBound
                    0x81, 0xA1 => try c.copyU32(), // LBound
                    0x90 => { // SBoundSeq
                        const n = try c.r.u32_();
                        try c.w.u32_(c.alloc, n);
                        try c.w.bytes(c.alloc, try c.r.bytes(n));
                    },
                    else => { // LBoundSeq
                        const n = try c.r.u32_();
                        if (n > (c.r.buf.len - c.r.pos) / 4) return error.Truncated;
                        try c.w.u32_(c.alloc, n);
                        for (0..n) |_| try c.copyU32();
                    },
                }
                try c.identifierDepth(depth + 1); // element
                if (d == 0xA0 or d == 0xA1) {
                    try c.copyU16(); // key flags
                    try c.identifierDepth(depth + 1); // key
                }
            },
            else => return error.Invalid,
        }
    }

    /// Complete...Header (@appendable) with only a CompleteTypeDetail, as an
    /// empty minimal header (@appendable).
    fn emptyHeader(c: *Converter) Error!void {
        try c.r.skipTo(try c.r.dheader());
        const h = try c.w.reserve(c.alloc);
        c.w.patch(h);
    }

    fn alias(c: *Converter) Error!void {
        try c.copyU16(); // AliasTypeFlag
        try c.emptyHeader();
        // CompleteAliasBody (@appendable): CommonAliasBody, then annotations.
        const body = try c.r.dheader();
        const out = try c.w.reserve(c.alloc);
        try c.copyU16();
        try c.identifier();
        try c.r.skipTo(body);
        c.w.patch(out);
    }

    fn structure(c: *Converter) Error!void {
        try c.copyU16(); // StructTypeFlag
        // CompleteStructHeader (@appendable): the base type, then its detail.
        const header = try c.r.dheader();
        const out = try c.w.reserve(c.alloc);
        if (c.r.pos < c.r.buf.len and c.r.buf[c.r.pos] == to.TK_NONE) {
            c.r.pos += 1;
            try c.w.u8_(c.alloc, to.TK_NONE);
        } else try c.identifier();
        try c.r.skipTo(header);
        c.w.patch(out);
        const seq = try c.r.dheader();
        const seq_out = try c.w.reserve(c.alloc);
        for (0..try c.count(seq, 12)) |_| {
            // CompleteStructMember (@appendable): CommonStructMember, then
            // CompleteMemberDetail.
            const me = try c.r.dheader();
            const me_out = try c.w.reserve(c.alloc);
            try c.copyU32(); // member_id
            try c.copyU16(); // member_flags
            try c.identifier();
            try c.detail();
            try c.r.skipTo(me);
            c.w.patch(me_out);
        }
        try c.r.skipTo(seq);
        c.w.patch(seq_out);
    }

    fn union_(c: *Converter) Error!void {
        try c.copyU16(); // UnionTypeFlag
        try c.emptyHeader();
        // CompleteDiscriminatorMember (@appendable): the common part, then
        // annotations.
        const disc = try c.r.dheader();
        const disc_out = try c.w.reserve(c.alloc);
        try c.copyU16();
        try c.identifier();
        try c.r.skipTo(disc);
        c.w.patch(disc_out);
        const seq = try c.r.dheader();
        const seq_out = try c.w.reserve(c.alloc);
        for (0..try c.count(seq, 16)) |_| {
            const ce = try c.r.dheader();
            const ce_out = try c.w.reserve(c.alloc);
            try c.copyU32(); // member_id
            try c.copyU16(); // member_flags
            try c.identifier();
            for (0..try c.count(ce, 4)) |_| try c.copyU32(); // labels
            try c.detail();
            try c.r.skipTo(ce);
            c.w.patch(ce_out);
        }
        try c.r.skipTo(seq);
        c.w.patch(seq_out);
    }

    /// CompleteEnumeratedHeader (@appendable): the bit bound, then detail.
    fn bitBoundHeader(c: *Converter) Error!void {
        const header = try c.r.dheader();
        const out = try c.w.reserve(c.alloc);
        try c.copyU16();
        try c.r.skipTo(header);
        c.w.patch(out);
    }

    fn enumeration(c: *Converter) Error!void {
        try c.copyU16(); // EnumTypeFlag
        try c.bitBoundHeader();
        const seq = try c.r.dheader();
        const seq_out = try c.w.reserve(c.alloc);
        for (0..try c.count(seq, 16)) |_| {
            const le = try c.r.dheader();
            const le_out = try c.w.reserve(c.alloc);
            // CommonEnumeratedLiteral is @appendable.
            const common = try c.r.dheader();
            const common_out = try c.w.reserve(c.alloc);
            try c.copyU32(); // value
            try c.copyU16(); // flags
            try c.r.skipTo(common);
            c.w.patch(common_out);
            try c.detail();
            try c.r.skipTo(le);
            c.w.patch(le_out);
        }
        try c.r.skipTo(seq);
        c.w.patch(seq_out);
    }

    fn bitmask(c: *Converter) Error!void {
        // CompleteBitmaskType is @appendable.
        const body = try c.r.dheader();
        const body_out = try c.w.reserve(c.alloc);
        try c.copyU16(); // BitmaskTypeFlag
        try c.bitBoundHeader();
        const seq = try c.r.dheader();
        const seq_out = try c.w.reserve(c.alloc);
        for (0..try c.count(seq, 12)) |_| {
            const fe = try c.r.dheader();
            const fe_out = try c.w.reserve(c.alloc);
            try c.copyU16(); // position
            try c.copyU16(); // flags
            try c.detail();
            try c.r.skipTo(fe);
            c.w.patch(fe_out);
        }
        try c.r.skipTo(seq);
        c.w.patch(seq_out);
        try c.r.skipTo(body);
        c.w.patch(body_out);
    }

    fn bitset(c: *Converter) Error!void {
        // CompleteBitsetType is @appendable.
        const body = try c.r.dheader();
        const body_out = try c.w.reserve(c.alloc);
        try c.copyU16(); // BitsetTypeFlag
        try c.emptyHeader();
        const seq = try c.r.dheader();
        const seq_out = try c.w.reserve(c.alloc);
        for (0..try c.count(seq, 16)) |_| {
            const fe = try c.r.dheader();
            const fe_out = try c.w.reserve(c.alloc);
            // CommonBitfield: position, flags, bitcount, holder_type.
            try c.copyU16();
            try c.copyU16();
            try c.w.bytes(c.alloc, try c.r.bytes(2));
            try c.detail();
            try c.r.skipTo(fe);
            c.w.patch(fe_out);
        }
        try c.r.skipTo(seq);
        c.w.patch(seq_out);
        try c.r.skipTo(body);
        c.w.patch(body_out);
    }

    /// CompleteCollectionHeader (@appendable): the bound, then an optional
    /// detail.
    fn collectionHeader(c: *Converter) Error!void {
        const header = try c.r.dheader();
        const out = try c.w.reserve(c.alloc);
        try c.copyU32();
        try c.r.skipTo(header);
        c.w.patch(out);
    }

    /// CompleteCollectionElement (@appendable): CommonCollectionElement,
    /// then CompleteElementDetail.
    fn element(c: *Converter) Error!void {
        const end = try c.r.dheader();
        const out = try c.w.reserve(c.alloc);
        try c.copyU16();
        try c.identifier();
        try c.r.skipTo(end);
        c.w.patch(out);
    }

    fn sequence(c: *Converter) Error!void {
        try c.copyU16(); // CollectionTypeFlag
        try c.collectionHeader();
        try c.element();
    }

    fn array(c: *Converter) Error!void {
        // CompleteArrayType is @appendable; MinimalArrayType is @final.
        const body = try c.r.dheader();
        try c.copyU16(); // CollectionTypeFlag
        // CompleteArrayHeader (@appendable): the bounds, then detail.
        const header = try c.r.dheader();
        const out = try c.w.reserve(c.alloc);
        for (0..try c.count(header, 4)) |_| try c.copyU32();
        try c.r.skipTo(header);
        c.w.patch(out);
        try c.element();
        try c.r.skipTo(body);
    }

    fn map_(c: *Converter) Error!void {
        try c.copyU16(); // CollectionTypeFlag
        try c.collectionHeader();
        try c.element(); // key
        try c.element();
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testHash(kind: u8, fill: u8) TypeKey {
    var h: [15]u8 = @splat(fill);
    h[0] = kind;
    return .{ .hash = h };
}

/// Maps the complete identifiers it knows, as `pairs` lists them.
const TestMap = struct {
    pairs: []const [2]TypeKey,

    fn map(ctx: *anyopaque, k: TypeKey) error{OutOfMemory}!?TypeKey {
        const self: *TestMap = @ptrCast(@alignCast(ctx));
        for (self.pairs) |p| if (p[0].eql(k)) return p[1];
        return null;
    }
};

fn testString(w: *Writer, a: std.mem.Allocator, s: []const u8) !void {
    try w.u32_(a, @intCast(s.len + 1));
    try w.bytes(a, s);
    try w.u8_(a, 0);
}

/// Writes, as `eq` names it, a plain map<string<300>, sequence<T, 300>, 300>
/// with T the type `elem` names, then a plain long[2][300], then wstring<5>.
fn testIdentifiers(w: *Writer, a: std.mem.Allocator, eq: u8, elem: TypeKey) !void {
    try w.bytes(a, &.{ 0xA1, eq }); // TI_PLAIN_MAP_LARGE
    try w.u16_(a, 0x1000);
    try w.u32_(a, 300);
    try w.bytes(a, &.{ 0x81, eq }); // element: TI_PLAIN_SEQUENCE_LARGE
    try w.u16_(a, 0x1000);
    try w.u32_(a, 300);
    try wire.writeIdentifier(w, a, elem);
    try w.u16_(a, 0x2000); // key flags
    try w.u8_(a, 0x71); // TI_STRING8_LARGE
    try w.u32_(a, 300);
    try w.bytes(a, &.{ 0x91, wire.EK_BOTH }); // TI_PLAIN_ARRAY_LARGE
    try w.u16_(a, 0);
    try w.u32_(a, 2);
    try w.u32_(a, 2);
    try w.u32_(a, 300);
    try w.u8_(a, 0x04);
    try w.bytes(a, &.{ 0x72, 5 }); // TI_STRING16_SMALL
}

test "a name hash is Annex B's" {
    try testing.expectEqualSlices(u8, &.{ 0x70, 0xDD, 0xA5, 0xDF }, &nameHash("color"));
}

test "identifiers keep their shape and name the minimal types at any alignment" {
    const a = testing.allocator;
    const c = testHash(wire.EK_COMPLETE, 0xC0);
    const m = testHash(wire.EK_MINIMAL, 0x30);
    var tm: TestMap = .{ .pairs = &.{.{ c, m }} };
    for (0..4) |lead| {
        var in: Writer = .{};
        defer in.deinit(a);
        try in.buf.appendNTimes(a, 0xEE, lead);
        try testIdentifiers(&in, a, wire.EK_COMPLETE, c);
        var want: Writer = .{};
        defer want.deinit(a);
        try want.buf.appendNTimes(a, 0xEE, lead);
        try testIdentifiers(&want, a, wire.EK_MINIMAL, m);

        var r: Reader = .{ .buf = in.buf.items, .pos = lead };
        var w: Writer = .{};
        defer w.deinit(a);
        try w.buf.appendNTimes(a, 0xEE, lead);
        var conv: Converter = .{ .alloc = a, .r = &r, .w = &w, .map = .{ .ctx = &tm, .mapFn = TestMap.map } };
        for (0..3) |_| try conv.identifier();
        try testing.expectEqual(in.buf.items.len, r.pos);
        try testing.expectEqualSlices(u8, want.buf.items, w.buf.items);
    }
}

/// A bitset, complete or minimal, of fields "lo" (3 bits) and "hi" (5).
fn testBitset(a: std.mem.Allocator, eq: u8) ![]u8 {
    var w: Writer = .{};
    errdefer w.deinit(a);
    const dh = try w.reserve(a);
    try w.bytes(a, &.{ eq, to.TK_BITSET });
    const body = try w.reserve(a);
    try w.u16_(a, 0);
    const header = try w.reserve(a);
    if (eq == wire.EK_COMPLETE) {
        try w.bytes(a, &.{ 0, 0 });
        try testString(&w, a, "M::Bits");
    }
    w.patch(header);
    const seq = try w.reserve(a);
    try w.u32_(a, 2);
    for ([_][]const u8{ "lo", "hi" }, [_]u8{ 3, 5 }, 0..) |name, bits, i| {
        const fe = try w.reserve(a);
        try w.u16_(a, @intCast(i * 3));
        try w.u16_(a, 0);
        try w.bytes(a, &.{ bits, to.TK_UINT8 });
        if (eq == wire.EK_COMPLETE) {
            try testString(&w, a, name);
            try w.bytes(a, &.{ 0, 0 });
        } else try w.bytes(a, &nameHash(name));
        w.patch(fe);
    }
    w.patch(seq);
    w.patch(body);
    w.patch(dh);
    return w.buf.toOwnedSlice(a);
}

test "a bitset's minimal TypeObject keeps its fields, with their names hashed" {
    const a = testing.allocator;
    const complete = try testBitset(a, wire.EK_COMPLETE);
    defer a.free(complete);
    const want = try testBitset(a, wire.EK_MINIMAL);
    defer a.free(want);
    var tm: TestMap = .{ .pairs = &.{} };
    const got = try minimize(a, complete, .{ .ctx = &tm, .mapFn = TestMap.map });
    defer a.free(got);
    try testing.expectEqualSlices(u8, want, got);
    _ = try type_object.decodeObject(a, got);
    var refs: std.ArrayList(TypeKey) = .empty;
    defer refs.deinit(a);
    try references(a, complete, &refs);
    try testing.expectEqual(@as(usize, 0), refs.items.len);
}

test "what isn't a complete TypeObject of a data type, or names what isn't known, fails" {
    const a = testing.allocator;
    var tm: TestMap = .{ .pairs = &.{} };
    const map: Map = .{ .ctx = &tm, .mapFn = TestMap.map };
    // A minimal TypeObject, an annotation type, a truncated one.
    const minimal_bitset = try testBitset(a, wire.EK_MINIMAL);
    defer a.free(minimal_bitset);
    try testing.expectError(error.Invalid, minimize(a, minimal_bitset, map));
    try testing.expectError(error.Invalid, minimize(a, "\x02\x00\x00\x00\xf2\x50", map));
    const complete_bitset = try testBitset(a, wire.EK_COMPLETE);
    defer a.free(complete_bitset);
    try testing.expectError(error.Truncated, minimize(a, complete_bitset[0 .. complete_bitset.len - 6], map));

    // An alias of a type no map entry is for; of a minimal identifier; of
    // an extended identifier; of a plain sequence of the wrong kind.
    const Alias = struct {
        fn of(al: std.mem.Allocator, related: []const u8) ![]u8 {
            var w: Writer = .{};
            errdefer w.deinit(al);
            const dh = try w.reserve(al);
            try w.bytes(al, &.{ wire.EK_COMPLETE, to.TK_ALIAS });
            try w.u16_(al, 0);
            const header = try w.reserve(al);
            try w.bytes(al, &.{ 0, 0 });
            try testString(&w, al, "M::A");
            w.patch(header);
            const body = try w.reserve(al);
            try w.u16_(al, 0);
            try w.bytes(al, related);
            try w.bytes(al, &.{ 0, 0 });
            w.patch(body);
            w.patch(dh);
            return w.buf.toOwnedSlice(al);
        }
    };
    const cases = [_]struct { related: []const u8, err: Error }{
        .{ .related = &testHash(wire.EK_COMPLETE, 1).hash, .err = error.Unmapped },
        .{ .related = &testHash(wire.EK_MINIMAL, 1).hash, .err = error.Invalid },
        .{ .related = "\xee", .err = error.Invalid },
        .{ .related = "\x80\xf1\x00\x00\x05\x04", .err = error.Invalid },
    };
    for (cases) |cs| {
        const bytes = try Alias.of(a, cs.related);
        defer a.free(bytes);
        try testing.expectError(cs.err, minimize(a, bytes, map));
    }
    // Plain sequences nested to the depth limit, and past it.
    for ([_]usize{ max_depth, max_depth + 1 }) |depth| {
        var in: Writer = .{};
        defer in.deinit(a);
        // `depth` sequences put the long at that depth.
        for (0..depth) |_| {
            try in.bytes(a, &.{ 0x80, wire.EK_BOTH });
            try in.u16_(a, 0);
            try in.u8_(a, 5);
        }
        try in.u8_(a, 0x04);
        var r: Reader = .{ .buf = in.buf.items };
        var w: Writer = .{};
        defer w.deinit(a);
        var conv: Converter = .{ .alloc = a, .r = &r, .w = &w, .map = map };
        if (depth == max_depth) {
            try conv.identifier();
            try testing.expectEqualSlices(u8, in.buf.items, w.buf.items);
        } else try testing.expectError(error.Invalid, conv.identifier());
    }
}
