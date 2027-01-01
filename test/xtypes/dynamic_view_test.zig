//! The dynamic view (`zzdds.xtypes.dynamic_view`) against zidl's generated
//! field getters: on every comparable member, in XCDR1 and XCDR2 of either
//! byte order, the view finds what the generated getter finds, and filter
//! expressions decide alike through either. Then what only the view reaches
//! (nested members, aliases), writers' older types, and malformed payloads.

const std = @import("std");
const zzdds = @import("zzdds");
const zidl_cdr = @import("zidl_cdr");
const DV = @import("dynamic_view_types").DV;

const xtypes = zzdds.xtypes;
const dt = xtypes.dynamic_type;
const dv = xtypes.dynamic_view;
const filter = zzdds.dcps.filter;
const FilterValue = filter.FilterValue;
const testing = std.testing;
const alloc = testing.allocator;

/// The scratch each of the filter's batch results has.
const slot_size = @typeInfo(@FieldType(filter.FieldResult, "scratch")).array.len;

const Ext = enum { final, appendable, mutable };

const Encoding = struct { version: zidl_cdr.XcdrVersion, order: zidl_cdr.ByteOrder };
const encodings = [_]Encoding{
    .{ .version = .xcdr1, .order = .little },
    .{ .version = .xcdr1, .order = .big },
    .{ .version = .xcdr2, .order = .little },
    .{ .version = .xcdr2, .order = .big },
};

fn encode(comptime X: type, comptime ext: Ext, comptime enc: Encoding, value: X) ![]u8 {
    const W = struct {
        fn write(w: anytype, v: X) !void {
            switch (ext) {
                .final => try w.writeEncapHeader(),
                .appendable => try w.writeEncapHeaderDelimited(),
                .mutable => try w.writeEncapHeaderMutable(),
            }
            try X.serialize(w, v);
        }
    };
    return zidl_cdr.serializeAlloc(.none, enc.version, enc.order, alloc, value, W.write);
}

fn graphOf(comptime X: type) !*dt.Graph {
    var table = try xtypes.metadata.ObjectTable.init(alloc, X._xtypes.type_objects);
    defer table.deinit(alloc);
    const key = xtypes.metadata.completeKeyOf(X._xtypes.type_information).?;
    return dt.build(alloc, table.source(), key);
}

fn toFilter(v: dv.Value) FilterValue {
    return switch (v) {
        .int => |x| .{ .int = x },
        .uint => |x| .{ .uint = x },
        .float32 => |x| .{ .float32 = x },
        .float => |x| .{ .float = x },
        .float128 => |x| .{ .float128 = x },
        .string => |x| .{ .string = x },
    };
}

fn viewValue(o: dv.Outcome) ?FilterValue {
    return switch (o) {
        .value, .defaulted => |v| toFilter(v),
        .absent, .unavailable, .malformed => null,
    };
}

fn expectSame(field: []const u8, want: ?FilterValue, got: ?FilterValue) !void {
    errdefer std.debug.print("field {s}: generated {any}, view {any}\n", .{ field, want, got });
    if (want == null or got == null) return testing.expectEqual(want == null, got == null);
    try testing.expectEqual(std.meta.activeTag(want.?), std.meta.activeTag(got.?));
    switch (want.?) {
        .string => |s| try testing.expectEqualStrings(s, got.?.string),
        inline else => |x, tag| try testing.expectEqual(x, @field(got.?, @tagName(tag))),
    }
}

/// The generated getter of type support `TS`, as the filter calls it.
fn generatedGetter(comptime TS: type) filter.CdrFieldGetter {
    return .{
        .ctx = @ptrCast(@constCast(&alloc)),
        .func = TS.getFieldFromCdr,
        .get_fields = if (@hasDecl(TS, "getFieldsFromCdr")) TS.getFieldsFromCdr else null,
    };
}

/// The view as a filter getter, compiling paths on each call.
const ViewGetter = struct {
    g: *const dt.Graph,

    fn getter(self: *const ViewGetter) filter.CdrFieldGetter {
        return .{ .ctx = @ptrCast(@constCast(self)), .func = get, .get_fields = getFields };
    }

    fn get(ctx: *anyopaque, payload: []const u8, field: []const u8, scratch: []u8) ?FilterValue {
        const self: *const ViewGetter = @ptrCast(@alignCast(ctx));
        const path = dv.Path.compile(self.g, field) orelse return null;
        return viewValue(dv.read(self.g, payload, &path, scratch));
    }

    fn getFields(ctx: *anyopaque, payload: []const u8, names: []const []const u8, results: []filter.FieldResult) bool {
        const self: *const ViewGetter = @ptrCast(@alignCast(ctx));
        var paths: [dv.max_paths]dv.Path = undefined;
        var slot: [dv.max_paths]usize = undefined;
        var scratch: [dv.max_paths][]u8 = undefined;
        var n: usize = 0;
        for (names, results, 0..) |name, *r, i| {
            r.value = null;
            paths[n] = dv.Path.compile(self.g, name) orelse continue;
            slot[n] = i;
            scratch[n] = &r.scratch;
            n += 1;
        }
        var out: [dv.max_paths]dv.Outcome = undefined;
        dv.readAll(self.g, payload, paths[0..n], out[0..n], scratch[0..n]);
        for (out[0..n], slot[0..n]) |o, i| results[i].value = viewValue(o);
        return true;
    }
};

/// Each of `fields` read through `TS`'s generated getter and through the
/// view; then each expression decided through each, alone and batched.
fn checkParity(comptime X: type, comptime TS: type, comptime ext: Ext, value: X, fields: []const []const u8, exprs: []const []const u8) !void {
    const g = try graphOf(X);
    defer g.deinit();
    const view: ViewGetter = .{ .g = g };
    inline for (encodings) |enc| {
        const payload = try encode(X, ext, enc, value);
        defer alloc.free(payload);
        errdefer std.debug.print("{s} {s}\n", .{ @tagName(enc.version), @tagName(enc.order) });
        for (fields) |field| {
            var gs: [slot_size]u8 = undefined;
            var vs: [slot_size]u8 = undefined;
            const want = generatedGetter(TS).get(payload, field, &gs);
            const path = dv.Path.compile(g, field);
            const got = if (path) |p| viewValue(dv.read(g, payload, &p, &vs)) else null;
            try expectSame(field, want, got);
        }
        // All fields in one pass, as the filter batches them.
        var i: usize = 0;
        while (i < fields.len) : (i += dv.max_paths) {
            const names = fields[i..@min(fields.len, i + dv.max_paths)];
            var results: [dv.max_paths]filter.FieldResult = undefined;
            try testing.expect(ViewGetter.getFields(@ptrCast(@constCast(&view)), payload, names, results[0..names.len]));
            for (names, results[0..names.len]) |field, r| {
                var gs: [slot_size]u8 = undefined;
                try expectSame(field, generatedGetter(TS).get(payload, field, &gs), r.value);
            }
        }
        for (exprs) |expr| {
            var plan: filter.FieldPlan = .{};
            const node = try filter.parseWithPlan(alloc, expr, &plan);
            defer if (node) |n| filter.freeAst(alloc, n);
            const want = filter.evalCdr(node, &plan, &.{}, payload, generatedGetter(TS));
            const got = filter.evalCdr(node, &plan, &.{}, payload, view.getter());
            errdefer std.debug.print("expression {s}: generated {}, view {}\n", .{ expr, want, got });
            try testing.expectEqual(want, got);
        }
    }
}

const wide = [_]u16{ 'w', 0xE9, 'd', 'e' };

fn finalSample(m: *std.StringArrayHashMapUnmanaged(i32)) !DV.FinalAll {
    try m.put(alloc, "k1", 1);
    try m.put(alloc, "k2", 2);
    const inners = [_]DV.Inner{ .{ .x = 1, .s = "one" }, .{ .x = 2, .s = "two" } };
    const Seq = @FieldType(DV.FinalAll, "ssl");
    const Elem = @typeInfo(@FieldType(Seq, "_buffer")).optional.child;
    const E = @typeInfo(Elem).pointer.child;
    const row = [_]i32{ 5, 6, 7 };
    const rows = [_]E{ .{ ._length = 3, ._maximum = 3, ._buffer = @constCast(&row) }, .{} };
    return .{
        .skip1 = .{ ._length = 2, ._maximum = 2, ._buffer = @constCast(&inners) },
        .b = true,
        .o = 0xAB,
        .i8 = -5,
        .u8 = 200,
        .un = .{ ._d = 2, ._u = .{ .s = "branch" } },
        .i16 = -300,
        .u16 = 60000,
        .m = m.*,
        .i32 = 7,
        .u32 = 4_000_000_000,
        .arr = .{ 1, 2, 3 },
        .i64 = -1 << 40,
        .u64 = 1 << 60,
        .ssl = .{ ._length = 2, ._maximum = 2, ._buffer = @constCast(&rows) },
        .f = 1.5,
        .d = -2.25,
        .ld = 3.125,
        .c = 'x',
        .wc = 0x263A,
        .s = "hello",
        .ws = &wide,
        .col = .BLUE,
        .sm = .S2,
        // Bit 3 names no flag: the reader masks it off.
        .fl = 0b1101,
        .al = 42,
        .inn = .{ .x = 9, .s = "nested" },
    };
}

const final_fields = [_][]const u8{
    "b", "o",  "i8", "u8", "i16", "u16", "i32", "u32", "i64", "u64", "f",      "d", "ld",
    "c", "wc", "s",  "ws", "col", "sm",  "fl",  "un",  "m",   "arr", "nosuch",
};

test "a final type's fields read alike through the view and the generated getter" {
    var m: std.StringArrayHashMapUnmanaged(i32) = .empty;
    defer m.deinit(alloc);
    try checkParity(DV.FinalAll, DV.FinalAllTypeSupport, .final, try finalSample(&m), &final_fields, &.{
        "i32 = 7",
        "i32 = 7 AND s = 'hello'",
        "u64 > 5 AND f < 2.0 AND col = 2",
        "i8 = -5 OR nosuch = 1",
        "nosuch = 1 OR i16 = -300",
        "ws = 'w\u{e9}de' AND fl = 5 AND sm = 2",
        "s LIKE 'he%' AND c = 120 AND wc = 9786",
        "b = 1 AND o = 171 AND u8 = 200 AND u16 = 60000 AND u32 = 4000000000",
        "i64 < 0 AND d < 0 AND ld > 3",
    });
}

test "an appendable type's fields, optional ones included, read alike" {
    const sample: DV.AppAll = .{
        .au1 = .{ ._d = 1, ._u = .{ .i = .{ .x = 3, .s = "in-union" } } },
        .i32 = -12,
        .opt = 77,
        .none = null,
        .ai = .{ .y = 5, .z = 0.5 },
        .s = "app",
        .oinner = .{ .x = 4, .s = "opt-inner" },
        .col = .RED,
        .d = 8.5,
        .mi = .{ .w = 6, .t = "mut-inner" },
    };
    try checkParity(DV.AppAll, DV.AppAllTypeSupport, .appendable, sample, &.{ "i32", "opt", "none", "s", "col", "d", "ss", "au1" }, &.{
        "i32 = -12 AND opt = 77",
        "none = 1 OR col = 0",
        "s = 'app' AND d > 8",
    });
}

test "a mutable type's fields read alike, wherever the sample puts them" {
    const inners = [_]DV.Inner{.{ .x = 1, .s = "skip" }};
    const sample: DV.MutAll = .{
        .skip1 = .{ ._length = 1, ._maximum = 1, ._buffer = @constCast(&inners) },
        .i32 = 31,
        .opt = "present",
        .none = null,
        .un = .{ ._d = 9, ._u = .{ .d = 1.25 } },
        .s = "mutable",
        .ai = .{ .y = 1, .z = 2 },
        .fl = 0b011,
        .u64 = 99,
        .inn = .{ .x = 8, .s = "in" },
    };
    try checkParity(DV.MutAll, DV.MutAllTypeSupport, .mutable, sample, &.{ "i32", "opt", "none", "s", "fl", "u64", "un", "nosuch" }, &.{
        "i32 = 31 AND opt = 'present'",
        "none = 3 OR u64 = 99",
        "s = 'mutable' AND fl = 3",
    });
}

test "every kind the view skips leaves it at the next member" {
    const empties = [_]DV.Empty{ .{}, .{}, .{} };
    var plain: std.AutoArrayHashMapUnmanaged(i32, i32) = .empty;
    defer plain.deinit(alloc);
    try plain.put(alloc, 1, 10);
    try plain.put(alloc, 2, 20);
    const cols = [_]DV.Color{ .RED, .BLUE };
    const apps = [_]DV.AppInner{.{ .y = 1, .z = 2 }};
    const q = [_]i32{ 4, 5 };
    var sample: DV.Skips = .{
        .bits1 = .{ .lo = 5, .hi = 17 },
        .empties = .{ ._length = 3, ._maximum = 3, ._buffer = @constCast(&empties) },
        .mu1 = .{ ._d = .GREEN, ._u = .{ .g = "green" } },
        .cu1 = .{ ._d = 'z', ._u = .{ .d = -2 } },
        .bu1 = .{ ._d = false, ._u = .{ .f = "false" } },
        .ou1 = .{ ._d = 1, ._u = .{ .a = 3 } },
        .wu1 = .{ ._d = 1, ._u = .{ .a = 4 } },
        .cl1 = .{ ._d = .BLUE, ._u = .{ .bl = 0.25 } },
        .ws1 = &wide,
        .sm1 = .S1,
        .fl1 = 2,
        .cols = .{ ._length = 2, ._maximum = 2, ._buffer = @constCast(&cols) },
        .inners = .{ .{ .x = 1, .s = "a" }, .{ .x = 2, .s = "b" } },
        .apps = .{ ._length = 1, ._maximum = 1, ._buffer = @constCast(&apps) },
        .au2 = .{ ._d = 2, ._u = .{ .q = .{ ._length = 2, ._maximum = 2, ._buffer = @constCast(&q) } } },
        .mi1 = .{ .w = 3, .t = "t" },
        .d8 = .{ ._d = -1, ._u = .{ .a = 1 } },
        .d16 = .{ ._d = 7, ._u = .{ .a = 2 } },
        .d32 = .{ ._d = 8, ._u = .{ .a = 3 } },
        .d64 = .{ ._d = -9, ._u = .{ .a = 4 } },
        .w64 = 1 << 63 | 1,
        .ao = .{ .o = 5, .p = 6, .q = "q" },
    };
    sample.plain_map = plain;
    const fields = [_][]const u8{ "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10", "a11", "a12", "a13", "a14", "a15", "a16", "a17", "a18", "a19", "a20", "a21", "a22", "a23" };
    // aN = 11 N, so a member skipped wrongly shows.
    inline for (fields, 1..) |f, i| @field(sample, f) = @intCast(i * 11);
    try checkParity(DV.Skips, DV.SkipsTypeSupport, .final, sample, &fields, &.{"a1 = 11 AND a17 = 187"});
    // The 64-bit bitmask reads whole, past bit 32.
    try checkParity(DV.Skips, DV.SkipsTypeSupport, .final, sample, &.{"w64"}, &.{});
    // The view found them, not just agreed on nothing.
    const g = try graphOf(DV.Skips);
    defer g.deinit();
    inline for (encodings) |enc| {
        const payload = try encode(DV.Skips, .final, enc, sample);
        defer alloc.free(payload);
        for (fields, 1..) |f, i| try expectSame(f, .{ .int = @intCast(i * 11) }, viewAt(g, payload, f));
    }
}

test "a derived type's base members come first" {
    const q = [_]i32{ 1, 2, 3 };
    const sample: DV.Derived = .{ ._base = .{ .b0 = 10, .bs = "base" }, .q = .{ ._length = 3, ._maximum = 3, ._buffer = @constCast(&q) }, .d0 = 20 };
    try checkParity(DV.Derived, DV.DerivedTypeSupport, .appendable, sample, &.{ "b0", "bs", "d0", "q" }, &.{"b0 = 10 AND d0 = 20 AND bs = 'base'"});
}

/// What the view finds at `field` of `payload`.
fn viewAt(g: *const dt.Graph, payload: []const u8, field: []const u8) ?FilterValue {
    var scratch: [64]u8 = undefined;
    const p = dv.Path.compile(g, field) orelse return null;
    return viewValue(dv.read(g, payload, &p, &scratch));
}

test "nested members and aliases, which only the view reaches" {
    var m: std.StringArrayHashMapUnmanaged(i32) = .empty;
    defer m.deinit(alloc);
    const g = try graphOf(DV.FinalAll);
    defer g.deinit();
    const ga = try graphOf(DV.AppAll);
    defer ga.deinit();
    const gm = try graphOf(DV.MutAll);
    defer gm.deinit();
    const app: DV.AppAll = .{ .ai = .{ .y = 5, .z = 0.5 }, .oinner = null, .mi = .{ .w = 6, .t = "mut-inner" } };
    const mut: DV.MutAll = .{ .ai = .{ .y = -1, .z = 4 }, .inn = .{ .x = 8, .s = "in" } };
    inline for (encodings) |enc| {
        const payload = try encode(DV.FinalAll, .final, enc, try finalSample(&m));
        defer alloc.free(payload);
        try expectSame("inn.x", .{ .int = 9 }, viewAt(g, payload, "inn.x"));
        try expectSame("inn.s", .{ .string = "nested" }, viewAt(g, payload, "inn.s"));
        try expectSame("al", .{ .int = 42 }, viewAt(g, payload, "al"));
        // Neither a member nor comparable.
        for ([_][]const u8{ "inn", "inn.nosuch", "s.x", "inn.x.y", "", "." }) |bad| {
            try testing.expect(dv.Path.compile(g, bad) == null);
        }
        const ap = try encode(DV.AppAll, .appendable, enc, app);
        defer alloc.free(ap);
        try expectSame("ai.z", .{ .float = 0.5 }, viewAt(ga, ap, "ai.z"));
        try expectSame("mi.t", .{ .string = "mut-inner" }, viewAt(ga, ap, "mi.t"));
        var scratch: [8]u8 = undefined;
        // Inside an absent optional member.
        try testing.expect(dv.read(ga, ap, &dv.Path.compile(ga, "oinner.x").?, &scratch) == .absent);
        const mp = try encode(DV.MutAll, .mutable, enc, mut);
        defer alloc.free(mp);
        try expectSame("ai.y", .{ .int = -1 }, viewAt(gm, mp, "ai.y"));
        try expectSame("inn.s", .{ .string = "in" }, viewAt(gm, mp, "inn.s"));
        // Read in one pass with members before, between and after them.
        const paths = [_]dv.Path{ dv.Path.compile(gm, "inn.s").?, dv.Path.compile(gm, "i32").?, dv.Path.compile(gm, "ai.z").? };
        var out: [3]dv.Outcome = undefined;
        var s3: [3][8]u8 = undefined;
        dv.readAll(gm, mp, &paths, &out, &.{ &s3[0], &s3[1], &s3[2] });
        try expectSame("inn.s", .{ .string = "in" }, viewValue(out[0]));
        try expectSame("i32", .{ .int = 0 }, viewValue(out[1]));
        try expectSame("ai.z", .{ .float = 4 }, viewValue(out[2]));
    }
}

test "a writer's older type reads as the reader's, with defaults for what it lacks" {
    const ga = try graphOf(DV.AppV2);
    defer ga.deinit();
    const gm = try graphOf(DV.MutV2);
    defer gm.deinit();
    inline for (encodings) |enc| {
        const ap = try encode(DV.AppV1, .appendable, enc, .{ .a = 3, .s = "v1" });
        defer alloc.free(ap);
        const mp = try encode(DV.MutV1, .mutable, enc, .{ .s = "m1", .extra = 5, .a = 4 });
        defer alloc.free(mp);
        const app_fields = [_][]const u8{ "a", "s", "b", "c", "o" };
        const mut_fields = [_][]const u8{ "a", "b", "s", "c", "o" };
        for (app_fields) |f| {
            var gs: [slot_size]u8 = undefined;
            try expectSame(f, generatedGetter(DV.AppV2TypeSupport).get(ap, f, &gs), viewAt(ga, ap, f));
        }
        for (mut_fields) |f| {
            var gs: [slot_size]u8 = undefined;
            try expectSame(f, generatedGetter(DV.MutV2TypeSupport).get(mp, f, &gs), viewAt(gm, mp, f));
        }
        var scratch: [8]u8 = undefined;
        // The sample ends before the reader's members do: at its DHEADER's
        // end in XCDR2, at the payload's in XCDR1.
        try testing.expectEqual(dv.Outcome{ .defaulted = .{ .int = 1 } }, dv.read(ga, ap, &dv.Path.compile(ga, "c").?, &scratch));
        try testing.expectEqual(dv.Outcome{ .defaulted = .{ .float = 0 } }, dv.read(ga, ap, &dv.Path.compile(ga, "ai.z").?, &scratch));
        try testing.expect(dv.read(ga, ap, &dv.Path.compile(ga, "o").?, &scratch) == .absent);
        try testing.expectEqual(dv.Outcome{ .defaulted = .{ .int = 0 } }, dv.read(gm, mp, &dv.Path.compile(gm, "b").?, &scratch));
        try testing.expect(dv.read(gm, mp, &dv.Path.compile(gm, "o").?, &scratch) == .absent);
    }
}

/// Every position natively; under Valgrind, which makes each read dear, every
/// thirteenth, so the memcheck lane stays within its time.
fn damageStride() usize {
    return if (std.valgrind.runningOnValgrind() != 0) 13 else 1;
}

/// Every field of `names` that compiles, read in batches from every
/// truncation of `bytes` and with each of its bytes flipped. Copies are
/// exact-sized, so reading past the end is caught.
fn damage(g: *const dt.Graph, bytes: []const u8, names: []const []const u8) !void {
    var all: [64]dv.Path = undefined;
    var n: usize = 0;
    for (names) |f| {
        all[n] = dv.Path.compile(g, f) orelse continue;
        n += 1;
    }
    var scratch: [dv.max_paths][64]u8 = undefined;
    var slices: [dv.max_paths][]u8 = undefined;
    for (&slices, &scratch) |*s, *b| s.* = b;
    var out: [dv.max_paths]dv.Outcome = undefined;
    var len: usize = 0;
    while (len <= bytes.len) : (len += damageStride()) {
        const cut = try alloc.dupe(u8, bytes[0..len]);
        defer alloc.free(cut);
        var i: usize = 0;
        while (i < n) : (i += dv.max_paths) {
            const k = @min(n - i, dv.max_paths);
            dv.readAll(g, cut, all[i..][0..k], out[0..k], slices[0..k]);
        }
    }
    const copy = try alloc.dupe(u8, bytes);
    defer alloc.free(copy);
    var at: usize = 0;
    while (at < copy.len) : (at += damageStride()) {
        const b = &copy[at];
        const orig = b.*;
        b.* ^= 0xFF;
        var i: usize = 0;
        while (i < n) : (i += dv.max_paths) {
            const k = @min(n - i, dv.max_paths);
            dv.readAll(g, copy, all[i..][0..k], out[0..k], slices[0..k]);
        }
        b.* = orig;
    }
    // Undamaged, every field decodes.
    var i: usize = 0;
    while (i < n) : (i += dv.max_paths) {
        const k = @min(n - i, dv.max_paths);
        dv.readAll(g, bytes, all[i..][0..k], out[0..k], slices[0..k]);
        for (out[0..k]) |o| try testing.expect(o != .malformed);
    }
}

test "a malformed payload never reads past its end" {
    var m: std.StringArrayHashMapUnmanaged(i32) = .empty;
    defer m.deinit(alloc);
    const g = try graphOf(DV.FinalAll);
    defer g.deinit();
    const ga = try graphOf(DV.AppAll);
    defer ga.deinit();
    const gm = try graphOf(DV.MutAll);
    defer gm.deinit();
    const gs = try graphOf(DV.Skips);
    defer gs.deinit();
    const app: DV.AppAll = .{
        .au1 = .{ ._d = 1, ._u = .{ .i = .{ .x = 3, .s = "u" } } },
        .opt = 77,
        .ai = .{ .y = 5, .z = 0.5 },
        .s = "app",
        .oinner = .{ .x = 4, .s = "o" },
        .mi = .{ .w = 6, .t = "t" },
    };
    const mut: DV.MutAll = .{ .opt = "x", .inn = .{ .x = 8, .s = "in" } };
    const skips: DV.Skips = .{ .mu1 = .{ ._d = .GREEN, ._u = .{ .g = "g" } }, .ws1 = &wide, .inners = .{ .{ .x = 1, .s = "a" }, .{ .x = 2, .s = "b" } } };
    const app_fields = [_][]const u8{ "i32", "opt", "none", "ai.y", "ai.z", "s", "oinner.x", "oinner.s", "col", "d", "mi.w", "mi.t" };
    const mut_fields = [_][]const u8{ "i32", "opt", "none", "s", "ai.z", "fl", "u64", "inn.x", "inn.s" };
    const skip_fields = [_][]const u8{ "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10", "a11", "a12", "a13", "a14", "a15", "a16", "a17", "a18", "a19", "a20", "a21", "a22", "a23" };
    const final_all = final_fields ++ [_][]const u8{ "al", "inn.x", "inn.s" };
    inline for (encodings) |enc| {
        const fp = try encode(DV.FinalAll, .final, enc, try finalSample(&m));
        defer alloc.free(fp);
        try damage(g, fp, &final_all);
        const ap = try encode(DV.AppAll, .appendable, enc, app);
        defer alloc.free(ap);
        try damage(ga, ap, &app_fields);
        const mp = try encode(DV.MutAll, .mutable, enc, mut);
        defer alloc.free(mp);
        try damage(gm, mp, &mut_fields);
        const sp = try encode(DV.Skips, .final, enc, skips);
        defer alloc.free(sp);
        try damage(gs, sp, &skip_fields);
    }
}

/// A type's own TypeObjects, with one replaced.
const Damaged = struct {
    table: *const xtypes.metadata.ObjectTable,
    key: xtypes.TypeKey,
    bytes: []const u8,

    fn object(ctx: *const anyopaque, k: xtypes.TypeKey) ?[]const u8 {
        const self: *const Damaged = @ptrCast(@alignCast(ctx));
        if (k.eql(self.key)) return self.bytes;
        return self.table.source().object(k);
    }
};

test "a damaged TypeObject fails to build or builds whole, never more" {
    inline for (.{ DV.Skips, DV.FinalAll, DV.AppAll, DV.MutAll, DV.Derived }) |X| {
        var table = try xtypes.metadata.ObjectTable.init(alloc, X._xtypes.type_objects);
        defer table.deinit(alloc);
        const root = xtypes.metadata.completeKeyOf(X._xtypes.type_information).?;
        for (table.objects.keys(), table.objects.values()) |k, bytes| {
            if (k.kind() != xtypes.wire.EK_COMPLETE) continue;
            const copy = try alloc.dupe(u8, bytes);
            defer alloc.free(copy);
            var d: Damaged = .{ .table = &table, .key = k, .bytes = undefined };
            const src: xtypes.assignability.Source = .{ .ctx = &d, .objectFn = Damaged.object };
            var len: usize = 0;
            while (len < bytes.len) : (len += damageStride()) {
                // Copied, so reading past the cut is caught.
                const cut = try alloc.dupe(u8, bytes[0..len]);
                defer alloc.free(cut);
                d.bytes = cut;
                if (dt.build(alloc, src, root)) |g| g.deinit() else |_| {}
            }
            d.bytes = copy;
            var at: usize = 0;
            while (at < copy.len) : (at += damageStride()) {
                const b = &copy[at];
                const orig = b.*;
                b.* ^= 0xFF;
                if (dt.build(alloc, src, root)) |g| g.deinit() else |_| {}
                b.* = orig;
            }
        }
        // Undamaged, it builds.
        const whole = try dt.build(alloc, table.source(), root);
        whole.deinit();
    }
}
