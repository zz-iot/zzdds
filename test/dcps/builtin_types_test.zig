//! The built-in types (DDS-XTypes 1.3 §7.6.5): every participant has them
//! registered, their typed writers and readers carry samples, and
//! registering one of their names again, keyed as it is, changes nothing.

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const B = zzdds.builtin_types.DDS;

const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const TopicImpl = zzdds.dcps.TopicImpl;
const noop_security = zzdds.noop_security.noop_security_plugins;
const testing = std.testing;

/// A writer's participant and a reader's, each with its own factory.
const Fixture = struct {
    alloc: std.mem.Allocator,
    mr: *ManualRuntime,
    delivery: IntraProcessDelivery,
    t: [2]*zzdds.intraprocess.MemoryTransport,
    d: [2]*zzdds.intraprocess.DirectDiscovery,
    factory: [2]*DomainParticipantFactoryImpl,
    dp: [2]DDS.DomainParticipant,

    fn init(alloc: std.mem.Allocator) !*Fixture {
        const self = try alloc.create(Fixture);
        errdefer alloc.destroy(self);
        self.alloc = alloc;
        self.mr = try alloc.create(ManualRuntime);
        errdefer alloc.destroy(self.mr);
        self.mr.init();
        errdefer self.mr.deinit();
        self.delivery = try IntraProcessDelivery.init(alloc);
        errdefer self.delivery.deinit();
        for (0..2) |i| {
            self.t[i] = try self.delivery.newTransport();
            self.d[i] = try self.delivery.newDiscovery();
            self.factory[i] = try DomainParticipantFactoryImpl.init(alloc, self.t[i].transport(), self.d[i].toDiscovery(), noop_security, .spec_random, .{});
            self.dp[i] = self.factory[i].toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        }
        return self;
    }

    fn deinit(self: *Fixture) void {
        for (0..2) |i| _ = self.factory[i].toDDSFactory().delete_participant(self.dp[i]);
        self.mr.settle();
        for (0..2) |i| {
            self.factory[i].deinit();
            self.d[i].deinit();
            self.t[i].deinit();
        }
        self.delivery.deinit();
        self.mr.deinit();
        self.alloc.destroy(self.mr);
        self.alloc.destroy(self);
    }

    fn impl(self: *Fixture, i: usize) *DomainParticipantImpl {
        return @ptrCast(@alignCast(self.dp[i].ptr));
    }

    /// A writer on participant 0 and a reader on participant 1, of a topic
    /// of `type_name`.
    fn pair(self: *Fixture, topic_name: [:0]const u8, type_name: [:0]const u8) !struct { DDS.DataWriter, DDS.DataReader } {
        const topic_w = self.dp[0].create_topic(topic_name, type_name, .{}, null, 0);
        const topic_r = self.dp[1].create_topic(topic_name, type_name, .{}, null, 0);
        const desc_r = @as(*TopicImpl, @ptrCast(@alignCast(topic_r.ptr))).toTopicDescription();
        const dr = self.dp[1].create_subscriber(.{}, null, 0).create_datareader(desc_r, .{}, null, 0);
        const dw = self.dp[0].create_publisher(.{}, null, 0).create_datawriter(topic_w, .{}, null, 0);
        self.mr.settle();
        return .{ dw, dr };
    }
};

test "builtin types: every participant registers the four, with their metadata" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const keyed = [_]bool{ false, true, false, true };
    for (DomainParticipantImpl.builtin_type_names, keyed) |name, has_key| {
        const ts = fx.impl(0).type_support_registry.get(name) orelse return error.NotRegistered;
        try testing.expect(ts.builtin);
        try testing.expectEqual(has_key, ts.has_key);
        // Without -Dxtypes there is no metadata to register.
        if (fx.impl(0).type_metadata.minimalKey("DDS::String") != null) try testing.expect(fx.impl(0).type_metadata.minimalKey(name) != null);
    }
    // The escaped `_String` registers as DDS::String.
    try testing.expect(fx.impl(1).type_support_registry.get("DDS::_String") == null);
}

test "builtin types: KeyedString and String samples travel, instances by key" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const dw, const dr = try fx.pair("BuiltinKeyedString", "DDS::KeyedString");
    const w = B.KeyedStringDataWriter.init(dw, testing.allocator);
    const r = B.KeyedStringDataReader.init(dr, testing.allocator);
    try w.write(.{ .key = "a", .value = "first" }, DDS.HANDLE_NIL);
    try w.write(.{ .key = "b", .value = "second" }, DDS.HANDLE_NIL);
    fx.mr.settle();

    var handles: [2]DDS.InstanceHandle_t = undefined;
    for ([_][]const u8{ "a", "b" }, [_][]const u8{ "first", "second" }, 0..) |key, value, i| {
        var sample: B.KeyedString = .{};
        var info: DDS.SampleInfo = undefined;
        try testing.expect(try r.take_next_sample(&sample, &info));
        defer sample.deinit(testing.allocator);
        try testing.expectEqualStrings(key, sample.key);
        try testing.expectEqualStrings(value, sample.value);
        handles[i] = info.instance_handle;
    }
    try testing.expect(handles[0] != handles[1]);

    const sdw, const sdr = try fx.pair("BuiltinString", "DDS::String");
    try B.StringDataWriter.init(sdw, testing.allocator).write(.{ .value = "hello" }, DDS.HANDLE_NIL);
    fx.mr.settle();
    var s: B.String = .{};
    var info: DDS.SampleInfo = undefined;
    try testing.expect(try B.StringDataReader.init(sdr, testing.allocator).take_next_sample(&s, &info));
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("hello", s.value);
}

test "builtin types: Bytes and KeyedBytes samples travel" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    var payload = [_]u8{ 0, 1, 2, 0xff, 7 };
    const seq: B.ByteSeq = .{ ._buffer = &payload, ._length = payload.len, ._maximum = payload.len };

    const bdw, const bdr = try fx.pair("BuiltinBytes", "DDS::Bytes");
    try B.BytesDataWriter.init(bdw, testing.allocator).write(.{ .value = seq }, DDS.HANDLE_NIL);
    const kdw, const kdr = try fx.pair("BuiltinKeyedBytes", "DDS::KeyedBytes");
    try B.KeyedBytesDataWriter.init(kdw, testing.allocator).write(.{ .key = "k", .value = seq }, DDS.HANDLE_NIL);
    fx.mr.settle();

    var b: B.Bytes = .{};
    var info: DDS.SampleInfo = undefined;
    try testing.expect(try B.BytesDataReader.init(bdr, testing.allocator).take_next_sample(&b, &info));
    defer b.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &payload, b.value._buffer.?[0..b.value._length]);

    var kb: B.KeyedBytes = .{};
    try testing.expect(try B.KeyedBytesDataReader.init(kdr, testing.allocator).take_next_sample(&kb, &info));
    defer kb.deinit(testing.allocator);
    try testing.expectEqualStrings("k", kb.key);
    try testing.expectEqualSlices(u8, &payload, kb.value._buffer.?[0..kb.value._length]);
}

const OwnedCtx = struct {
    freed: usize = 0,
    fn deinit(ctx: *anyopaque) void {
        const self: *OwnedCtx = @ptrCast(@alignCast(ctx));
        self.freed += 1;
    }
};

fn anyProcess(_: *anyopaque, _: []const u8, _: bool) anyerror![16]u8 {
    return @splat(0);
}

test "builtin types: registering a built-in name again, keyed as it is, changes nothing" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const dp = fx.impl(0);
    const before = dp.type_support_registry.get("DDS::KeyedString").?;

    // The generated registration, as an application would call it.
    try testing.expect(B.KeyedStringTypeSupport.register(fx.dp[0], null, testing.allocator));
    try testing.expect(B.StringTypeSupport.register(fx.dp[0], null, testing.allocator));
    // Any other registration keyed the same succeeds; its context is released.
    var owned: OwnedCtx = .{};
    try testing.expect(dp.registerTypeSupport("DDS::KeyedString", .{ .ctx = &owned, .process = anyProcess, .has_key = true, .deinit = OwnedCtx.deinit }));
    try testing.expectEqual(@as(usize, 1), owned.freed);
    const after = dp.type_support_registry.get("DDS::KeyedString").?;
    try testing.expectEqual(before.ctx, after.ctx);
    try testing.expect(after.builtin);

    // One keyed differently is refused.
    owned = .{};
    try testing.expect(!dp.registerTypeSupport("DDS::KeyedString", .{ .ctx = &owned, .process = anyProcess, .has_key = false, .deinit = OwnedCtx.deinit }));
    try testing.expectEqual(@as(usize, 1), owned.freed);
    try testing.expect(!dp.registerTypeSupport("DDS::Bytes", .{ .ctx = &owned, .process = anyProcess, .has_key = true }));
    try testing.expectEqual(before.ctx, dp.type_support_registry.get("DDS::KeyedString").?.ctx);
}

fn anyProcessor(_: *anyopaque, _: []const u8, _: zzdds.rtps.ChangeKind, _: [16]u8) anyerror![16]u8 {
    return @splat(0);
}

test "builtin types: a pinned registration of a built-in name, keyed as it is, changes nothing" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const dp = fx.impl(0);
    const before = dp.type_support_registry.get("DDS::KeyedBytes").?;
    var owned: OwnedCtx = .{};
    const ts: zzdds.dcps.TypeSupport = .{
        .ctx = &owned,
        .has_key = true,
        .deinit = OwnedCtx.deinit,
        .sample_processor = .{ .ctx = &owned, .process = anyProcessor },
        .provider_generation = 1,
    };
    // Not installed: the caller keeps, and releases, its context.
    try testing.expect(!try dp.installPinnedTypeSupport("DDS::KeyedBytes", ts));
    try testing.expectEqual(@as(usize, 0), owned.freed);
    const after = dp.type_support_registry.get("DDS::KeyedBytes").?;
    try testing.expectEqual(before.ctx, after.ctx);
    try testing.expect(after.builtin);
}

/// Fails exactly one allocation, the `fail_at`th: std.testing.FailingAllocator
/// fails every one from its index on, which hides a failure its caller drops.
const OneFailure = struct {
    parent: std.mem.Allocator,
    count: usize = 0,
    fail_at: usize = std.math.maxInt(usize),

    fn allocator(self: *OneFailure) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        defer self.count += 1;
        if (self.count == self.fail_at) return null;
        return self.parent.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        return self.parent.rawResize(mem, a, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        return self.parent.rawRemap(mem, a, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(mem, a, ra);
    }
};

test "builtin types: a failed allocation leaves no participant, or one with all four and their metadata" {
    var mr: ManualRuntime = undefined;
    mr.init();
    defer mr.deinit();
    var delivery = try IntraProcessDelivery.init(testing.allocator);
    defer delivery.deinit();
    const t = try delivery.newTransport();
    defer t.deinit();
    const d = try delivery.newDiscovery();
    defer d.deinit();
    var fa: OneFailure = .{ .parent = testing.allocator };
    const factory = try DomainParticipantFactoryImpl.init(fa.allocator(), t.transport(), d.toDiscovery(), noop_security, .spec_random, .{});
    defer factory.deinit();
    const create = struct {
        fn run(f: *DomainParticipantFactoryImpl) ?*DomainParticipantImpl {
            return f.createParticipantWithConfigOwned(test_domain.get(), &.{}, null, 0, .{}, null);
        }
    }.run;
    // A participant created without failures, and how many allocations that takes.
    var has_metadata: [DomainParticipantImpl.builtin_type_names.len]bool = undefined;
    const allocations = blk: {
        const start = fa.count;
        const ref = create(factory).?;
        const n = fa.count - start;
        for (DomainParticipantImpl.builtin_type_names, &has_metadata) |name, *has| has.* = ref.type_metadata.minimalKey(name) != null;
        try testing.expectEqual(DDS.RETCODE_OK, factory.toDDSFactory().delete_participant(ref.toDDSParticipant()));
        mr.settle();
        break :blk n;
    };
    // Each of those allocations fails in turn, those registering the built-in
    // types and their metadata among them: no participant, or one that has
    // them all as that one does.
    var refused: usize = 0;
    for (0..allocations) |k| {
        fa.fail_at = fa.count + k;
        const got = create(factory);
        fa.fail_at = std.math.maxInt(usize);
        mr.settle();
        const p = got orelse {
            refused += 1;
            continue;
        };
        for (DomainParticipantImpl.builtin_type_names, has_metadata) |name, has| {
            try testing.expect(p.type_support_registry.get(name).?.builtin);
            try testing.expectEqual(has, p.type_metadata.minimalKey(name) != null);
        }
        try testing.expectEqual(DDS.RETCODE_OK, factory.toDDSFactory().delete_participant(p.toDDSParticipant()));
        mr.settle();
    }
    try testing.expect(refused > 0);
}

/// Takes the one sample `r` has, which `check` inspects.
fn takeOne(fx: *Fixture, r: anytype, comptime T: type, check: anytype) !void {
    fx.mr.settle();
    var sample: T = .{};
    var info: DDS.SampleInfo = undefined;
    try testing.expect(try r.take_next_sample(&sample, &info));
    defer sample.deinit(testing.allocator);
    try check.run(sample, info);
    var extra: T = .{};
    defer extra.deinit(testing.allocator);
    try testing.expect(!try r.take_next_sample(&extra, &info));
}

const Expect = struct {
    value: ?[]const u8 = null,
    valid: bool = true,
    state: DDS.InstanceStateKind = DDS.ALIVE_INSTANCE_STATE,
    sec: ?i32 = null,

    fn run(self: Expect, sample: anytype, info: DDS.SampleInfo) !void {
        try testing.expectEqual(self.valid, info.valid_data);
        try testing.expectEqual(self.state, info.instance_state);
        if (self.sec) |sec| try testing.expectEqual(sec, info.source_timestamp.sec);
        const want = self.value orelse return;
        const got: []const u8 = switch (@TypeOf(sample)) {
            B.KeyedString => sample.value,
            else => if (sample.value._buffer) |p| p[0..sample.value._length] else &.{},
        };
        try testing.expectEqualSlices(u8, want, got);
    }
};

test "builtin types: the Annex E writer operations of KeyedString" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const dw, const dr = try fx.pair("BuiltinKeyedStringOps", "DDS::KeyedString");
    const w = B.KeyedStringDataWriter.init(dw, testing.allocator);
    const r = B.KeyedStringDataReader.init(dr, testing.allocator);

    const h = w.register_instance_w_key("k1");
    try testing.expect(h != DDS.HANDLE_NIL);
    try testing.expectEqual(h, w.register_instance_w_key_w_timestamp("k1", .{ .sec = 1, .nanosec = 0 }));
    try testing.expectEqual(h, w.lookup_instance_w_key("k1"));
    try testing.expectEqual(DDS.HANDLE_NIL, w.lookup_instance_w_key("absent"));
    var key: []const u8 = "";
    try w.get_key_value_w_key(&key, h);
    defer testing.allocator.free(key);
    try testing.expectEqualStrings("k1", key);

    try w.write_string_w_key("k1", "one", h);
    try takeOne(fx, r, B.KeyedString, Expect{ .value = "one" });
    try w.write_string_w_key_w_timestamp("k2", "two", DDS.HANDLE_NIL, .{ .sec = 5, .nanosec = 7 });
    try takeOne(fx, r, B.KeyedString, Expect{ .value = "two", .sec = 5 });
    try w.dispose_w_key("k1");
    try takeOne(fx, r, B.KeyedString, Expect{ .valid = false, .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE });
    try w.dispose_w_key_w_timestamp("k2", .{ .sec = 7, .nanosec = 0 });
    try takeOne(fx, r, B.KeyedString, Expect{ .valid = false, .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .sec = 7 });
    try w.write_string_w_key("k1", "again", DDS.HANDLE_NIL);
    try takeOne(fx, r, B.KeyedString, Expect{ .value = "again" });
    // The writer disposes what it unregisters (autodispose_unregistered_instances).
    try w.unregister_instance_w_key("k1");
    try takeOne(fx, r, B.KeyedString, Expect{ .valid = false, .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE });
    try w.write_string_w_key("k2", "back", DDS.HANDLE_NIL);
    try takeOne(fx, r, B.KeyedString, Expect{ .value = "back" });
    try w.unregister_instance_w_key_w_timestamp("k2", .{ .sec = 9, .nanosec = 0 });
    try takeOne(fx, r, B.KeyedString, Expect{ .valid = false, .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .sec = 9 });
}

test "builtin types: write_w_bytes and write_bytes_w_key take a window of the bytes" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const bytes = [_]u8{ 9, 8, 7, 6, 5 };
    const bdw, const bdr = try fx.pair("BuiltinBytesOps", "DDS::Bytes");
    const bw = B.BytesDataWriter.init(bdw, testing.allocator);
    const br = B.BytesDataReader.init(bdr, testing.allocator);
    try bw.write_w_bytes(&bytes, 1, 3, DDS.HANDLE_NIL);
    try takeOne(fx, br, B.Bytes, Expect{ .value = &.{ 8, 7, 6 } });
    try bw.write_w_bytes_w_timestamp(&bytes, 5, 0, DDS.HANDLE_NIL, .{ .sec = 3, .nanosec = 0 });
    try takeOne(fx, br, B.Bytes, Expect{ .value = &.{}, .sec = 3 });
    try testing.expectError(error.BadParameter, bw.write_w_bytes(&bytes, 3, 3, DDS.HANDLE_NIL));
    try testing.expectError(error.BadParameter, bw.write_w_bytes(&bytes, -1, 1, DDS.HANDLE_NIL));
    try testing.expectError(error.BadParameter, bw.write_w_bytes(&bytes, 0, -1, DDS.HANDLE_NIL));

    const kdw, const kdr = try fx.pair("BuiltinKeyedBytesOps", "DDS::KeyedBytes");
    const kw = B.KeyedBytesDataWriter.init(kdw, testing.allocator);
    const kr = B.KeyedBytesDataReader.init(kdr, testing.allocator);
    try kw.write_bytes_w_key("k", &bytes, 4, 1, DDS.HANDLE_NIL);
    try takeOne(fx, kr, B.KeyedBytes, Expect{ .value = &.{5} });
    try kw.write_bytes_w_key_w_timestamp("k", &bytes, 0, 2, DDS.HANDLE_NIL, .{ .sec = 4, .nanosec = 0 });
    try takeOne(fx, kr, B.KeyedBytes, Expect{ .value = &.{ 9, 8 }, .sec = 4 });
    try testing.expectError(error.BadParameter, kw.write_bytes_w_key("k", &bytes, 0, 6, DDS.HANDLE_NIL));
    try testing.expect(kw.lookup_instance_w_key("k") != DDS.HANDLE_NIL);
}
