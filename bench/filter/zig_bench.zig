//! Filter benchmarks (docs/design/dynamic-data.md, section 6), from Zig: the
//! generated getter against the type's TypeObjects, over samples with a
//! small and a large member skipped before the target, matching and
//! rejected by the filter's first comparison. Each run also checks that the
//! TypeObject path calls no generated getter and allocates nothing, however
//! much it skips. `--quick` runs few iterations, for the checks alone. Run by
//! `zig build bench-filter`.

const std = @import("std");
const zzdds = @import("zzdds");
const zidl_cdr = @import("zidl_cdr");
const DDS = @import("zzdds_generated").DDS;
const B = @import("bench_filter_types").BenchFilter;

const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const FilterValue = zzdds.dcps.filter.FilterValue;
const FieldResult = zzdds.dcps.filter.FieldResult;
const monotonicNs = zzdds.util.time.monotonicNs;

const large_skip = 4096;
const max_rounds = 15;

/// Counts allocations, to show the TypeObject path makes none.
const Counting = struct {
    child: std.mem.Allocator,
    allocs: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (n > m.len) self.allocs += 1;
        return self.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (n > m.len) self.allocs += 1;
        return self.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

/// Calls of the generated getters, which the TypeObject path must not make.
var generated_calls: usize = 0;

/// `TS`'s generated getters, counted. Their context is the allocator they
/// deserialize with, as the generated registration's is.
fn Counted(comptime TS: type) type {
    return struct {
        fn get(ctx: *anyopaque, payload: []const u8, field: []const u8, scratch: []u8) ?FilterValue {
            generated_calls += 1;
            return TS.getFieldFromCdr(ctx, payload, field, scratch);
        }
        fn gets(ctx: *anyopaque, payload: []const u8, names: []const []const u8, results: []FieldResult) bool {
            generated_calls += 1;
            return TS.getFieldsFromCdr(ctx, payload, names, results);
        }
        fn process(_: *anyopaque, _: []const u8, _: bool) anyerror![16]u8 {
            return std.mem.zeroes([16]u8);
        }
    };
}

fn register(comptime T: type, comptime TS: type, dp: DDS.DomainParticipant, name: []const u8, access: zzdds.dcps.FieldAccess, ctx: *std.mem.Allocator) !void {
    const C = Counted(TS);
    if (!zzdds.registerTypeSupport(dp, name, .{ .ctx = ctx, .process = C.process, .get_field = C.get, .get_fields = C.gets, .field_access = access }))
        return error.RegistrationFailed;
    try zzdds.registerTypeMetadata(dp, name, T._xtypes.type_information, T._xtypes.type_objects);
}

fn encode(alloc: std.mem.Allocator, value: anytype) ![]u8 {
    const X = @TypeOf(value);
    const W = struct {
        fn write(w: anytype, v: X) !void {
            try w.writeEncapHeaderDelimited();
            try X.serialize(w, v);
        }
    };
    return zidl_cdr.serializeAlloc(.none, .xcdr2, .little, alloc, value, W.write);
}

/// Median nanoseconds per match of `rounds` rounds of `iters`, after one
/// untimed round.
fn timeFilter(f: *const DomainParticipantImpl.CdrFilter, payload: []const u8, expect: bool, rounds: usize, iters: usize) !f64 {
    var per: [max_rounds]f64 = undefined;
    for (0..iters) |_| std.mem.doNotOptimizeAway(f.matches(payload));
    for (per[0..rounds]) |*slot| {
        var passed: usize = 0;
        const t0 = monotonicNs();
        for (0..iters) |_| passed += @intFromBool(f.matches(payload));
        slot.* = @as(f64, @floatFromInt(monotonicNs() - t0)) / @as(f64, @floatFromInt(iters));
        if (passed != (if (expect) iters else 0)) return error.WrongResult;
    }
    std.mem.sort(f64, per[0..rounds], {}, std.sort.asc(f64));
    return per[rounds / 2];
}

pub fn main(init: std.process.Init) !void {
    var quick = false;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    _ = args.skip();
    while (args.next()) |a| quick = quick or std.mem.eql(u8, a, "--quick");
    const rounds: usize = if (quick) 3 else max_rounds;
    const iters: usize = if (quick) 20 else 20000;

    var counting = Counting{ .child = std.heap.c_allocator };
    const alloc = counting.allocator();
    var delivery = try zzdds.intraprocess.IntraProcessDelivery.init(alloc);
    defer delivery.deinit();
    const t = try delivery.newTransport();
    defer t.deinit();
    const d = try delivery.newDiscovery();
    defer d.deinit();
    const factory = try zzdds.dcps.DomainParticipantFactoryImpl.init(alloc, t.transport(), d.toDiscovery(), zzdds.noop_security.noop_security_plugins, .spec_random, .{});
    defer factory.deinit();
    const dp = factory.toDDSFactory().create_participant(0, .{}, null, 0);
    defer _ = factory.toDDSFactory().delete_participant(dp);
    defer _ = dp.delete_contained_entities();
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    var getter_alloc = alloc;

    const blob = try alloc.alloc(u8, large_skip);
    defer alloc.free(blob);
    @memset(blob, 0x5a);
    const Case = struct { label: []const u8, large: bool, payload: []u8, expect: bool };
    const cases = [_]Case{
        .{ .label = "small skip, match", .large = false, .payload = try encode(alloc, B.Small{ .a = 1, .filler = 2, .target = 7 }), .expect = true },
        .{ .label = "small skip, early reject", .large = false, .payload = try encode(alloc, B.Small{ .a = 2, .filler = 2, .target = 7 }), .expect = false },
        .{ .label = "large skip, match", .large = true, .payload = try encode(alloc, B.Large{ .a = 1, .filler = .{ ._maximum = large_skip, ._length = large_skip, ._buffer = blob.ptr }, .target = 7 }), .expect = true },
        .{ .label = "large skip, early reject", .large = true, .payload = try encode(alloc, B.Large{ .a = 2, .filler = .{ ._maximum = large_skip, ._length = large_skip, ._buffer = blob.ptr }, .target = 7 }), .expect = false },
    };
    defer for (cases) |c| alloc.free(c.payload);

    // One registration of each type for each access, under its own name.
    const accesses = [_]zzdds.dcps.FieldAccess{ .generated, .dynamic };
    var filters: [2][2]DomainParticipantImpl.CdrFilter = undefined;
    inline for (.{ false, true }, 0..) |large, ti| {
        for (accesses, 0..) |access, ai| {
            var name_buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&name_buf, "BenchFilter::{s}/{t}", .{ if (large) "Large" else "Small", access }, 0);
            if (large) try register(B.Large, B.LargeTypeSupport, dp, name, access, &getter_alloc) else try register(B.Small, B.SmallTypeSupport, dp, name, access, &getter_alloc);
            var topic_buf: [64]u8 = undefined;
            const topic = dp.create_topic(try std.fmt.bufPrintSentinel(&topic_buf, "BenchFilter{d}{d}", .{ ti, ai }, 0), name, .{}, null, 0);
            var cft_buf: [64]u8 = undefined;
            const cft = dp.create_contentfilteredtopic(try std.fmt.bufPrintSentinel(&cft_buf, "BenchFilter{d}{d}Cft", .{ ti, ai }, 0), topic, "a = 1 AND target = 7", &DDS.StringSeq{});
            filters[ti][ai] = try impl.cdrFilter(@ptrCast(@alignCast(cft.ptr)));
        }
    }
    defer for (&filters) |*row| for (row) |*f| f.deinit();

    var view_wins: usize = 0;
    for (cases) |c| {
        var ns: [2]f64 = undefined;
        for (accesses, 0..) |access, ai| {
            generated_calls = 0;
            const allocs = counting.allocs;
            ns[ai] = try timeFilter(&filters[@intFromBool(c.large)][ai], c.payload, c.expect, rounds, iters);
            if (access == .dynamic) {
                if (generated_calls != 0) return error.GeneratedGetterCalled;
                if (counting.allocs != allocs) return error.ViewAllocated;
            } else if (generated_calls == 0) return error.GeneratedGetterNotCalled;
        }
        if (ns[1] < ns[0]) view_wins += 1;
        std.debug.print("bench-filter zig: {s:<26} generated {d:>8.1} ns  dynamic {d:>8.1} ns\n", .{ c.label, ns[0], ns[1] });
    }
    std.debug.print("bench-filter zig: the view is faster in {d} of 4 cases: auto {s}{s}\n", .{
        view_wins,
        if (view_wins == 4) "reads through the view" else "keeps the generated getter",
        if (quick) " (quick run: timings not meaningful)" else "",
    });
}
