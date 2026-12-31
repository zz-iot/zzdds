//! Reads named fields straight from a serialized sample, guided by its
//! type's graph (`dynamic_type.zig`), for ContentFilteredTopic and
//! QueryCondition (`docs/design/dynamic-data.md`).
//!
//! A sample is read as the reader's own type, under the rules zidl's
//! generated decoders follow: an appendable member past the end of its
//! DHEADER, or a mutable member the sample lacks, takes its default; unknown
//! mutable members are skipped; an absent `@optional` member has no value.
//! XCDR1 (plain and PL_CDR) and XCDR2, either byte order.
//!
//! Nothing allocates. Strings borrow the payload, so a result lives as long
//! as it does; only wide strings are transcoded, into the caller's scratch.
//! What isn't needed is skipped by its length where the encoding gives one.

const std = @import("std");
const zidl_cdr = @import("zidl_cdr");
const dt = @import("dynamic_type.zig");

const Graph = dt.Graph;
const Index = dt.Index;
const Kind = dt.Kind;
const Reader = zidl_cdr.CdrReader;

/// The most members a path names, `a.b.c` being three.
pub const max_steps = 8;
/// The most paths one batch reads.
pub const max_paths = 8;
/// Deepest nesting of aggregates skipped.
const max_depth = 64;
/// The longest wide string transcoded, in code units.
const max_wide = 512;

pub const Value = union(enum) {
    int: i64,
    uint: u64,
    float32: f32,
    float: f64,
    float128: f128,
    string: []const u8,
};

pub const Outcome = union(enum) {
    value: Value,
    /// The sample lacks the member, which isn't optional: this is the
    /// default its TypeObject gives. A member's `@default(value)` isn't in
    /// TypeObjects, so the caller decides whether to trust it.
    defaulted: Value,
    /// An `@optional` member, or one enclosing it, that the sample doesn't
    /// have.
    absent,
    /// A value the result can't hold: a wide string longer than the
    /// scratch or `max_wide`.
    unavailable,
    /// The payload doesn't decode as far as this field.
    malformed,
};

/// A field's members, resolved once against a graph.
pub const Path = struct {
    /// Each step's member, as its index in the enclosing structure's
    /// members.
    steps: [max_steps]u16 = undefined,
    len: u8 = 0,
    /// The field's type.
    leaf: Index = 0,

    /// The path `name` names in `g`'s root, dot-separated, or null when a
    /// step names no member, passes through what isn't a structure, or ends
    /// at what a filter can't compare.
    pub fn compile(g: *const Graph, name: []const u8) ?Path {
        var p: Path = .{};
        var t = g.root;
        var it = std.mem.splitScalar(u8, name, '.');
        while (it.next()) |part| {
            if (p.len == max_steps) return null;
            const m = g.member(t, part) orelse return null;
            p.steps[p.len] = std.math.cast(u16, m.index) orelse return null;
            p.len += 1;
            t = m.member.type;
        }
        if (p.len == 0 or !comparable(g.get(t).kind)) return null;
        p.leaf = t;
        return p;
    }
};

fn comparable(k: Kind) bool {
    return switch (k) {
        .structure, .union_, .sequence, .array, .map, .bitset => false,
        else => true,
    };
}

/// Reads one field. `scratch` holds a wide string's UTF-8.
pub fn read(g: *const Graph, payload: []const u8, path: *const Path, scratch: []u8) Outcome {
    var out: [1]Outcome = undefined;
    readAll(g, payload, &.{path.*}, &out, &.{scratch});
    return out[0];
}

/// Reads several fields in one pass over the payload: `out[i]` is
/// `paths[i]`'s, transcoding into `scratch[i]`. At most `max_paths`.
pub fn readAll(g: *const Graph, payload: []const u8, paths: []const Path, out: []Outcome, scratch: []const []u8) void {
    std.debug.assert(paths.len <= max_paths and out.len == paths.len and scratch.len == paths.len);
    for (out) |*o| o.* = .malformed;
    // Only a structure's members compile to paths.
    if (paths.len == 0) return;
    var r = Reader.init(payload) catch return;
    var all: [max_paths]u8 = undefined;
    for (0..paths.len) |i| all[i] = @intCast(i);
    var w: Walk = .{ .g = g, .paths = paths, .out = out, .scratch = scratch };
    w.structure(&r, g.root, 0, all[0..paths.len], false, 0) catch return;
}

const Error = error{Malformed};

const Walk = struct {
    g: *const Graph,
    paths: []const Path,
    out: []Outcome,
    scratch: []const []u8,

    /// Reads structure `t` at path step `level` for the paths `want`, each
    /// still undecided. `more`: whether the caller reads past it, so it
    /// must be left at its end.
    fn structure(w: *Walk, r: *Reader, t: Index, level: u8, want: []const u8, more: bool, depth: usize) Error!void {
        if (depth > max_depth) return error.Malformed;
        const s = w.g.get(t).data.structure;
        switch (s.extensibility) {
            .mutable => return w.mutable(r, s.members, level, want, more, depth),
            .final => return w.ordered(r, s.members, level, want, more, depth, false),
            .appendable => {
                if (!r.isXcdr2()) return w.ordered(r, s.members, level, want, more, depth, true);
                const end = r.readMutableDheader() catch return error.Malformed;
                var window = r.window(end) catch return error.Malformed;
                defer window.close();
                errdefer window.cancel();
                return w.ordered(r, s.members, level, want, false, depth, true);
            },
        }
    }

    /// Final and appendable structures: members in order. An appendable
    /// one ends where its input does, and members past there take their
    /// defaults.
    fn ordered(w: *Walk, r: *Reader, members: []const dt.Member, level: u8, want: []const u8, more: bool, depth: usize, appendable: bool) Error!void {
        var left = want.len;
        for (members, 0..) |m, mi| {
            if (left == 0 and !more) return;
            var here: [max_paths]u8 = undefined;
            const n = w.select(want, level, mi, &here);
            if (appendable and r.remaining() == 0) {
                w.missing(here[0..n], level, m);
                left -= n;
                continue;
            }
            if (m.isOptional()) {
                var scope = r.beginOptionalMember(@intCast(m.id)) catch return error.Malformed;
                defer scope.close();
                if (!scope.present) {
                    for (here[0..n]) |p| w.out[p] = .absent;
                } else try w.member(r, m, here[0..n], level, depth);
            } else try w.member(r, m, here[0..n], level, depth);
            left -= n;
        }
    }

    fn mutable(w: *Walk, r: *Reader, members: []const dt.Member, level: u8, want: []const u8, more: bool, depth: usize) Error!void {
        const frame = r.beginMutableRead() catch return error.Malformed;
        var window: ?Reader.Window = if (frame.end) |end| (r.window(end) catch return error.Malformed) else null;
        defer if (window) |*x| x.close();
        errdefer if (window) |*x| x.cancel();
        var seen: [max_paths]bool = @splat(false);
        var left = want.len;
        while (r.nextMember(frame) catch return error.Malformed) |h| {
            const mi = for (members, 0..) |m, i| {
                if (m.id == h.member_id) break i;
            } else null;
            if (mi == null and h.must_understand) return error.Malformed;
            var scope = r.openMember(h) catch return error.Malformed;
            defer scope.close();
            errdefer scope.cancel();
            const i = mi orelse continue;
            var here: [max_paths]u8 = undefined;
            const n = w.select(want, level, i, &here);
            for (here[0..n]) |p| {
                if (seen[p]) return error.Malformed; // a member twice
                seen[p] = true;
            }
            try w.member(r, members[i], here[0..n], level, depth);
            left -= n;
            // XCDR1's list ends at a sentinel: stop early only when nothing
            // follows; XCDR2's window skips the rest.
            if (left == 0 and (!more or frame.end != null)) break;
        }
        for (want) |p| {
            if (seen[p]) continue;
            const m = members[w.paths[p].steps[level]];
            if (m.isOptional()) w.out[p] = .absent else w.missing(&.{p}, level, m);
        }
    }

    /// The paths of `want` whose step `level` is member `mi`.
    fn select(w: *const Walk, want: []const u8, level: u8, mi: usize, here: *[max_paths]u8) usize {
        var n: usize = 0;
        for (want) |p| if (w.paths[p].steps[level] == mi) {
            here[n] = p;
            n += 1;
        };
        return n;
    }

    /// Paths through member `m`, which the sample lacks: their fields take
    /// their defaults, unless an optional member lies on the way.
    fn missing(w: *Walk, here: []const u8, level: u8, m: dt.Member) void {
        for (here) |p| {
            const path = &w.paths[p];
            var t = m.type;
            var optional = m.isOptional();
            var l = level + 1;
            while (l < path.len) : (l += 1) {
                const inner = w.g.get(t).data.structure.members[path.steps[l]];
                optional = optional or inner.isOptional();
                t = inner.type;
            }
            w.out[p] = if (optional) .absent else .{ .defaulted = defaultOf(w.g, path.leaf) };
        }
    }

    /// Reads member `m` for the paths `here` (none: skips it).
    fn member(w: *Walk, r: *Reader, m: dt.Member, here: []const u8, level: u8, depth: usize) Error!void {
        if (here.len == 0) return skip(w.g, r, m.type, depth + 1);
        var leaves = false;
        var inner: [max_paths]u8 = undefined;
        var n: usize = 0;
        for (here) |p| {
            if (w.paths[p].len == level + 1) leaves = true else {
                inner[n] = p;
                n += 1;
            }
        }
        if (leaves) {
            // A path ends here, so no other path goes deeper: the member is
            // a comparable leaf, not a structure.
            std.debug.assert(n == 0);
            // Distinct names never resolve to one path, so the member is
            // one path's.
            std.debug.assert(here.len == 1);
            const p = here[0];
            w.out[p] = if (readValue(w.g, r, m.type, w.scratch[p])) |v| .{ .value = v } else |err| switch (err) {
                // Read past, but too long to transcode.
                error.WideStringTooLong => .unavailable,
                else => {
                    w.out[p] = .malformed;
                    return error.Malformed;
                },
            };
            return;
        }
        try w.structure(r, m.type, level + 1, inner[0..n], true, depth + 1);
    }
};

fn defaultOf(g: *const Graph, t: Index) Value {
    const ty = g.get(t);
    return switch (ty.kind) {
        .boolean, .int8, .int16, .int32, .int64 => .{ .int = 0 },
        .enumeration => .{ .int = ty.data.enumeration.defaultValue() },
        .float32 => .{ .float32 = 0 },
        .float64 => .{ .float = 0 },
        .float128 => .{ .float128 = 0 },
        .string8, .string16 => .{ .string = "" },
        else => .{ .uint = 0 },
    };
}

/// Serialized width: 1, 2, 4 or 8 bytes for `bits` bits.
fn holderWidth(bits: u16) usize {
    return if (bits <= 8) 1 else if (bits <= 16) 2 else if (bits <= 32) 4 else 8;
}

/// The wire size of a primitive, or null for what isn't one.
fn primitiveSize(k: Kind) ?usize {
    return switch (k) {
        .boolean, .byte, .int8, .uint8, .char8 => 1,
        .int16, .uint16, .char16 => 2,
        .int32, .uint32, .float32 => 4,
        .int64, .uint64, .float64 => 8,
        .float128 => 16,
        else => null,
    };
}

fn readUnsigned(r: *Reader, width: usize) !u64 {
    return switch (width) {
        1 => try r.readU8(),
        2 => try r.readU16(),
        4 => try r.readU32(),
        else => try r.readU64(),
    };
}

fn readValue(g: *const Graph, r: *Reader, t: Index, scratch: []u8) !Value {
    const ty = g.get(t);
    return switch (ty.kind) {
        .boolean => .{ .int = @intFromBool(try r.readBool()) },
        .byte, .uint8 => .{ .uint = try r.readU8() },
        .char8 => .{ .uint = try r.readChar() },
        .char16 => .{ .uint = try r.readWchar() },
        .uint16 => .{ .uint = try r.readU16() },
        .uint32 => .{ .uint = try r.readU32() },
        .uint64 => .{ .uint = try r.readU64() },
        .int8 => .{ .int = try r.readI8() },
        .int16 => .{ .int = try r.readI16() },
        .int32 => .{ .int = try r.readI32() },
        .int64 => .{ .int = try r.readI64() },
        .float32 => .{ .float32 = try r.readF32() },
        .float64 => .{ .float = try r.readF64() },
        .float128 => .{ .float128 = try r.readF128() },
        .enumeration => {
            const e = ty.data.enumeration;
            const raw = try readUnsigned(r, holderWidth(e.bit_bound));
            for (e.literals) |l| {
                if (@as(u32, @bitCast(l.value)) & widthMask(holderWidth(e.bit_bound)) == raw) return .{ .int = l.value };
            }
            return error.UnknownEnumerator;
        },
        .bitmask => {
            const b = ty.data.bitmask;
            return .{ .uint = try readUnsigned(r, holderWidth(b.bit_bound)) & b.mask };
        },
        .string8 => .{ .string = try r.readStringZeroCopy() },
        .string16 => {
            const view = try zidl_cdr.cdr_strings.readWstring(r.data, &r.pos, cap(r), r.order());
            if (view.len() > max_wide) return error.WideStringTooLong;
            var units: [max_wide]u16 = undefined;
            for (units[0..view.len()], 0..) |*u, i| u.* = view.codeUnit(i);
            return .{ .string = zidl_cdr.utf16ToUtf8(units[0..view.len()], scratch) orelse return error.WideStringTooLong };
        },
        else => error.NotComparable,
    };
}

fn widthMask(width: usize) u32 {
    return if (width >= 4) 0xFFFF_FFFF else (@as(u32, 1) << @intCast(width * 8)) - 1;
}

/// The largest alignment: XCDR1 aligns 8-byte values to 8, XCDR2 to 4.
fn cap(r: *const Reader) usize {
    return if (r.isXcdr2()) 4 else 8;
}

/// Whether XCDR2 delimits a collection of `element`: all but primitives.
fn delimited(g: *const Graph, element: Index) bool {
    return primitiveSize(g.get(element).kind) == null;
}

/// Moves past a value of type `t`. The skipping functions recurse through
/// one another, so their error set is spelled out as anyerror; every error
/// means the same here.
fn skip(g: *const Graph, r: *Reader, t: Index, depth: usize) Error!void {
    skipValue(g, r, t, depth) catch return error.Malformed;
}

fn skipValue(g: *const Graph, r: *Reader, t: Index, depth: usize) anyerror!void {
    if (depth > max_depth) return error.TooDeep;
    const ty = g.get(t);
    if (primitiveSize(ty.kind)) |n| return r.skipPrimitives(1, n);
    switch (ty.kind) {
        .enumeration => _ = try readUnsigned(r, holderWidth(ty.data.enumeration.bit_bound)),
        .bitmask => _ = try readUnsigned(r, holderWidth(ty.data.bitmask.bit_bound)),
        .bitset => _ = try readUnsigned(r, holderWidth(ty.data.bits)),
        .string8 => try r.skipString(),
        .string16 => try r.skipWstring(),
        .structure => {
            const s = ty.data.structure;
            switch (s.extensibility) {
                .mutable => try r.skipMutable(),
                .appendable => if (r.isXcdr2()) {
                    try r.seekTo(try r.readMutableDheader());
                } else try skipMembers(g, r, s.members, depth, true),
                .final => try skipMembers(g, r, s.members, depth, false),
            }
        },
        .union_ => {
            const u = ty.data.union_;
            switch (u.extensibility) {
                .mutable => try r.skipMutable(),
                .appendable => if (r.isXcdr2()) {
                    try r.seekTo(try r.readMutableDheader());
                } else try skipUnion(g, r, u, depth),
                .final => try skipUnion(g, r, u, depth),
            }
        },
        .sequence => {
            const s = ty.data.sequence;
            if (r.isXcdr2() and delimited(g, s.element)) return r.seekTo(try r.readMutableDheader());
            const n = try r.readU32();
            try skipRun(g, r, s.element, n, depth);
        },
        .array => {
            const a = ty.data.array;
            if (r.isXcdr2() and delimited(g, a.element)) return r.seekTo(try r.readMutableDheader());
            try skipRun(g, r, a.element, a.count, depth);
        },
        .map => {
            const m = ty.data.map;
            if (r.isXcdr2() and (delimited(g, m.key) or delimited(g, m.element))) return r.seekTo(try r.readMutableDheader());
            const n = try r.readU32();
            for (0..n) |_| {
                const start = r.pos;
                try skipValue(g, r, m.key, depth + 1);
                try skipValue(g, r, m.element, depth + 1);
                if (r.pos == start) break; // empty pairs: the rest are too
            }
        },
        else => unreachable,
    }
}

/// `n` values of `element`, one after another.
fn skipRun(g: *const Graph, r: *Reader, element: Index, n: u64, depth: usize) anyerror!void {
    if (primitiveSize(g.get(element).kind)) |size| {
        if (n > r.remaining()) return error.EndOfStream;
        return r.skipPrimitives(@intCast(n), size);
    }
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        const start = r.pos;
        try skipValue(g, r, element, depth + 1);
        // An empty value takes no bytes; nor do the rest.
        if (r.pos == start) break;
    }
}

fn skipMembers(g: *const Graph, r: *Reader, members: []const dt.Member, depth: usize, appendable: bool) anyerror!void {
    for (members) |m| {
        if (appendable and r.remaining() == 0) return;
        if (m.isOptional()) {
            var scope = try r.beginOptionalMember(@intCast(m.id));
            defer scope.close();
            if (scope.present) try skipValue(g, r, m.type, depth + 1);
        } else try skipValue(g, r, m.type, depth + 1);
    }
}

fn skipUnion(g: *const Graph, r: *Reader, u: dt.Type.Union, depth: usize) anyerror!void {
    const d = try discriminator(g, r, u.discriminator);
    for (u.cases) |c| {
        for (c.labels) |l| if (l == d) return skipValue(g, r, c.type, depth + 1);
    }
    for (u.cases) |c| if (c.isDefault()) return skipValue(g, r, c.type, depth + 1);
}

fn discriminator(g: *const Graph, r: *Reader, t: Index) !i64 {
    const ty = g.get(t);
    return switch (ty.kind) {
        .boolean => @intFromBool(try r.readBool()),
        .byte, .uint8, .char8 => try r.readU8(),
        .int8 => try r.readI8(),
        .int16 => try r.readI16(),
        .uint16, .char16 => try r.readU16(),
        .int32 => try r.readI32(),
        .uint32 => try r.readU32(),
        .int64 => try r.readI64(),
        .uint64 => @bitCast(try r.readU64()),
        .enumeration => @intCast(try readUnsigned(r, holderWidth(ty.data.enumeration.bit_bound))),
        else => error.InvalidDiscriminator,
    };
}

test "a member past the 65536th compiles to no path" {
    const a = std.testing.allocator;
    const g = try a.create(Graph);
    g.arena = .init(a);
    defer g.deinit();
    const arena = g.arena.allocator();
    const members = try arena.alloc(dt.Member, 70_000);
    for (members, 0..) |*m, i| m.* = .{ .name = try std.fmt.allocPrint(arena, "m{d}", .{i}), .id = @intCast(i), .flags = 0, .type = 1 };
    const types = try arena.alloc(dt.Type, 2);
    types[0] = .{ .kind = .structure, .data = .{ .structure = .{ .extensibility = .final, .members = members } } };
    types[1] = .{ .kind = .int32 };
    g.types = types;
    g.root = 0;
    try std.testing.expect(Path.compile(g, "m65535") != null);
    try std.testing.expect(Path.compile(g, "m65536") == null);
}
