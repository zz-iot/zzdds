//! zidl's generated TypeInformation and TypeObjects, registered and served
//! as a TypeLookup server serves them: a plain type, and the members of a
//! strongly connected component.

const std = @import("std");
const zzdds = @import("zzdds");
const R = @import("recursive_types").R;

const xtypes = zzdds.xtypes;
const testing = std.testing;
const alloc = testing.allocator;

/// The element count of a sequence `w` holds, after its DHEADER.
fn count(w: *const xtypes.wire.Writer) !u32 {
    var r: xtypes.wire.Reader = .{ .buf = w.buf.items, .pos = 0, .origin = 0 };
    _ = try r.dheader();
    return r.u32_();
}

fn typesFor(reg: *xtypes.Registry, key: xtypes.TypeKey) !u32 {
    var w: xtypes.wire.Writer = .{};
    defer w.deinit(alloc);
    try reg.writeTypes(&w, alloc, &.{key});
    return count(&w);
}

test "generated metadata registers, and its types and dependencies are served" {
    var reg = xtypes.Registry.init(alloc);
    defer reg.deinit();
    try reg.register("R::Edge", R.Edge._xtypes.type_information, R.Edge._xtypes.type_objects);
    try reg.register("R::Node", R.Node._xtypes.type_information, R.Node._xtypes.type_objects);
    try reg.register("R::Graph", R.Graph._xtypes.type_information, R.Graph._xtypes.type_objects);

    // Edge and Node are members of one component; Graph is a plain hash.
    const edge = reg.minimalKey("R::Edge").?;
    const node = reg.minimalKey("R::Node").?;
    const graph = reg.minimalKey("R::Graph").?;
    try testing.expect(edge == .scc and node == .scc and graph == .hash);
    try testing.expect(std.mem.eql(u8, &edge.scc.hash, &node.scc.hash));
    try testing.expect(edge.scc.index != node.scc.index);

    // Graph depends on the component, listed whole.
    var deps: xtypes.wire.Writer = .{};
    defer deps.deinit(alloc);
    try reg.writeDependencies(&deps, alloc, &.{graph});
    var r: xtypes.wire.Reader = .{ .buf = deps.buf.items, .pos = 0, .origin = 0 };
    _ = try r.dheader();
    try testing.expectEqual(@as(u32, 1), try r.u32_());
    _ = try r.dheader(); // TypeIdentifierWithSize
    try testing.expect((try xtypes.wire.readIdentifier(&r)).?.eql(edge.component()));

    // A recursive topic type's dependencies are asked for by its whole
    // component (1.3 §7.6.3.3.4.1), and are those its TypeInformation lists.
    var by_member: xtypes.wire.Writer = .{};
    defer by_member.deinit(alloc);
    try reg.writeDependencies(&by_member, alloc, &.{node});
    var by_component: xtypes.wire.Writer = .{};
    defer by_component.deinit(alloc);
    try reg.writeDependencies(&by_component, alloc, &.{node.component()});
    try testing.expectEqual(@as(u32, 1), try count(&by_member));
    try testing.expectEqualSlices(u8, by_member.buf.items, by_component.buf.items);

    // A type is served alone; the whole component as all its members.
    try testing.expectEqual(@as(u32, 1), try typesFor(&reg, graph));
    try testing.expectEqual(@as(u32, 1), try typesFor(&reg, edge));
    var whole = edge;
    whole.scc.index = 0;
    try testing.expectEqual(@as(u32, @intCast(edge.scc.length)), try typesFor(&reg, whole));
}
