//! The model of a type that DynamicType (DDS-XTypes 1.3 §7.5.2.8)
//! describes, built from complete TypeObjects (Annex B): kinds, member
//! names and ids, flags, bounds, union cases and enumeration literals.
//! Aliases are resolved away. Internal for now (`docs/design/dynamic-data.md`).
//!
//! A graph is immutable once built and owns everything it holds. Types refer
//! to each other by index, so recursive types are fine. Only XCDR2
//! little-endian TypeObjects are read, as zidl generates them.

const std = @import("std");
const wire = @import("wire.zig");
const type_object = @import("type_object.zig");
const assignability = @import("assignability.zig");

const TypeKey = wire.TypeKey;
const Reader = wire.Reader;
const to = type_object;

pub const Error = type_object.Error || error{
    /// A TypeObject the source doesn't have.
    MissingTypeObject,
    /// A type the graph can't hold: an annotation type, a bitset wider
    /// than 64 bits, or an alias or base chain that loops.
    Unsupported,
};

pub const Index = u32;

pub const Kind = enum(u8) {
    boolean,
    byte,
    int8,
    uint8,
    int16,
    uint16,
    int32,
    uint32,
    int64,
    uint64,
    float32,
    float64,
    float128,
    char8,
    char16,
    string8,
    string16,
    enumeration,
    bitmask,
    bitset,
    structure,
    union_,
    sequence,
    array,
    map,

    /// Primitives, characters, enumerations, bitmasks and bitsets: what is
    /// serialized as one fixed-size value.
    pub fn isScalar(k: Kind) bool {
        return switch (k) {
            .string8, .string16, .structure, .union_, .sequence, .array, .map => false,
            else => true,
        };
    }
};

pub const Extensibility = to.Extensibility;

pub const Member = struct {
    name: []const u8,
    id: u32,
    flags: u16,
    type: Index,

    pub fn isOptional(m: Member) bool {
        return m.flags & to.IS_OPTIONAL != 0;
    }
};

pub const Case = struct {
    name: []const u8,
    id: u32,
    flags: u16,
    type: Index,
    labels: []const i32,

    pub fn isDefault(c: Case) bool {
        return c.flags & to.IS_DEFAULT != 0;
    }
};

pub const Literal = struct {
    name: []const u8,
    value: i32,
    /// `@default_literal`: the enumeration's default.
    default: bool,
};

pub const Type = struct {
    kind: Kind,
    data: Data = .none,

    pub const Data = union(enum) {
        none,
        /// Strings: 0 is unbounded.
        bound: u32,
        enumeration: Enumeration,
        bitmask: Bitmask,
        /// Bitsets: how many bits they hold.
        bits: u16,
        structure: Structure,
        union_: Union,
        sequence: Collection,
        array: Array,
        map: Map,
    };

    pub const Enumeration = struct {
        bit_bound: u16,
        literals: []const Literal,

        /// The literal flagged as default, else the first (1.3 §7.3.1.2.1.13).
        pub fn defaultValue(e: Enumeration) i32 {
            for (e.literals) |l| if (l.default) return l.value;
            return if (e.literals.len > 0) e.literals[0].value else 0;
        }
    };

    pub const Bitmask = struct {
        bit_bound: u16,
        /// The bits its flags name.
        mask: u64,
    };

    pub const Structure = struct {
        extensibility: Extensibility,
        /// The base type's members, then the type's own, in serialization
        /// order.
        members: []const Member,
    };

    pub const Union = struct {
        extensibility: Extensibility,
        discriminator: Index,
        cases: []const Case,
    };

    pub const Collection = struct { bound: u32, element: Index };

    pub const Array = struct {
        dims: []const u32,
        element: Index,
        /// The product of the dimensions.
        count: u64,
    };

    pub const Map = struct { bound: u32, key: Index, element: Index };
};

pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    types: []const Type,
    root: Index,

    pub fn deinit(self: *Graph) void {
        const parent = self.arena.child_allocator;
        self.arena.deinit();
        parent.destroy(self);
    }

    pub fn get(self: *const Graph, i: Index) *const Type {
        return &self.types[i];
    }

    /// The member of structure `i` named `name`, base members included.
    pub fn member(self: *const Graph, i: Index, name: []const u8) ?struct { index: usize, member: *const Member } {
        const t = self.get(i);
        if (t.kind != .structure) return null;
        for (t.data.structure.members, 0..) |*m, n| {
            if (std.mem.eql(u8, m.name, name)) return .{ .index = n, .member = m };
        }
        return null;
    }
};

/// The longest member or literal name read.
const max_name = 256;
/// Deepest chain of aliases, bases and nested identifiers followed.
const max_depth = 32;

/// Builds the graph of the type `root`, a complete identifier, from the
/// complete TypeObjects `source` has. Caller owns the graph.
pub fn build(alloc: std.mem.Allocator, source: assignability.Source, root: TypeKey) Error!*Graph {
    if (root.kind() != wire.EK_COMPLETE) return error.Invalid;
    const g = try alloc.create(Graph);
    errdefer alloc.destroy(g);
    g.arena = .init(alloc);
    errdefer g.arena.deinit();
    var b: Builder = .{ .arena = g.arena.allocator(), .source = source };
    defer b.memo.deinit(alloc);
    defer b.bases.deinit(alloc);
    defer b.types.deinit(alloc);
    b.gpa = alloc;
    g.root = try b.key(root, 0);
    try b.flattenBases();
    g.types = try g.arena.allocator().dupe(Type, b.types.items);
    return g;
}

const Builder = struct {
    gpa: std.mem.Allocator = undefined,
    /// Names, literals, members and dims: freed with the graph.
    arena: std.mem.Allocator,
    source: assignability.Source,
    types: std.ArrayList(Type) = .empty,
    /// Complete identifiers already resolved, to their types' indexes.
    memo: std.ArrayHashMapUnmanaged(TypeKey, Index, assignability.KeyContext, true) = .empty,
    /// Structures with a base type, whose members are joined once every
    /// type is built.
    bases: std.ArrayList(struct { index: Index, base: Index }) = .empty,

    fn add(b: *Builder, t: Type) Error!Index {
        const i: Index = @intCast(b.types.items.len);
        try b.types.append(b.gpa, t);
        return i;
    }

    fn ref(b: *Builder, r: to.TypeRef, depth: usize) Error!Index {
        if (depth > max_depth) return error.Unsupported;
        return switch (r) {
            .primitive => |p| b.add(.{ .kind = try primitiveKind(p) }),
            .string => |s| b.add(.{ .kind = if (s.wide) .string16 else .string8, .data = .{ .bound = s.bound } }),
            .sequence => |s| b.add(.{ .kind = .sequence, .data = .{ .sequence = .{ .bound = s.bound, .element = try b.ref(s.element.*, depth + 1) } } }),
            .array => |a| b.add(.{ .kind = .array, .data = .{ .array = try b.array(a, depth) } }),
            .map => |m| b.add(.{ .kind = .map, .data = .{ .map = .{
                .bound = m.bound,
                .key = try b.ref(m.key.*, depth + 1),
                .element = try b.ref(m.element.*, depth + 1),
            } } }),
            .key => |k| b.key(k, depth + 1),
        };
    }

    fn array(b: *Builder, a: to.TypeRef.Array, depth: usize) Error!Type.Array {
        var n: u64 = 1;
        for (a.dims) |d| n = std.math.mul(u64, n, d) catch return error.Unsupported;
        return .{ .dims = try b.arena.dupe(u32, a.dims), .element = try b.ref(a.element.*, depth + 1), .count = n };
    }

    fn key(b: *Builder, k: TypeKey, depth: usize) Error!Index {
        if (depth > max_depth) return error.Unsupported;
        if (k.kind() != wire.EK_COMPLETE) return error.Invalid;
        if (b.memo.get(k)) |i| return i;
        const bytes = b.source.object(k) orelse return error.MissingTypeObject;
        var r: Reader = .{ .buf = bytes };
        const end = try r.dheader(); // TypeObject is @appendable
        if (try r.u8_() != wire.EK_COMPLETE) return error.Invalid;
        const tk = try r.u8_();
        if (tk == to.TK_ALIAS) {
            // An alias is its related type. A loop through aliases alone
            // never reaches a type, and fails on depth.
            _ = try r.u16_(); // AliasTypeFlag
            try r.skipTo(try r.dheader()); // CompleteAliasHeader
            const body = try r.dheader();
            _ = try r.u16_(); // AliasMemberFlag
            const related = try to.readIdentifier(b.arena, &r);
            try r.skipTo(body);
            if (r.pos > end) return error.Invalid;
            const i = try b.ref(related, depth + 1);
            try b.memo.put(b.gpa, k, i);
            return i;
        }
        // Reserved before decoding, so members can refer back to it.
        const i = try b.add(.{ .kind = .structure });
        try b.memo.put(b.gpa, k, i);
        // Decoding adds the types it names, which can move `types`: the
        // slot is found only once it returns.
        const t = try b.decode(tk, &r, i, depth);
        b.types.items[i] = t;
        if (r.pos > end) return error.Invalid;
        return i;
    }

    fn name(b: *Builder, r: *Reader) Error![]const u8 {
        return b.arena.dupe(u8, try r.string(max_name));
    }

    fn count(r: *Reader, end: usize, min_size: usize) wire.Error!u32 {
        const n = try r.u32_();
        if (r.pos > end or n > (end - r.pos) / min_size) return error.Invalid;
        return n;
    }

    /// CompleteCollectionElement (@appendable): its type.
    fn element(b: *Builder, r: *Reader, depth: usize) Error!Index {
        const end = try r.dheader();
        _ = try r.u16_(); // CollectionElementFlag
        const id = try to.readIdentifier(b.arena, r);
        try r.skipTo(end);
        return b.ref(id, depth + 1);
    }

    /// CompleteCollectionHeader (@appendable): its bound.
    fn bound(r: *Reader) wire.Error!u32 {
        const header = try r.dheader();
        const n = try r.u32_();
        try r.skipTo(header);
        return n;
    }

    /// CompleteEnumeratedHeader (@appendable): its bit bound.
    fn bitBound(r: *Reader) wire.Error!u16 {
        const header = try r.dheader();
        const n = try r.u16_();
        try r.skipTo(header);
        return n;
    }

    fn decode(b: *Builder, tk: u8, r: *Reader, self_index: Index, depth: usize) Error!Type {
        switch (tk) {
            to.TK_STRUCTURE => {
                const ext = try to.extensibilityOf(try r.u16_());
                // CompleteStructHeader (@appendable): the base, then detail.
                const header = try r.dheader();
                const base: ?to.TypeRef = if (r.pos < r.buf.len and r.buf[r.pos] == to.TK_NONE) blk: {
                    r.pos += 1;
                    break :blk null;
                } else try to.readIdentifier(b.arena, r);
                try r.skipTo(header);
                const seq = try r.dheader();
                const members = try b.arena.alloc(Member, try count(r, seq, 12));
                for (members) |*m| {
                    const me = try r.dheader();
                    m.id = try r.u32_();
                    m.flags = try r.u16_();
                    const id = try to.readIdentifier(b.arena, r);
                    m.name = try b.name(r); // CompleteMemberDetail starts with it
                    try r.skipTo(me);
                    m.type = try b.ref(id, depth + 1);
                }
                try r.skipTo(seq);
                if (base) |bt| {
                    const bi = try b.ref(bt, depth + 1);
                    try b.bases.append(b.gpa, .{ .index = self_index, .base = bi });
                }
                return .{ .kind = .structure, .data = .{ .structure = .{ .extensibility = ext, .members = members } } };
            },
            to.TK_UNION => {
                const ext = try to.extensibilityOf(try r.u16_());
                try r.skipTo(try r.dheader()); // CompleteUnionHeader: detail
                const disc = try r.dheader();
                _ = try r.u16_();
                const disc_id = try to.readIdentifier(b.arena, r);
                try r.skipTo(disc);
                const seq = try r.dheader();
                const cases = try b.arena.alloc(Case, try count(r, seq, 16));
                for (cases) |*c| {
                    const ce = try r.dheader();
                    c.id = try r.u32_();
                    c.flags = try r.u16_();
                    const id = try to.readIdentifier(b.arena, r);
                    const labels = try b.arena.alloc(i32, try count(r, ce, 4));
                    for (labels) |*l| l.* = try r.i32_();
                    c.labels = labels;
                    c.name = try b.name(r);
                    try r.skipTo(ce);
                    c.type = try b.ref(id, depth + 1);
                }
                try r.skipTo(seq);
                const d = try b.ref(disc_id, depth + 1);
                return .{ .kind = .union_, .data = .{ .union_ = .{ .extensibility = ext, .discriminator = d, .cases = cases } } };
            },
            to.TK_ENUM => {
                _ = try r.u16_(); // EnumTypeFlag
                const bit_bound = try bitBound(r);
                const seq = try r.dheader();
                const literals = try b.arena.alloc(Literal, try count(r, seq, 16));
                for (literals) |*l| {
                    const le = try r.dheader();
                    const common = try r.dheader();
                    l.value = try r.i32_();
                    l.default = try r.u16_() & to.IS_DEFAULT != 0;
                    try r.skipTo(common);
                    l.name = try b.name(r);
                    try r.skipTo(le);
                }
                try r.skipTo(seq);
                if (bit_bound == 0 or bit_bound > 32) return error.Invalid;
                return .{ .kind = .enumeration, .data = .{ .enumeration = .{ .bit_bound = bit_bound, .literals = literals } } };
            },
            to.TK_BITMASK => {
                const body = try r.dheader();
                _ = try r.u16_();
                const bit_bound = try bitBound(r);
                if (bit_bound == 0 or bit_bound > 64) return error.Invalid;
                const seq = try r.dheader();
                var mask: u64 = 0;
                for (0..try count(r, seq, 12)) |_| {
                    const fe = try r.dheader();
                    const position = try r.u16_();
                    if (position >= bit_bound) return error.Invalid;
                    mask |= @as(u64, 1) << @intCast(position);
                    try r.skipTo(fe);
                }
                try r.skipTo(seq);
                try r.skipTo(body);
                return .{ .kind = .bitmask, .data = .{ .bitmask = .{ .bit_bound = bit_bound, .mask = mask } } };
            },
            to.TK_BITSET => {
                const body = try r.dheader();
                _ = try r.u16_();
                try r.skipTo(try r.dheader()); // CompleteBitsetHeader: detail
                const seq = try r.dheader();
                var bits: u32 = 0;
                for (0..try count(r, seq, 16)) |_| {
                    const fe = try r.dheader();
                    const position = try r.u16_();
                    _ = try r.u16_();
                    const bitcount = try r.u8_();
                    bits = @max(bits, @as(u32, position) + bitcount);
                    try r.skipTo(fe);
                }
                try r.skipTo(seq);
                try r.skipTo(body);
                if (bits > 64) return error.Unsupported;
                return .{ .kind = .bitset, .data = .{ .bits = @intCast(bits) } };
            },
            to.TK_SEQUENCE => {
                _ = try r.u16_();
                const n = try bound(r);
                return .{ .kind = .sequence, .data = .{ .sequence = .{ .bound = n, .element = try b.element(r, depth) } } };
            },
            to.TK_ARRAY => {
                const body = try r.dheader();
                _ = try r.u16_();
                const header = try r.dheader();
                const dims = try b.arena.alloc(u32, try count(r, header, 4));
                if (dims.len == 0) return error.Invalid;
                for (dims) |*d| d.* = try r.u32_();
                try r.skipTo(header);
                const e = try b.element(r, depth);
                try r.skipTo(body);
                var n: u64 = 1;
                for (dims) |d| n = std.math.mul(u64, n, d) catch return error.Unsupported;
                return .{ .kind = .array, .data = .{ .array = .{ .dims = dims, .element = e, .count = n } } };
            },
            to.TK_MAP => {
                _ = try r.u16_();
                const n = try bound(r);
                const k = try b.element(r, depth);
                return .{ .kind = .map, .data = .{ .map = .{ .bound = n, .key = k, .element = try b.element(r, depth) } } };
            },
            // Annotation types describe no data.
            else => return error.Unsupported,
        }
    }

    /// Puts each base type's members before the derived type's own, as
    /// they are serialized (1.3 §7.4.3.5.3).
    fn flattenBases(b: *Builder) Error!void {
        // A chain is joined from its root down, however the bases were
        // found: each pass joins those whose base needs no more joining.
        var pending = b.bases.items.len;
        const done = try b.gpa.alloc(bool, pending);
        defer b.gpa.free(done);
        @memset(done, false);
        while (pending > 0) {
            var progress = false;
            for (b.bases.items, done) |e, *d| {
                if (d.*) continue;
                const waiting = for (b.bases.items, done) |o, od| {
                    if (!od and o.index == e.base) break true;
                } else false;
                if (waiting) continue;
                const base = b.types.items[e.base];
                if (base.kind != .structure) return error.Invalid;
                const derived = &b.types.items[e.index].data.structure;
                if (derived.extensibility != base.data.structure.extensibility) return error.Invalid;
                const own = derived.members;
                const all = try b.arena.alloc(Member, base.data.structure.members.len + own.len);
                @memcpy(all[0..base.data.structure.members.len], base.data.structure.members);
                @memcpy(all[base.data.structure.members.len..], own);
                derived.members = all;
                d.* = true;
                pending -= 1;
                progress = true;
            }
            if (!progress) return error.Unsupported; // a base chain that loops
        }
    }
};

fn primitiveKind(tk: u8) Error!Kind {
    return switch (tk) {
        0x01 => .boolean,
        0x02 => .byte,
        0x03 => .int16,
        0x04 => .int32,
        0x05 => .int64,
        0x06 => .uint16,
        0x07 => .uint32,
        0x08 => .uint64,
        0x09 => .float32,
        0x0A => .float64,
        0x0B => .float128,
        0x0C => .int8,
        0x0D => .uint8,
        to.TK_CHAR8 => .char8,
        to.TK_CHAR16 => .char16,
        else => error.Invalid,
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────
// Graphs of zidl's generated TypeObjects are checked in
// test/xtypes/dynamic_view_test.zig; these cover what generated code never
// produces.

const testing = std.testing;
const Writer = wire.Writer;
const metadata = @import("metadata.zig");

const OneObject = struct {
    key: TypeKey,
    bytes: []const u8,
    fn object(ctx: *const anyopaque, k: TypeKey) ?[]const u8 {
        const self: *const OneObject = @ptrCast(@alignCast(ctx));
        return if (self.key.eql(k)) self.bytes else null;
    }
    fn source(self: *const OneObject) assignability.Source {
        return .{ .ctx = self, .objectFn = object };
    }
};

test "an alias of itself, a minimal root and a missing object fail" {
    const k = metadata.testHash(wire.EK_COMPLETE, 1);
    var w: Writer = .{};
    defer w.deinit(testing.allocator);
    const a = testing.allocator;
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_COMPLETE);
    try w.u8_(a, to.TK_ALIAS);
    try w.u16_(a, 0);
    const header = try w.reserve(a);
    w.patch(header);
    const body = try w.reserve(a);
    try w.u16_(a, 0);
    try wire.writeIdentifier(&w, a, k);
    w.patch(body);
    w.patch(dh);
    const one: OneObject = .{ .key = k, .bytes = w.buf.items };
    try testing.expectError(error.Unsupported, build(a, one.source(), k));
    try testing.expectError(error.Invalid, build(a, one.source(), metadata.testHash(wire.EK_MINIMAL, 1)));
    try testing.expectError(error.MissingTypeObject, build(a, one.source(), metadata.testHash(wire.EK_COMPLETE, 2)));
}

test "an annotation type and a truncated object fail" {
    const a = testing.allocator;
    const k = metadata.testHash(wire.EK_COMPLETE, 1);
    var w: Writer = .{};
    defer w.deinit(a);
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_COMPLETE);
    try w.u8_(a, 0x50); // TK_ANNOTATION
    w.patch(dh);
    var one: OneObject = .{ .key = k, .bytes = w.buf.items };
    try testing.expectError(error.Unsupported, build(a, one.source(), k));
    one.bytes = w.buf.items[0..5];
    try testing.expect(std.meta.isError(build(a, one.source(), k)));
}

/// A complete TypeObject of kind `tk`, its body written by `body`.
fn testObject(a: std.mem.Allocator, w: *Writer, tk: u8, body: anytype) !void {
    const dh = try w.reserve(a);
    try w.u8_(a, wire.EK_COMPLETE);
    try w.u8_(a, tk);
    try body.write(a, w);
    w.patch(dh);
}

/// A CompleteCollectionElement of int32.
fn testElement(a: std.mem.Allocator, w: *Writer) !void {
    const e = try w.reserve(a);
    try w.u16_(a, 0);
    try w.u8_(a, 0x04); // TK_INT32
    try w.u16_(a, 0); // CompleteElementDetail: neither annotation
    w.patch(e);
}

/// A CompleteCollectionHeader with `bound`.
fn testHeader(a: std.mem.Allocator, w: *Writer, bound_: u32) !void {
    const h = try w.reserve(a);
    try w.u32_(a, bound_);
    w.patch(h);
}

test "collection objects, which zidl names by plain identifiers, decode" {
    const a = testing.allocator;
    const k = metadata.testHash(wire.EK_COMPLETE, 7);
    const Seq = struct {
        fn write(_: @This(), al: std.mem.Allocator, w: *Writer) !void {
            try w.u16_(al, 0);
            try testHeader(al, w, 5);
            try testElement(al, w);
        }
    };
    const Arr = struct {
        fn write(_: @This(), al: std.mem.Allocator, w: *Writer) !void {
            const body = try w.reserve(al);
            try w.u16_(al, 0);
            const header = try w.reserve(al);
            try w.u32_(al, 2);
            try w.u32_(al, 3);
            try w.u32_(al, 4);
            w.patch(header);
            try testElement(al, w);
            w.patch(body);
        }
    };
    const Map = struct {
        fn write(_: @This(), al: std.mem.Allocator, w: *Writer) !void {
            try w.u16_(al, 0);
            try testHeader(al, w, 9);
            try testElement(al, w);
            try testElement(al, w);
        }
    };
    const Enum = struct {
        fn write(_: @This(), al: std.mem.Allocator, w: *Writer) !void {
            try w.u16_(al, 0);
            const h = try w.reserve(al);
            try w.u16_(al, 32);
            w.patch(h);
            const seq = try w.reserve(al);
            try w.u32_(al, 0);
            w.patch(seq);
        }
    };
    {
        var w: Writer = .{};
        defer w.deinit(a);
        try testObject(a, &w, to.TK_SEQUENCE, Seq{});
        const one: OneObject = .{ .key = k, .bytes = w.buf.items };
        const g = try build(a, one.source(), k);
        defer g.deinit();
        const t = g.get(g.root);
        try testing.expectEqual(Kind.sequence, t.kind);
        try testing.expectEqual(@as(u32, 5), t.data.sequence.bound);
        try testing.expectEqual(Kind.int32, g.get(t.data.sequence.element).kind);
    }
    {
        var w: Writer = .{};
        defer w.deinit(a);
        try testObject(a, &w, to.TK_ARRAY, Arr{});
        const one: OneObject = .{ .key = k, .bytes = w.buf.items };
        const g = try build(a, one.source(), k);
        defer g.deinit();
        const t = g.get(g.root);
        try testing.expectEqual(Kind.array, t.kind);
        try testing.expectEqualSlices(u32, &.{ 3, 4 }, t.data.array.dims);
        try testing.expectEqual(@as(u64, 12), t.data.array.count);
        try testing.expectEqual(Kind.int32, g.get(t.data.array.element).kind);
    }
    {
        var w: Writer = .{};
        defer w.deinit(a);
        try testObject(a, &w, to.TK_MAP, Map{});
        const one: OneObject = .{ .key = k, .bytes = w.buf.items };
        const g = try build(a, one.source(), k);
        defer g.deinit();
        const t = g.get(g.root);
        try testing.expectEqual(Kind.map, t.kind);
        try testing.expectEqual(@as(u32, 9), t.data.map.bound);
        try testing.expectEqual(Kind.int32, g.get(t.data.map.key).kind);
        try testing.expectEqual(Kind.int32, g.get(t.data.map.element).kind);
    }
    {
        var w: Writer = .{};
        defer w.deinit(a);
        try testObject(a, &w, to.TK_ENUM, Enum{});
        const one: OneObject = .{ .key = k, .bytes = w.buf.items };
        const g = try build(a, one.source(), k);
        defer g.deinit();
        // With no literals, the default is 0.
        try testing.expectEqual(@as(i32, 0), g.get(g.root).data.enumeration.defaultValue());
    }
}
