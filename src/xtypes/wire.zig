//! XCDR2 reading and writing for the XTypes type metadata zzdds serves:
//! TypeInformation, TypeIdentifierTypeObjectPairSeq and the TypeLookup
//! service's request and reply (DDS-XTypes 1.3 §7.3.4, §7.6.3.3).
//!
//! XCDR2 aligns nothing to more than 4 bytes, relative to the start of the
//! serialized data (after any encapsulation header). So where a
//! TypeIdentifier sits changes its padding: the same identifier has
//! different bytes at different offsets. Identifiers are therefore compared
//! as `TypeKey`s, never as bytes, and written afresh rather than copied.
//! A TypeObject always starts with its DHEADER, at a 4-byte boundary, so its
//! bytes are the same wherever it sits, and are copied.

const std = @import("std");

pub const Error = error{ Truncated, Invalid };

/// TypeIdentifier discriminators (1.3 §7.3.4.2) zzdds needs by name.
pub const EK_MINIMAL: u8 = 0xF1;
pub const EK_COMPLETE: u8 = 0xF2;
/// A plain collection whose element type describes itself.
pub const EK_BOTH: u8 = 0xF3;
pub const TI_STRONGLY_CONNECTED_COMPONENT: u8 = 0xB0;

/// EMHEADER length code 4: the member's length follows, as NEXTINT.
pub const LC_NEXTINT: u32 = 4 << 28;

/// Deepest nesting of plain collection identifiers read: a plain collection
/// names its element type, which may be another plain collection.
const max_identifier_depth = 32;

/// A position in XCDR2 data, little- or big-endian.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,
    /// Alignment is relative to here: the end of the encapsulation header.
    origin: usize = 0,
    big: bool = false,

    pub fn alignTo(self: *Reader, n: usize) Error!void {
        const rel = self.pos - self.origin;
        const pad = (n - rel % n) % n;
        if (pad > self.buf.len - self.pos) return error.Truncated;
        self.pos += pad;
    }

    pub fn bytes(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.buf.len - self.pos) return error.Truncated;
        const out = self.buf[self.pos..][0..n];
        self.pos += n;
        return out;
    }

    pub fn u8_(self: *Reader) Error!u8 {
        return (try self.bytes(1))[0];
    }

    pub fn u16_(self: *Reader) Error!u16 {
        try self.alignTo(2);
        return std.mem.readInt(u16, (try self.bytes(2))[0..2], self.endian());
    }

    pub fn u32_(self: *Reader) Error!u32 {
        try self.alignTo(4);
        return std.mem.readInt(u32, (try self.bytes(4))[0..4], self.endian());
    }

    pub fn i32_(self: *Reader) Error!i32 {
        return @bitCast(try self.u32_());
    }

    /// A DHEADER: returns where what it delimits ends.
    pub fn dheader(self: *Reader) Error!usize {
        const len = try self.u32_();
        if (len > self.buf.len - self.pos) return error.Truncated;
        return self.pos + len;
    }

    /// Moves to `end`, which a DHEADER or EMHEADER gave: an appendable type
    /// may carry members this reader doesn't know.
    pub fn skipTo(self: *Reader, end: usize) Error!void {
        if (end < self.pos or end > self.buf.len) return error.Invalid;
        self.pos = end;
    }

    /// A CDR string, without its terminating NUL.
    pub fn string(self: *Reader, max_len: usize) Error![]const u8 {
        const n = try self.u32_();
        if (n == 0 or n - 1 > max_len) return error.Invalid;
        const s = try self.bytes(n);
        if (s[n - 1] != 0) return error.Invalid;
        return s[0 .. n - 1];
    }

    fn endian(self: *const Reader) std.builtin.Endian {
        return if (self.big) .big else .little;
    }
};

/// One member of a mutable struct, from its EMHEADER.
pub const Member = struct {
    id: u32,
    /// Where the member's value starts and ends.
    start: usize,
    end: usize,
};

/// Reads the EMHEADER of the next member of a mutable struct ending at
/// `end`, or returns null at the end. The reader is left at the value.
pub fn nextMember(r: *Reader, end: usize) Error!?Member {
    if (end > r.buf.len) return error.Invalid;
    if (r.pos >= end) return null;
    // Fewer bytes than the padding to the next EMHEADER can only be padding
    // at the end: taken as such, leaving the reader at `end`.
    const pad = (4 - (r.pos - r.origin) % 4) % 4;
    if (pad >= end - r.pos) {
        r.pos = end;
        return null;
    }
    r.pos += pad;
    const em = try r.u32_();
    const id = em & 0x0FFF_FFFF;
    const lc = (em >> 28) & 0x7;
    const start = r.pos;
    const len: usize = switch (lc) {
        0 => 1,
        1 => 2,
        2 => 4,
        3 => 8,
        4 => blk: {
            const n = try r.u32_();
            break :blk n;
        },
        // NEXTINT is the first word of the value itself (a DHEADER, or a
        // sequence's length), and counts what follows it.
        5, 6, 7 => blk: {
            const n: usize = try r.u32_();
            r.pos = start;
            const unit: usize = switch (lc) {
                5 => 1,
                6 => 4,
                else => 8,
            };
            if (n > (std.math.maxInt(usize) - 4) / unit) return error.Invalid;
            break :blk 4 + n * unit;
        },
        else => unreachable,
    };
    const value_start = r.pos;
    if (len > r.buf.len - value_start or value_start + len > end) return error.Invalid;
    return .{ .id = id, .start = value_start, .end = value_start + len };
}

/// XCDR2 little-endian output. Offsets are relative to `origin`.
pub const Writer = struct {
    buf: std.ArrayList(u8) = .empty,
    origin: usize = 0,

    pub fn deinit(self: *Writer, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    pub fn alignTo(self: *Writer, alloc: std.mem.Allocator, n: usize) !void {
        const rel = self.buf.items.len - self.origin;
        const pad = (n - rel % n) % n;
        try self.buf.appendNTimes(alloc, 0, pad);
    }

    pub fn bytes(self: *Writer, alloc: std.mem.Allocator, b: []const u8) !void {
        try self.buf.appendSlice(alloc, b);
    }

    pub fn u8_(self: *Writer, alloc: std.mem.Allocator, v: u8) !void {
        try self.buf.append(alloc, v);
    }

    pub fn u16_(self: *Writer, alloc: std.mem.Allocator, v: u16) !void {
        try self.alignTo(alloc, 2);
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    pub fn u32_(self: *Writer, alloc: std.mem.Allocator, v: u32) !void {
        try self.alignTo(alloc, 4);
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try self.buf.appendSlice(alloc, &b);
    }

    pub fn i32_(self: *Writer, alloc: std.mem.Allocator, v: i32) !void {
        try self.u32_(alloc, @bitCast(v));
    }

    /// Reserves a DHEADER (or an EMHEADER's NEXTINT); `patch` fills it in.
    pub fn reserve(self: *Writer, alloc: std.mem.Allocator) !usize {
        try self.alignTo(alloc, 4);
        const at = self.buf.items.len;
        try self.buf.appendNTimes(alloc, 0, 4);
        return at;
    }

    /// Sets the length reserved at `at` to what has been written since.
    pub fn patch(self: *Writer, at: usize) void {
        const len: u32 = @intCast(self.buf.items.len - at - 4);
        std.mem.writeInt(u32, self.buf.items[at..][0..4], len, .little);
    }

    /// A mutable struct's member header with LC 4; `patch` the returned
    /// NEXTINT once the value is written.
    pub fn member(self: *Writer, alloc: std.mem.Allocator, id: u32) !usize {
        try self.u32_(alloc, LC_NEXTINT | id);
        return self.reserve(alloc);
    }
};

/// What a TypeIdentifier names, when it names a type with a TypeObject: by
/// its hash, or as a member (or, with `index` 0, the whole) of a strongly
/// connected component. Compared by value, wherever the identifier sat.
pub const TypeKey = union(enum) {
    /// EK_MINIMAL or EK_COMPLETE, then the 14-byte EquivalenceHash.
    hash: [15]u8,
    scc: Scc,

    pub const Scc = struct {
        /// EK_MINIMAL or EK_COMPLETE.
        kind: u8,
        hash: [14]u8,
        length: i32,
        index: i32,
    };

    pub fn eql(a: TypeKey, b: TypeKey) bool {
        return std.meta.eql(a, b);
    }

    pub fn kind(self: TypeKey) u8 {
        return switch (self) {
            .hash => |h| h[0],
            .scc => |s| s.kind,
        };
    }

    /// The whole component of a component member; a hash as it is.
    pub fn component(self: TypeKey) TypeKey {
        var k = self;
        if (k == .scc) k.scc.index = 0;
        return k;
    }

    pub fn format(self: TypeKey, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .hash => |h| try w.print("{x}", .{&h}),
            .scc => |s| try w.print("scc({x}{x},{d},{d})", .{ s.kind, &s.hash, s.length, s.index }),
        }
    }
};

/// Reads one TypeIdentifier. Returns its key when it names a type with a
/// TypeObject; null for one that describes its type itself (a primitive,
/// string or plain collection), which a TypeLookup service has nothing for.
pub fn readIdentifier(r: *Reader) Error!?TypeKey {
    return readIdentifierDepth(r, 0);
}

fn readIdentifierDepth(r: *Reader, depth: usize) Error!?TypeKey {
    if (depth > max_identifier_depth) return error.Invalid;
    const d = try r.u8_();
    switch (d) {
        EK_MINIMAL, EK_COMPLETE => {
            var h: [15]u8 = undefined;
            h[0] = d;
            @memcpy(h[1..], try r.bytes(14));
            return .{ .hash = h };
        },
        TI_STRONGLY_CONNECTED_COMPONENT => {
            // StronglyConnectedComponentId is @appendable.
            const end = try r.dheader();
            const k = try r.u8_(); // TypeObjectHashId, a @final union
            if (k != EK_MINIMAL and k != EK_COMPLETE) return error.Invalid;
            var s: TypeKey.Scc = .{ .kind = k, .hash = undefined, .length = 0, .index = 0 };
            @memcpy(&s.hash, try r.bytes(14));
            s.length = try r.i32_();
            s.index = try r.i32_();
            if (s.length < 1 or s.index < 0 or s.index > s.length) return error.Invalid;
            try r.skipTo(end);
            return .{ .scc = s };
        },
        // TK_NONE, the primitives, characters.
        0x00...0x0D, 0x10, 0x11 => return null,
        0x70, 0x72 => { // strings with an SBound
            _ = try r.u8_();
            return null;
        },
        0x71, 0x73 => { // strings with an LBound
            _ = try r.u32_();
            return null;
        },
        0x80, 0x81, 0x90, 0x91, 0xA0, 0xA1 => {
            // PlainCollectionHeader: EquivalenceKind, CollectionElementFlag.
            _ = try r.u8_();
            _ = try r.u16_();
            switch (d) {
                0x80, 0xA0 => _ = try r.u8_(), // SBound
                0x81, 0xA1 => _ = try r.u32_(), // LBound
                0x90 => { // SBoundSeq
                    const n = try r.u32_();
                    _ = try r.bytes(n);
                },
                else => { // LBoundSeq
                    const n = try r.u32_();
                    if (n > (r.buf.len - r.pos) / 4) return error.Truncated;
                    var i: u32 = 0;
                    while (i < n) : (i += 1) _ = try r.u32_();
                },
            }
            _ = try readIdentifierDepth(r, depth + 1); // element
            if (d == 0xA0 or d == 0xA1) {
                _ = try r.u16_(); // key flags
                _ = try readIdentifierDepth(r, depth + 1); // key
            }
            return null;
        },
        // The union's default, ExtendedTypeDefn, is @mutable: a DHEADER
        // delimits it.
        else => {
            const end = try r.dheader();
            try r.skipTo(end);
            return null;
        },
    }
}

pub fn writeIdentifier(w: *Writer, alloc: std.mem.Allocator, key: TypeKey) !void {
    switch (key) {
        .hash => |h| try w.bytes(alloc, &h),
        .scc => |s| {
            try w.u8_(alloc, TI_STRONGLY_CONNECTED_COMPONENT);
            const dh = try w.reserve(alloc);
            try w.u8_(alloc, s.kind);
            try w.bytes(alloc, &s.hash);
            try w.i32_(alloc, s.length);
            try w.i32_(alloc, s.index);
            w.patch(dh);
        },
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn sampleScc(index: i32) TypeKey {
    return .{ .scc = .{ .kind = EK_MINIMAL, .hash = @splat(0x5A), .length = 2, .index = index } };
}

test "identifiers round-trip at every alignment, and compare as keys" {
    const alloc = testing.allocator;
    var hash: [15]u8 = @splat(0x11);
    hash[0] = EK_COMPLETE;
    const keys = [_]TypeKey{ .{ .hash = hash }, sampleScc(1), sampleScc(0) };
    for (0..4) |lead| {
        var w: Writer = .{};
        defer w.deinit(alloc);
        try w.buf.appendNTimes(alloc, 0xEE, lead);
        for (keys) |k| try writeIdentifier(&w, alloc, k);
        var r: Reader = .{ .buf = w.buf.items, .pos = lead };
        for (keys) |k| try testing.expect(k.eql((try readIdentifier(&r)).?));
        try testing.expectEqual(w.buf.items.len, r.pos);
    }
    try testing.expect(sampleScc(1).component().eql(sampleScc(0)));
}

test "fully descriptive identifiers are skipped, nested ones included" {
    // map<string<10>, sequence<long>> as a plain map with small bounds, then
    // a hash identifier after it.
    const alloc = testing.allocator;
    var w: Writer = .{};
    defer w.deinit(alloc);
    try w.u8_(alloc, 0xA0); // TI_PLAIN_MAP_SMALL
    try w.u8_(alloc, EK_MINIMAL);
    try w.alignTo(alloc, 2);
    try w.bytes(alloc, &.{ 0, 0 }); // element flags
    try w.u8_(alloc, 0); // bound
    try w.u8_(alloc, 0x80); // element: TI_PLAIN_SEQUENCE_SMALL
    try w.u8_(alloc, EK_MINIMAL);
    try w.alignTo(alloc, 2);
    try w.bytes(alloc, &.{ 0, 0 });
    try w.u8_(alloc, 0);
    try w.u8_(alloc, 0x04); // TK_INT32
    try w.alignTo(alloc, 2);
    try w.bytes(alloc, &.{ 0, 0 }); // key flags
    try w.u8_(alloc, 0x70); // key: TI_STRING8_SMALL
    try w.u8_(alloc, 10);
    var hash: [15]u8 = @splat(0x22);
    hash[0] = EK_MINIMAL;
    try writeIdentifier(&w, alloc, .{ .hash = hash });

    var r: Reader = .{ .buf = w.buf.items };
    try testing.expect((try readIdentifier(&r)) == null);
    try testing.expect((try readIdentifier(&r)).?.eql(.{ .hash = hash }));
}

test "malformed identifiers are rejected" {
    // A component index past its length.
    const alloc = testing.allocator;
    var w: Writer = .{};
    defer w.deinit(alloc);
    var bad = sampleScc(1);
    bad.scc.index = 3;
    try writeIdentifier(&w, alloc, bad);
    var r: Reader = .{ .buf = w.buf.items };
    try testing.expectError(error.Invalid, readIdentifier(&r));
    // Truncated hash.
    r = .{ .buf = &.{ EK_MINIMAL, 1, 2 } };
    try testing.expectError(error.Truncated, readIdentifier(&r));
    // Plain sequences nested past the depth limit.
    var deep: Writer = .{};
    defer deep.deinit(alloc);
    for (0..max_identifier_depth + 2) |_| {
        try deep.u8_(alloc, 0x80); // TI_PLAIN_SEQUENCE_SMALL
        try deep.u8_(alloc, EK_MINIMAL);
        try deep.alignTo(alloc, 2);
        try deep.bytes(alloc, &.{ 0, 0, 0 }); // element flags, bound
    }
    try deep.u8_(alloc, 0x04);
    r = .{ .buf = deep.buf.items };
    try testing.expectError(error.Invalid, readIdentifier(&r));
}

test "nextMember takes bytes too few for an EMHEADER as padding, and stops at the end" {
    // DHEADER, a 1-byte member, 1 byte of padding: end is 10, unaligned.
    const body = [_]u8{ 6, 0, 0, 0, 1, 0, 0, 0x00, 0x2A, 0 };
    for ([_]usize{ 0, 4 }) |after| {
        var buf: [14]u8 = @splat(0xEE);
        @memcpy(buf[0..body.len], &body);
        var r: Reader = .{ .buf = buf[0 .. body.len + after] };
        const end = try r.dheader();
        const m = (try nextMember(&r, end)).?;
        try testing.expectEqual(@as(u32, 1), m.id);
        try r.skipTo(m.end);
        try testing.expect((try nextMember(&r, end)) == null);
        try testing.expectEqual(end, r.pos);
    }
}

test "nextMember reads each length code" {
    const alloc = testing.allocator;
    var w: Writer = .{};
    defer w.deinit(alloc);
    const dh = try w.reserve(alloc);
    try w.u32_(alloc, (2 << 28) | 7); // LC 2: 4 bytes
    try w.u32_(alloc, 0xAABBCCDD);
    const m = try w.member(alloc, 9); // LC 4
    try w.bytes(alloc, "abc");
    w.patch(m);
    try w.alignTo(alloc, 4);
    try w.u32_(alloc, (6 << 28) | 11); // LC 6: NEXTINT counts 4-byte elements
    try w.u32_(alloc, 2);
    try w.u32_(alloc, 1);
    try w.u32_(alloc, 2);
    w.patch(dh);

    var r: Reader = .{ .buf = w.buf.items };
    const end = try r.dheader();
    const a = (try nextMember(&r, end)).?;
    try testing.expectEqual(@as(u32, 7), a.id);
    try testing.expectEqual(@as(usize, 4), a.end - a.start);
    try r.skipTo(a.end);
    const b = (try nextMember(&r, end)).?;
    try testing.expectEqual(@as(u32, 9), b.id);
    try testing.expectEqualStrings("abc", r.buf[b.start..b.end]);
    try r.skipTo(b.end);
    const c = (try nextMember(&r, end)).?;
    try testing.expectEqual(@as(u32, 11), c.id);
    try testing.expectEqual(@as(usize, 12), c.end - c.start);
    try r.skipTo(c.end);
    try testing.expect((try nextMember(&r, end)) == null);
}
