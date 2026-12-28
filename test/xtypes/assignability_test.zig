//! Type assignability (DDS-XTypes 1.3 §7.2.4) judged on zidl's generated
//! minimal TypeObjects: the first type of each pair reads, the second
//! writes.

const std = @import("std");
const zzdds = @import("zzdds");
const T = @import("assignability_types");

const xtypes = zzdds.xtypes;
const assignability = xtypes.assignability;
const Options = assignability.Options;
const testing = std.testing;
const alloc = testing.allocator;

fn key(comptime X: type) xtypes.TypeKey {
    return xtypes.metadata.minimalKeyOf(X._xtypes.type_information).?;
}

fn check(comptime R: type, comptime W: type, opts: Options) !bool {
    // Each type's TypeObjects match their identifiers, as fetched ones must,
    // and its minimal ones are what its complete ones reduce to.
    _ = try verifyHashes(R._xtypes.type_objects);
    _ = try verifyHashes(W._xtypes.type_objects);
    try verifyDerived(R);
    try verifyDerived(W);
    var rt = try xtypes.metadata.ObjectTable.init(alloc, R._xtypes.type_objects);
    defer rt.deinit(alloc);
    var wt = try xtypes.metadata.ObjectTable.init(alloc, W._xtypes.type_objects);
    defer wt.deinit(alloc);
    return assignability.isAssignable(alloc, rt.source(), key(R), wt.source(), key(W), opts);
}

fn yes(comptime R: type, comptime W: type, opts: Options) !void {
    if (!try check(R, W, opts)) {
        std.debug.print("expected {s} assignable from {s}\n", .{ @typeName(R), @typeName(W) });
        return error.TestExpectedAssignable;
    }
}

fn no(comptime R: type, comptime W: type, opts: Options) !void {
    if (try check(R, W, opts)) {
        std.debug.print("expected {s} not assignable from {s}\n", .{ @typeName(R), @typeName(W) });
        return error.TestExpectedNotAssignable;
    }
}

test "appendable structs truncate and extend; final ones must match" {
    try yes(T.A.P2, T.A.P3, .{});
    try yes(T.A.P3, T.A.P2, .{});
    try yes(T.A.P2, T.A.P2Optional, .{});
    try no(T.A.P2, T.A.P2Short, .{});
    // Members at the same index need the same id and optionality.
    try no(T.A.Ids, T.A.OtherIds, .{ .ignore_member_names = true });
    try no(T.A.P2, T.A.P2OptionalY, .{});
    try no(T.F.P2, T.F.P3, .{});
    try no(T.F.P3, T.F.P2, .{});
    try no(T.A.P2, T.F.P2, .{});
    // A wider writer type, unless what it adds is optional.
    try no(T.A.P2, T.A.P3, .{ .prevent_type_widening = true });
    try yes(T.A.P2, T.A.P2Optional, .{ .prevent_type_widening = true });
}

test "member names must agree with member ids, unless ignored" {
    try no(T.A.P2, T.A.Swapped, .{});
    try yes(T.A.P2, T.A.Swapped, .{ .ignore_member_names = true });
    try no(T.M.V1, T.M.Renamed, .{});
    try yes(T.M.V1, T.M.Renamed, .{ .ignore_member_names = true });
    try no(T.M.V1, T.M.Moved, .{});
}

test "mutable structs match members by id" {
    try yes(T.M.V1, T.M.V2, .{});
    try yes(T.M.V2, T.M.V1, .{});
    try no(T.M.V1, T.M.WrongType, .{});
    try no(T.M.V1, T.M.WrongKind, .{});
    try no(T.M.V1, T.M.Disjoint, .{});
    // A must-understand member has to be on both sides.
    try no(T.M.V1, T.M.MustUnderstand, .{});
    try no(T.M.MustUnderstand, T.M.V1, .{});
    try yes(T.M.V1, T.M.OptionalMustUnderstand, .{});
}

test "keys appear on both sides, and the reader's key holds the writer's" {
    try no(T.M.Keyed, T.M.KeyMissing, .{});
    try no(T.M.KeyMissing, T.M.Keyed, .{});
    try yes(T.M.Key20, T.M.Key10, .{});
    try no(T.M.Key10, T.M.Key20, .{});
    // Member types are KeyErased: their keys don't count.
    try yes(T.K.OuterKeyed, T.K.OuterNoKey, .{});
    // A structure key holds the keys of its type.
    try no(T.K.Hold10, T.K.Hold20, .{});
    try yes(T.K.Hold20, T.K.Hold10, .{});
    try no(T.K.KeyE2, T.K.KeyE3, .{});
    try yes(T.K.KeyE3, T.K.KeyE2, .{});
    try no(T.K.KeySeq5, T.K.KeySeq10, .{});
    try yes(T.K.KeySeq10, T.K.KeySeq5, .{});
    // A union key: every label the writer's selects, the reader's must.
    try no(T.K.KeyU2, T.K.KeyU3, .{});
    try yes(T.K.KeyU3, T.K.KeyU2, .{});
}

test "base types expand into derived types, and aliases resolve" {
    try yes(T.I.Flat, T.I.Derived, .{});
    try yes(T.I.Derived, T.I.Flat, .{});
    try yes(T.I.Base, T.I.Derived, .{});
    try yes(T.L.P2, T.A.P2, .{});
    try yes(T.A.P2, T.L.P2, .{});
}

test "string and sequence bounds count only when asked to; array bounds always" {
    try yes(T.C.S10, T.C.S20, .{});
    try no(T.C.S10, T.C.S20, .{ .ignore_string_bounds = false });
    try yes(T.C.S20, T.C.S10, .{ .ignore_string_bounds = false });
    try no(T.C.S10, T.C.W10, .{});
    try yes(T.C.Seq5, T.C.Seq10, .{});
    try no(T.C.Seq5, T.C.Seq10, .{ .ignore_sequence_bounds = false });
    try yes(T.C.Seq10, T.C.Seq5, .{ .ignore_sequence_bounds = false });
    try no(T.C.Arr3, T.C.Arr4, .{});
    try no(T.C.MapLong, T.C.MapShort, .{});
    try no(T.C.MapLong, T.C.MapShortKey, .{});
}

test "collection elements must be strongly assignable" {
    // An appendable element is delimited only in encoding version 2.
    try yes(T.C.SeqP2, T.C.SeqP3, .{});
    try no(T.C.SeqP2, T.C.SeqP3, .{ .encoding_version_2 = false });
    try no(T.C.SeqF2, T.C.SeqF3, .{});
    // The same collection of a type that isn't delimited is equivalent.
    try yes(T.C.ArrF, T.C.ArrFMore, .{});
    try yes(T.C.SeqF2, T.C.SeqF2More, .{});
}

test "enumerations, and bitmasks with unsigned integers" {
    try yes(T.E.WithE2, T.E.WithE3, .{});
    try yes(T.E.WithE3, T.E.WithE2, .{});
    try no(T.E.WithE2, T.E.WithSwapped, .{});
    try no(T.E.WithFinal2, T.E.WithFinal3, .{});
    try no(T.E.WithE2, T.E.WithFinal2, .{});
    try no(T.E.WithE2, T.E.WithSmall, .{});
    try no(T.E.WithBits, T.E.WithBits16, .{});
    try yes(T.E.WithOctet, T.E.WithBits, .{});
    try yes(T.E.WithBits, T.E.WithOctet, .{});
    try no(T.E.WithUShort, T.E.WithBits, .{});
}

test "unions need a common label, and final ones the same labels" {
    try yes(T.U.WithU2, T.U.WithU3, .{});
    try yes(T.U.WithU3, T.U.WithU2, .{});
    try no(T.U.WithU2, T.U.WithU2Short, .{});
    try no(T.U.WithU2, T.U.WithOther, .{});
    try no(T.U.WithU2, T.U.WithShortDisc, .{});
    try no(T.U.MutF2, T.U.MutU2, .{});
    // Labels that select a default member on the other side.
    try no(T.U.WithDefShort, T.U.WithU2, .{});
    try no(T.U.WithU2, T.U.WithDefShort, .{});
    try no(T.U.WithDefString, T.U.WithDefShort, .{});
    try yes(T.U.WithDefString, T.U.WithU2, .{});
    try no(T.U.WithF2, T.U.WithF3, .{});
    try no(T.U.MutF2, T.U.MutF3, .{});
    try no(T.U.MutF2, T.U.MutF2Other, .{});
    try yes(T.U.MutF2, T.U.MutF2Bounded, .{});
}

test "recursive types are checked through their component" {
    try yes(T.R1.Node, T.R2.Node, .{});
    try yes(T.R2.Node, T.R1.Node, .{});
    try yes(T.R3.T, T.R4.T, .{});
    try yes(T.R4.T, T.R3.T, .{});
}

const Empty = struct {
    fn object(_: *const anyopaque, _: xtypes.TypeKey) ?[]const u8 {
        return null;
    }
    fn garbage(_: *const anyopaque, _: xtypes.TypeKey) ?[]const u8 {
        return &.{ 4, 0, 0, 0, 0xF1, 0x51, 0, 0 };
    }
};

test "equivalent types need no TypeObjects; others do, and must decode" {
    const none: assignability.Source = .{ .ctx = undefined, .objectFn = Empty.object };
    try testing.expect(try assignability.isAssignable(alloc, none, key(T.A.P2), none, key(T.A.P2), .{}));

    var rt = try xtypes.metadata.ObjectTable.init(alloc, T.A.P2._xtypes.type_objects);
    defer rt.deinit(alloc);
    try testing.expectError(error.Unresolved, assignability.isAssignable(alloc, rt.source(), key(T.A.P2), none, key(T.A.P3), .{}));
    const bad: assignability.Source = .{ .ctx = undefined, .objectFn = Empty.garbage };
    try testing.expectError(error.Invalid, assignability.isAssignable(alloc, rt.source(), key(T.A.P2), bad, key(T.A.P3), .{}));
}

test "malformed TypeObjects fail cleanly" {
    // Every prefix, and every byte overwritten, of real TypeObject tables.
    const Pairs = .{
        .{ T.K.KeyU2, T.K.KeyU3 },
        .{ T.U.WithDefString, T.U.WithDefShort },
        .{ T.R3.T, T.R4.T },
        .{ T.I.Flat, T.I.Derived },
        .{ T.E.WithE2, T.E.WithE3 },
        .{ T.L.P2, T.A.P2 },
        .{ T.C.MapLong, T.C.ArrFMore },
    };
    inline for (Pairs) |p| {
        var rt = try xtypes.metadata.ObjectTable.init(alloc, p[0]._xtypes.type_objects);
        defer rt.deinit(alloc);
        const objects = p[1]._xtypes.type_objects;
        const copy = try alloc.dupe(u8, objects);
        defer alloc.free(copy);
        for (0..objects.len) |i| {
            for ([_]u8{ 0x00, 0x7F, 0xFF }) |v| {
                @memcpy(copy, objects);
                copy[i] = v;
                try judge(rt, key(p[0]), copy, key(p[1]));
            }
            try judge(rt, key(p[0]), objects[0..i], key(p[1]));
        }
    }
}

/// Decides, if `objects` parses at all; any answer or error but a crash.
fn judge(rt: xtypes.metadata.ObjectTable, reader: xtypes.TypeKey, objects: []const u8, writer: xtypes.TypeKey) !void {
    var wt = xtypes.metadata.ObjectTable.init(alloc, objects) catch return;
    defer wt.deinit(alloc);
    _ = assignability.isAssignable(alloc, rt.source(), reader, wt.source(), writer, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    };
}

test "recursive types' components match their identifiers" {
    inline for (.{ T.R1.Node, T.R2.Node, T.R3.T, T.R4.T }) |X| {
        try testing.expect(try verifyHashes(X._xtypes.type_objects) > 0);
    }
}

test "minimal TypeObjects derive from complete ones that carry annotations" {
    inline for (.{ T.D.Reading, T.D.Hashed, T.D.Aliased }) |X| {
        try verifyDerived(X);
        try yes(X, X, .{});
    }
}

test "a component's complete TypeObjects are asked for whole, and derived ones must fit" {
    // R1.Node is in a component: with nothing cached, its complete
    // component is asked for.
    const X = T.R1.Node;
    var cache = xtypes.remote_types.Cache.init(alloc, 1 << 20);
    defer cache.deinit();
    const complete = xtypes.metadata.completeKeyOf(X._xtypes.type_information).?;
    try cache.hint(@splat(1), key(X), complete);
    var none = xtypes.remote_types.Cache.init(alloc, 0);
    defer none.deinit();
    var out: std.ArrayList(xtypes.TypeKey) = .empty;
    defer out.deinit(alloc);
    try xtypes.remote_types.missing(alloc, &cache, @splat(1), none.source(), key(X), &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(out.items[0].eql(complete.component()));

    // A cache with room only for the complete TypeObjects.
    var table = try xtypes.metadata.ObjectTable.init(alloc, T.D.Reading._xtypes.type_objects);
    defer table.deinit(alloc);
    var objects: std.ArrayList(xtypes.metadata.Object) = .empty;
    defer objects.deinit(alloc);
    var size: usize = 0;
    var it = table.objects.iterator();
    while (it.next()) |e| if (e.key_ptr.kind() == xtypes.wire.EK_COMPLETE) {
        try objects.append(alloc, .{ .key = e.key_ptr.*, .bytes = e.value_ptr.* });
        size += e.value_ptr.len;
    };
    var small = xtypes.remote_types.Cache.init(alloc, size);
    defer small.deinit();
    _ = try small.add(@splat(1), objects.items);
    try small.hint(@splat(1), key(T.D.Reading), xtypes.metadata.completeKeyOf(T.D.Reading._xtypes.type_information).?);
    out.clearRetainingCapacity();
    try testing.expectError(error.CacheFull, xtypes.remote_types.missing(alloc, &small, @splat(1), none.source(), key(T.D.Reading), &out));
}

/// Derives `X`'s minimal TypeObjects from its complete ones, as from a
/// server that sends only complete ones: the same bytes as its own.
fn verifyDerived(comptime X: type) !void {
    var table = try xtypes.metadata.ObjectTable.init(alloc, X._xtypes.type_objects);
    defer table.deinit(alloc);
    var complete: std.ArrayList(xtypes.metadata.Object) = .empty;
    defer complete.deinit(alloc);
    var minimal_count: usize = 0;
    var it = table.objects.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.kind() == xtypes.wire.EK_COMPLETE) {
            try complete.append(alloc, .{ .key = e.key_ptr.*, .bytes = e.value_ptr.* });
        } else minimal_count += 1;
    }
    var cache = xtypes.remote_types.Cache.init(alloc, 1 << 20);
    defer cache.deinit();
    const added = try cache.add(@splat(1), complete.items);
    try std.testing.expectEqual(complete.items.len, added.kept);
    try cache.hint(@splat(1), key(X), xtypes.metadata.completeKeyOf(X._xtypes.type_information).?);
    var none = xtypes.remote_types.Cache.init(alloc, 0);
    defer none.deinit();
    var out: std.ArrayList(xtypes.TypeKey) = .empty;
    defer out.deinit(alloc);
    try xtypes.remote_types.missing(alloc, &cache, @splat(1), none.source(), key(X), &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    var derived: usize = 0;
    for (cache.entries.keys(), cache.entries.values()) |k, v| {
        if (k.kind() != xtypes.wire.EK_MINIMAL) continue;
        derived += 1;
        const own = table.objects.get(k) orelse {
            std.debug.print("{s}: derived {f}, which it doesn't have\n", .{ @typeName(X), k });
            return error.TestUnexpectedDerived;
        };
        try std.testing.expectEqualSlices(u8, own, v.object);
    }
    try std.testing.expectEqual(minimal_count, derived);
}

/// Checks a table's minimal TypeObjects as fetched ones are checked, and
/// returns how many were in components.
fn verifyHashes(objects: []const u8) !usize {
    var table = try xtypes.metadata.ObjectTable.init(alloc, objects);
    defer table.deinit(alloc);
    var minimal: std.ArrayList(xtypes.metadata.Object) = .empty;
    defer minimal.deinit(alloc);
    var in_components: usize = 0;
    var it = table.objects.iterator();
    while (it.next()) |e| {
        if (e.key_ptr.kind() != xtypes.wire.EK_MINIMAL) continue;
        try minimal.append(alloc, .{ .key = e.key_ptr.*, .bytes = e.value_ptr.* });
        if (e.key_ptr.* == .scc) in_components += 1;
    }
    var cache = xtypes.remote_types.Cache.init(alloc, 1 << 20);
    defer cache.deinit();
    const added = try cache.add(@splat(1), minimal.items);
    if (added.kept != minimal.items.len) {
        std.debug.print("{any}\n", .{added});
        return error.TestHashMismatch;
    }
    return in_components;
}
