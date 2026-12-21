//! Minimal TypeObjects and TypeIdentifiers, decoded for assignability
//! (DDS-XTypes 1.3 §7.3.4, Annex B): what a type is made of, with member
//! names as their minimal name hashes. Only XCDR2 little-endian, as zidl
//! generates them and implementations send them.
//!
//! Decoded types live in the allocator given, normally an arena: nothing
//! here frees what it allocates piecewise.

const std = @import("std");
const wire = @import("wire.zig");

const TypeKey = wire.TypeKey;
const Reader = wire.Reader;

pub const Error = wire.Error || error{OutOfMemory};

/// Type kinds (1.3 §7.3.4.1) and identifier discriminators (§7.3.4.2).
pub const TK_NONE: u8 = 0x00;
pub const TK_BOOLEAN: u8 = 0x01;
pub const TK_BYTE: u8 = 0x02;
pub const TK_UINT16: u8 = 0x06;
pub const TK_UINT32: u8 = 0x07;
pub const TK_UINT64: u8 = 0x08;
pub const TK_UINT8: u8 = 0x0D;
pub const TK_CHAR8: u8 = 0x10;
pub const TK_CHAR16: u8 = 0x11;
pub const TK_ALIAS: u8 = 0x30;
pub const TK_ENUM: u8 = 0x40;
pub const TK_BITMASK: u8 = 0x41;
pub const TK_STRUCTURE: u8 = 0x51;
pub const TK_UNION: u8 = 0x52;
pub const TK_BITSET: u8 = 0x53;
pub const TK_SEQUENCE: u8 = 0x60;
pub const TK_ARRAY: u8 = 0x61;
pub const TK_MAP: u8 = 0x62;

const TI_STRING8_SMALL: u8 = 0x70;
const TI_STRING8_LARGE: u8 = 0x71;
const TI_STRING16_SMALL: u8 = 0x72;
const TI_STRING16_LARGE: u8 = 0x73;
const TI_PLAIN_SEQUENCE_SMALL: u8 = 0x80;
const TI_PLAIN_SEQUENCE_LARGE: u8 = 0x81;
const TI_PLAIN_ARRAY_SMALL: u8 = 0x90;
const TI_PLAIN_ARRAY_LARGE: u8 = 0x91;
const TI_PLAIN_MAP_SMALL: u8 = 0xA0;
const TI_PLAIN_MAP_LARGE: u8 = 0xA1;

/// TypeFlag extensibility bits (1.3 §7.3.4.3).
pub const IS_FINAL: u16 = 0x0001;
pub const IS_APPENDABLE: u16 = 0x0002;
pub const IS_MUTABLE: u16 = 0x0004;
const EXTENSIBILITY_MASK: u16 = 0x0007;

/// MemberFlag bits.
pub const IS_OPTIONAL: u16 = 0x0008;
pub const IS_MUST_UNDERSTAND: u16 = 0x0010;
pub const IS_KEY: u16 = 0x0020;
pub const IS_DEFAULT: u16 = 0x0040;

/// Deepest nesting of plain collection identifiers decoded.
const max_depth = 32;

pub const Extensibility = enum { final, appendable, mutable };

/// Extensibility from TypeFlags; exactly one bit must be set.
pub fn extensibilityOf(flags: u16) wire.Error!Extensibility {
    return switch (flags & EXTENSIBILITY_MASK) {
        IS_FINAL => .final,
        IS_APPENDABLE => .appendable,
        IS_MUTABLE => .mutable,
        else => error.Invalid,
    };
}

/// A TypeIdentifier: a type described in place, or one named by its
/// TypeObject's key.
pub const TypeRef = union(enum) {
    /// TK_BOOLEAN through TK_CHAR16.
    primitive: u8,
    string: String,
    sequence: Sequence,
    array: Array,
    map: Map,
    key: TypeKey,

    /// A bound of 0 is unbounded.
    pub const String = struct { wide: bool, bound: u32 };
    pub const Sequence = struct { bound: u32, element: *const TypeRef };
    pub const Array = struct { dims: []const u32, element: *const TypeRef };
    pub const Map = struct { bound: u32, key: *const TypeRef, element: *const TypeRef };
};

pub const Member = struct {
    id: u32,
    flags: u16,
    type: TypeRef,
    name_hash: [4]u8,
};

pub const Case = struct {
    id: u32,
    flags: u16,
    type: TypeRef,
    labels: []const i32,
    name_hash: [4]u8,
};

pub const Literal = struct {
    value: i32,
    flags: u16,
    name_hash: [4]u8,
};

pub const Flag = struct {
    position: u16,
    name_hash: [4]u8,
};

/// What a minimal TypeObject describes.
pub const Type = union(enum) {
    alias: TypeRef,
    structure: Structure,
    union_: Union,
    enumeration: Enumeration,
    bitmask: Bitmask,
    /// Bitsets are compared by key alone, so their fields aren't kept.
    bitset,
    /// Collections with TypeObjects: those in a strongly connected component.
    sequence: TypeRef.Sequence,
    array: TypeRef.Array,
    map: TypeRef.Map,

    pub const Structure = struct {
        extensibility: Extensibility,
        /// Null without a base type.
        base: ?TypeRef,
        members: []const Member,
    };

    pub const Union = struct {
        extensibility: Extensibility,
        discriminator_flags: u16,
        discriminator: TypeRef,
        cases: []const Case,
    };

    pub const Enumeration = struct {
        /// Null when the sender gave none: 1.3 leaves EnumTypeFlag unused.
        extensibility: ?Extensibility,
        bit_bound: u16,
        literals: []const Literal,
    };

    pub const Bitmask = struct {
        bit_bound: u16,
        flags: []const Flag,
    };
};

/// Decodes a minimal TypeObject, from its DHEADER.
pub fn decodeObject(alloc: std.mem.Allocator, bytes: []const u8) Error!Type {
    var r: Reader = .{ .buf = bytes };
    const end = try r.dheader(); // TypeObject is @appendable
    if (try r.u8_() != wire.EK_MINIMAL) return error.Invalid;
    const t = try decodeMinimal(alloc, &r);
    if (r.pos > end) return error.Invalid;
    return t;
}

fn decodeMinimal(alloc: std.mem.Allocator, r: *Reader) Error!Type {
    switch (try r.u8_()) {
        TK_ALIAS => {
            _ = try r.u16_(); // AliasTypeFlag
            try r.skipTo(try r.dheader()); // MinimalAliasHeader: empty
            const body = try r.dheader();
            _ = try r.u16_(); // AliasMemberFlag
            const related = try readRef(alloc, r, 0);
            try r.skipTo(body);
            return .{ .alias = related };
        },
        TK_STRUCTURE => {
            const ext = try extensibilityOf(try r.u16_());
            const header = try r.dheader();
            // TK_NONE: no base type.
            const base: ?TypeRef = if (r.pos < r.buf.len and r.buf[r.pos] == TK_NONE) blk: {
                r.pos += 1;
                break :blk null;
            } else try readRef(alloc, r, 0);
            try r.skipTo(header);
            const seq = try r.dheader();
            const n = try count(r, seq, 12);
            const members = try alloc.alloc(Member, n);
            for (members) |*m| {
                const me = try r.dheader();
                m.id = try r.u32_();
                m.flags = try r.u16_();
                m.type = try readRef(alloc, r, 0);
                m.name_hash = (try r.bytes(4))[0..4].*;
                try r.skipTo(me);
            }
            try r.skipTo(seq);
            return .{ .structure = .{
                .extensibility = ext,
                .base = base,
                .members = members,
            } };
        },
        TK_UNION => {
            const ext = try extensibilityOf(try r.u16_());
            try r.skipTo(try r.dheader()); // MinimalUnionHeader: empty
            const disc = try r.dheader();
            const disc_flags = try r.u16_();
            const disc_type = try readRef(alloc, r, 0);
            try r.skipTo(disc);
            const seq = try r.dheader();
            const n = try count(r, seq, 16);
            const cases = try alloc.alloc(Case, n);
            for (cases) |*c| {
                const ce = try r.dheader();
                c.id = try r.u32_();
                c.flags = try r.u16_();
                c.type = try readRef(alloc, r, 0);
                const nl = try count(r, ce, 4);
                const labels = try alloc.alloc(i32, nl);
                for (labels) |*l| l.* = try r.i32_();
                c.labels = labels;
                c.name_hash = (try r.bytes(4))[0..4].*;
                try r.skipTo(ce);
            }
            try r.skipTo(seq);
            return .{ .union_ = .{
                .extensibility = ext,
                .discriminator_flags = disc_flags,
                .discriminator = disc_type,
                .cases = cases,
            } };
        },
        TK_ENUM => {
            const enum_flags = try r.u16_() & EXTENSIBILITY_MASK;
            const ext: ?Extensibility = if (enum_flags == 0) null else try extensibilityOf(enum_flags);
            const header = try r.dheader();
            const bit_bound = try r.u16_();
            try r.skipTo(header);
            const seq = try r.dheader();
            const n = try count(r, seq, 16);
            const literals = try alloc.alloc(Literal, n);
            for (literals) |*l| {
                const le = try r.dheader();
                const common = try r.dheader();
                l.value = try r.i32_();
                l.flags = try r.u16_();
                try r.skipTo(common);
                l.name_hash = (try r.bytes(4))[0..4].*;
                try r.skipTo(le);
            }
            try r.skipTo(seq);
            return .{ .enumeration = .{ .extensibility = ext, .bit_bound = bit_bound, .literals = literals } };
        },
        TK_BITMASK => {
            const body = try r.dheader();
            _ = try r.u16_(); // BitmaskTypeFlag
            const header = try r.dheader();
            const bit_bound = try r.u16_();
            try r.skipTo(header);
            const seq = try r.dheader();
            const n = try count(r, seq, 12);
            const flags = try alloc.alloc(Flag, n);
            for (flags) |*f| {
                const fe = try r.dheader();
                f.position = try r.u16_();
                _ = try r.u16_(); // BitflagFlag
                f.name_hash = (try r.bytes(4))[0..4].*;
                try r.skipTo(fe);
            }
            try r.skipTo(seq);
            try r.skipTo(body);
            return .{ .bitmask = .{ .bit_bound = bit_bound, .flags = flags } };
        },
        TK_BITSET => {
            try r.skipTo(try r.dheader());
            return .bitset;
        },
        TK_SEQUENCE => {
            _ = try r.u16_(); // CollectionTypeFlag
            const bound = try collectionBound(r);
            return .{ .sequence = .{ .bound = bound, .element = try readElement(alloc, r) } };
        },
        TK_ARRAY => {
            _ = try r.u16_();
            const header = try r.dheader();
            const n = try count(r, header, 4);
            if (n == 0) return error.Invalid;
            const dims = try alloc.alloc(u32, n);
            for (dims) |*d| d.* = try r.u32_();
            try r.skipTo(header);
            return .{ .array = .{ .dims = dims, .element = try readElement(alloc, r) } };
        },
        TK_MAP => {
            _ = try r.u16_();
            const bound = try collectionBound(r);
            const key = try readElement(alloc, r);
            return .{ .map = .{ .bound = bound, .key = key, .element = try readElement(alloc, r) } };
        },
        else => return error.Invalid,
    }
}

/// MinimalCollectionHeader (@appendable): its bound.
fn collectionBound(r: *Reader) wire.Error!u32 {
    const header = try r.dheader();
    const bound = try r.u32_();
    try r.skipTo(header);
    return bound;
}

/// MinimalCollectionElement (@appendable): its type.
fn readElement(alloc: std.mem.Allocator, r: *Reader) Error!*const TypeRef {
    const end = try r.dheader();
    _ = try r.u16_(); // CollectionElementFlag
    const element = try boxed(alloc, try readRef(alloc, r, 0));
    try r.skipTo(end);
    return element;
}

/// A sequence length, checked against the bytes left before `end`: each
/// element takes at least `min_size`.
fn count(r: *Reader, end: usize, min_size: usize) wire.Error!u32 {
    const n = try r.u32_();
    if (r.pos > end or n > (end - r.pos) / min_size) return error.Invalid;
    return n;
}

fn boxed(alloc: std.mem.Allocator, t: TypeRef) error{OutOfMemory}!*const TypeRef {
    const p = try alloc.create(TypeRef);
    p.* = t;
    return p;
}

/// Reads one TypeIdentifier.
pub fn readIdentifier(alloc: std.mem.Allocator, r: *Reader) Error!TypeRef {
    return readRef(alloc, r, 0);
}

fn readRef(alloc: std.mem.Allocator, r: *Reader, depth: usize) Error!TypeRef {
    if (depth > max_depth) return error.Invalid;
    const start = r.pos;
    const d = try r.u8_();
    switch (d) {
        wire.EK_MINIMAL, wire.EK_COMPLETE, wire.TI_STRONGLY_CONNECTED_COMPONENT => {
            r.pos = start;
            return .{ .key = (try wire.readIdentifier(r)).? };
        },
        0x01...0x0D, TK_CHAR8, TK_CHAR16 => return .{ .primitive = d },
        TI_STRING8_SMALL, TI_STRING16_SMALL => return .{ .string = .{ .wide = d == TI_STRING16_SMALL, .bound = try r.u8_() } },
        TI_STRING8_LARGE, TI_STRING16_LARGE => return .{ .string = .{ .wide = d == TI_STRING16_LARGE, .bound = try r.u32_() } },
        TI_PLAIN_SEQUENCE_SMALL, TI_PLAIN_SEQUENCE_LARGE, TI_PLAIN_ARRAY_SMALL, TI_PLAIN_ARRAY_LARGE, TI_PLAIN_MAP_SMALL, TI_PLAIN_MAP_LARGE => {
            // PlainCollectionHeader: EquivalenceKind, CollectionElementFlag.
            _ = try r.u8_();
            _ = try r.u16_();
            const small = d == TI_PLAIN_SEQUENCE_SMALL or d == TI_PLAIN_ARRAY_SMALL or d == TI_PLAIN_MAP_SMALL;
            switch (d) {
                TI_PLAIN_ARRAY_SMALL, TI_PLAIN_ARRAY_LARGE => {
                    const n = try r.u32_();
                    if (n == 0 or n > (r.buf.len - r.pos) / @as(usize, if (small) 1 else 4)) return error.Invalid;
                    const dims = try alloc.alloc(u32, n);
                    for (dims) |*x| x.* = if (small) try r.u8_() else try r.u32_();
                    const element = try boxed(alloc, try readRef(alloc, r, depth + 1));
                    return .{ .array = .{ .dims = dims, .element = element } };
                },
                TI_PLAIN_SEQUENCE_SMALL, TI_PLAIN_SEQUENCE_LARGE => {
                    const bound: u32 = if (small) try r.u8_() else try r.u32_();
                    const element = try boxed(alloc, try readRef(alloc, r, depth + 1));
                    return .{ .sequence = .{ .bound = bound, .element = element } };
                },
                else => {
                    const bound: u32 = if (small) try r.u8_() else try r.u32_();
                    const element = try boxed(alloc, try readRef(alloc, r, depth + 1));
                    _ = try r.u16_(); // key flags
                    const key = try boxed(alloc, try readRef(alloc, r, depth + 1));
                    return .{ .map = .{ .bound = bound, .key = key, .element = element } };
                },
            }
        },
        // Extended identifiers name nothing assignability can judge.
        else => return error.Invalid,
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const Writer = wire.Writer;

/// A minimal TypeObject whose MinimalTypeObject `body` writes.
fn object(alloc: std.mem.Allocator, w: *Writer, eq: u8, body: anytype) !void {
    const dh = try w.reserve(alloc);
    try w.u8_(alloc, eq);
    try body.write(alloc, w);
    w.patch(dh);
}

test "identifiers with large bounds, wide strings, arrays and maps decode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: Writer = .{};
    // wstring<300>
    try w.u8_(a, TI_STRING16_LARGE);
    try w.u32_(a, 300);
    // sequence<long, 300>
    try w.u8_(a, TI_PLAIN_SEQUENCE_LARGE);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.alignTo(a, 2);
    try w.bytes(a, &.{ 1, 0 });
    try w.u32_(a, 300);
    try w.u8_(a, 0x04);
    // long[2][300]
    try w.u8_(a, TI_PLAIN_ARRAY_LARGE);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.alignTo(a, 2);
    try w.bytes(a, &.{ 1, 0 });
    try w.u32_(a, 2);
    try w.u32_(a, 2);
    try w.u32_(a, 300);
    try w.u8_(a, 0x04);
    // map<char, long, 300>
    try w.u8_(a, TI_PLAIN_MAP_LARGE);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.alignTo(a, 2);
    try w.bytes(a, &.{ 1, 0 });
    try w.u32_(a, 300);
    try w.u8_(a, 0x04);
    try w.alignTo(a, 2);
    try w.bytes(a, &.{ 1, 0 });
    try w.u8_(a, TK_CHAR8);

    var r: Reader = .{ .buf = w.buf.items };
    const s = try readIdentifier(a, &r);
    try testing.expect(s.string.wide and s.string.bound == 300);
    const q = try readIdentifier(a, &r);
    try testing.expect(q.sequence.bound == 300 and q.sequence.element.primitive == 0x04);
    const x = try readIdentifier(a, &r);
    try testing.expectEqualSlices(u32, &.{ 2, 300 }, x.array.dims);
    const m = try readIdentifier(a, &r);
    try testing.expect(m.map.bound == 300 and m.map.key.primitive == TK_CHAR8 and m.map.element.primitive == 0x04);
    try testing.expectEqual(w.buf.items.len, r.pos);
}

test "bitsets decode; complete, unknown and malformed objects don't" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Kind = struct {
        tk: u8,
        flags: u16,
        fn write(self: @This(), alloc: std.mem.Allocator, w: *Writer) !void {
            try w.u8_(alloc, self.tk);
            if (self.tk == TK_BITSET) {
                const body = try w.reserve(alloc);
                w.patch(body);
            } else if (self.tk == TK_STRUCTURE) {
                try w.alignTo(alloc, 2);
                try w.bytes(alloc, std.mem.asBytes(&self.flags));
            }
        }
    };
    var bitset: Writer = .{};
    try object(a, &bitset, wire.EK_MINIMAL, Kind{ .tk = TK_BITSET, .flags = 0 });
    try testing.expect(try decodeObject(a, bitset.buf.items) == .bitset);

    var complete: Writer = .{};
    try object(a, &complete, wire.EK_COMPLETE, Kind{ .tk = TK_BITSET, .flags = 0 });
    try testing.expectError(error.Invalid, decodeObject(a, complete.buf.items));
    var unknown: Writer = .{};
    try object(a, &unknown, wire.EK_MINIMAL, Kind{ .tk = 0x7F, .flags = 0 });
    try testing.expectError(error.Invalid, decodeObject(a, unknown.buf.items));
    // Two extensibility kinds at once.
    var flags: Writer = .{};
    try object(a, &flags, wire.EK_MINIMAL, Kind{ .tk = TK_STRUCTURE, .flags = IS_FINAL | IS_MUTABLE });
    try testing.expectError(error.Invalid, decodeObject(a, flags.buf.items));

    // An extended identifier, and an empty array.
    var r: Reader = .{ .buf = &.{0xEE} };
    try testing.expectError(error.Invalid, readIdentifier(a, &r));
    r = .{ .buf = &.{ TI_PLAIN_ARRAY_SMALL, wire.EK_MINIMAL, 1, 0, 0, 0, 0, 0 } };
    try testing.expectError(error.Invalid, readIdentifier(a, &r));
}

test "an enumeration without flags has no extensibility" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: Writer = .{};
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_MINIMAL);
    try w.u8_(a, TK_ENUM);
    try w.bytes(a, &.{ 0, 0 }); // EnumTypeFlag: unused in 1.3
    const header = try w.reserve(a);
    try w.bytes(a, &.{ 32, 0 });
    w.patch(header);
    try w.alignTo(a, 4);
    const seq = try w.reserve(a);
    try w.u32_(a, 1);
    const lit = try w.reserve(a);
    const common = try w.reserve(a);
    try w.i32_(a, 7);
    try w.bytes(a, &.{ 0, 0 });
    w.patch(common);
    try w.bytes(a, &.{ 1, 2, 3, 4 });
    w.patch(lit);
    w.patch(seq);
    w.patch(dh);
    const e = (try decodeObject(a, w.buf.items)).enumeration;
    try testing.expect(e.extensibility == null and e.bit_bound == 32);
    try testing.expectEqual(@as(i32, 7), e.literals[0].value);
}
