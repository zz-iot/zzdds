//! A reader's field getter that reads through a type's complete TypeObjects
//! (`xtypes.dynamic_view`) as well as, or instead of, its generated
//! `get_field` (docs/design/dynamic-data.md, section 3).

const std = @import("std");
const filter = @import("filter.zig");
const xtypes = @import("../xtypes/root.zig");
const dt = xtypes.dynamic_type;
const dv = xtypes.dynamic_view;

const FilterValue = filter.FilterValue;
const CdrFieldGetter = filter.CdrFieldGetter;
const FieldResult = filter.FieldResult;

/// Which of a type's two getters answers first (`TypeSupport.field_access`).
pub const FieldAccess = enum {
    /// The registering binding's choice (`TypeSupport.auto_field_access`):
    /// the view for bindings whose generated getter runs in a managed
    /// runtime, which the filter benchmarks show is slower in every case;
    /// otherwise the generated getter.
    auto,
    /// The generated getter; the view answers what it can't, such as
    /// nested members.
    generated,
    /// The view; the generated getter answers what it can't.
    dynamic,

    /// `auto` made definite, as `auto_as`.
    pub fn resolve(self: FieldAccess, auto_as: FieldAccess) FieldAccess {
        return if (self != .auto) self else if (auto_as == .auto) .generated else auto_as;
    }
};

/// A type's graph, shared by the getters of its readers.
pub const SharedGraph = struct {
    alloc: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    graph: *dt.Graph,

    /// Builds the graph of `root`, a complete identifier, from `source`.
    pub fn create(alloc: std.mem.Allocator, source: xtypes.assignability.Source, root: xtypes.TypeKey) !*SharedGraph {
        const g = try dt.build(alloc, source, root);
        errdefer g.deinit();
        const self = try alloc.create(SharedGraph);
        self.* = .{ .alloc = alloc, .graph = g };
        return self;
    }

    pub fn retain(self: *SharedGraph) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *SharedGraph) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.graph.deinit();
        self.alloc.destroy(self);
    }
};

/// A getter over the view and, if the type support has one, its generated
/// getter. Readers hold references (`retain`, `release`).
pub const Composed = struct {
    alloc: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    graph: *SharedGraph,
    /// Retained by this getter, if it has a pin.
    generated: ?CdrFieldGetter,
    access: FieldAccess,

    /// Takes a reference to `graph` and, if it has one, pins `generated`'s
    /// context. `access` must be definite.
    pub fn create(alloc: std.mem.Allocator, graph: *SharedGraph, generated: ?CdrFieldGetter, access: FieldAccess) !*Composed {
        std.debug.assert(access != .auto);
        const self = try alloc.create(Composed);
        graph.retain();
        if (generated) |g| if (g.retain) |f| f(g.ctx);
        self.* = .{ .alloc = alloc, .graph = graph, .generated = generated, .access = access };
        return self;
    }

    /// The getter, borrowing the reference the caller holds.
    pub fn getter(self: *Composed) CdrFieldGetter {
        return .{ .ctx = self, .func = get, .get_fields = getFields, .retain = retain, .release = release };
    }

    /// The composed getter `g` is, if it is one.
    pub fn of(g: CdrFieldGetter) ?*Composed {
        return if (g.func == &get) cast(g.ctx) else null;
    }

    fn cast(ctx: *anyopaque) *Composed {
        return @ptrCast(@alignCast(ctx));
    }

    pub fn retain(ctx: *anyopaque) void {
        _ = cast(ctx).refs.fetchAdd(1, .monotonic);
    }

    pub fn release(ctx: *anyopaque) void {
        const self = cast(ctx);
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.generated) |g| if (g.release) |f| f(g.ctx);
        self.graph.release();
        self.alloc.destroy(self);
    }

    fn get(ctx: *anyopaque, payload: []const u8, field: []const u8, scratch: []u8) ?FilterValue {
        const self = cast(ctx);
        switch (self.access) {
            .generated => {
                if (self.generated) |g| if (g.get(payload, field, scratch)) |v| return v;
                return self.view(payload, field, scratch).value;
            },
            else => {
                const r = self.view(payload, field, scratch);
                if (r.value != null or !r.fall_through) return r.value;
                const g = self.generated orelse return null;
                return g.get(payload, field, scratch);
            },
        }
    }

    const ViewResult = struct {
        value: ?FilterValue,
        /// The view has no answer the generated getter can't better.
        fall_through: bool,
    };

    fn view(self: *Composed, payload: []const u8, field: []const u8, scratch: []u8) ViewResult {
        const g = self.graph.graph;
        const path = dv.Path.compile(g, field) orelse return .{ .value = null, .fall_through = true };
        return outcome(dv.read(g, payload, &path, scratch));
    }

    fn getFields(ctx: *anyopaque, payload: []const u8, names: []const []const u8, results: []FieldResult) bool {
        const self = cast(ctx);
        comptime std.debug.assert(filter.FieldPlan.capacity <= dv.max_paths);
        std.debug.assert(names.len == results.len and names.len <= dv.max_paths);
        switch (self.access) {
            .generated => {
                if (self.generated) |g| {
                    // Without its own batch, one field at a time.
                    const project = g.get_fields orelse return false;
                    if (!project(g.ctx, payload, names, results)) return false;
                } else for (results) |*r| {
                    r.value = null;
                }
                var want: [dv.max_paths]u8 = undefined;
                var n: usize = 0;
                for (results, 0..) |r, i| if (r.value == null) {
                    want[n] = @intCast(i);
                    n += 1;
                };
                self.viewBatch(payload, names, results, want[0..n], null);
            },
            else => {
                var all: [dv.max_paths]u8 = undefined;
                for (0..names.len) |i| all[i] = @intCast(i);
                var fall: [dv.max_paths]bool = @splat(false);
                self.viewBatch(payload, names, results, all[0..names.len], &fall);
                const g = self.generated orelse return true;
                for (results, names, fall[0..names.len]) |*r, name, f| {
                    if (f) r.value = g.get(payload, name, &r.scratch);
                }
            },
        }
        return true;
    }

    /// Reads the fields at `which` in one pass. Each field that has no
    /// value the generated getter can't better is marked in `fall`.
    fn viewBatch(self: *Composed, payload: []const u8, names: []const []const u8, results: []FieldResult, which: []const u8, fall: ?*[dv.max_paths]bool) void {
        const g = self.graph.graph;
        var paths: [dv.max_paths]dv.Path = undefined;
        var slots: [dv.max_paths]u8 = undefined;
        var scratch: [dv.max_paths][]u8 = undefined;
        var n: usize = 0;
        for (which) |i| {
            results[i].value = null;
            paths[n] = dv.Path.compile(g, names[i]) orelse {
                if (fall) |f| f[i] = true;
                continue;
            };
            slots[n] = i;
            scratch[n] = &results[i].scratch;
            n += 1;
        }
        if (n == 0) return;
        var out: [dv.max_paths]dv.Outcome = undefined;
        dv.readAll(g, payload, paths[0..n], out[0..n], scratch[0..n]);
        for (out[0..n], slots[0..n]) |o, i| {
            const r = outcome(o);
            results[i].value = r.value;
            if (fall) |f| f[i] = r.fall_through;
        }
    }
};

/// A view outcome as a filter value. A member's `@default(value)` isn't in
/// 1.3's TypeObjects, so a defaulted member has no value here: the generated
/// getter, which knows it, is asked instead.
fn outcome(o: dv.Outcome) Composed.ViewResult {
    return switch (o) {
        .value => |v| .{ .value = toFilter(v), .fall_through = false },
        .defaulted, .unavailable => .{ .value = null, .fall_through = true },
        .absent, .malformed => .{ .value = null, .fall_through = false },
    };
}

fn toFilter(v: dv.Value) FilterValue {
    return switch (v) {
        inline else => |x, tag| @unionInit(FilterValue, @tagName(tag), x),
    };
}
