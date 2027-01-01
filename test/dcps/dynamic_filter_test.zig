//! Readers' filters reading fields through types' complete TypeObjects
//! (docs/design/dynamic-data.md, section 3): nested members, which the
//! generated getters can't reach; the runtime switch; `field_access`; a type
//! support with no `get_field`; and metadata registered after a reader.

const std = @import("std");
const testing = std.testing;
const zzdds = @import("zzdds");
const zidl_cdr = @import("zidl_cdr");
const DDS = @import("zzdds_generated").DDS;
const test_domain = @import("test_domain");
const DV = @import("dynamic_view_types").DV;

const filter = zzdds.dcps.filter;
const FilterValue = filter.FilterValue;
const ContentFilteredTopicImpl = zzdds.dcps.ContentFilteredTopicImpl;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const DataReaderImpl = zzdds.dcps.DataReaderImpl;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const noop_security = zzdds.noop_security.noop_security_plugins;
const alloc = testing.allocator;

const type_name = "DV::AppAll";

const Fixture = struct {
    delivery: zzdds.intraprocess.IntraProcessDelivery,
    t: *zzdds.intraprocess.MemoryTransport,
    d: *zzdds.intraprocess.DirectDiscovery,
    factory: *DomainParticipantFactoryImpl,
    dp: DDS.DomainParticipant,
    sub: DDS.Subscriber,
    topic: DDS.Topic,

    const Register = enum {
        /// The generated registration, metadata included.
        generated,
        /// A type support of the caller's, without metadata.
        custom,
    };

    fn init(config: zzdds.config.Config, register: Register, ts: zzdds.dcps.TypeSupport) !Fixture {
        var delivery = try zzdds.intraprocess.IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();
        const t = try delivery.newTransport();
        errdefer t.deinit();
        const d = try delivery.newDiscovery();
        errdefer d.deinit();
        const factory = try DomainParticipantFactoryImpl.init(alloc, t.transport(), d.toDiscovery(), noop_security, .spec_random, config);
        errdefer factory.deinit();
        const dp = factory.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        switch (register) {
            .generated => if (!DV.AppAllTypeSupport.register(dp, null, alloc)) return error.RegistrationFailed,
            .custom => if (!zzdds.registerTypeSupport(dp, type_name, ts)) return error.RegistrationFailed,
        }
        return .{
            .delivery = delivery,
            .t = t,
            .d = d,
            .factory = factory,
            .dp = dp,
            .sub = dp.create_subscriber(.{}, null, 0),
            .topic = dp.create_topic("DynamicFilterTopic", type_name, .{}, null, 0),
        };
    }

    fn deinit(self: *Fixture) void {
        _ = self.dp.delete_contained_entities();
        _ = self.factory.toDDSFactory().delete_participant(self.dp);
        self.factory.deinit();
        self.d.deinit();
        self.t.deinit();
        self.delivery.deinit();
    }

    /// A reader of a ContentFilteredTopic with `expression`.
    fn reader(self: *Fixture, name: [:0]const u8, expression: [:0]const u8) *DataReaderImpl {
        const cft = self.dp.create_contentfilteredtopic(name, self.topic, expression, &DDS.StringSeq{});
        const impl: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft.ptr));
        const dr = self.sub.create_datareader(impl.toTopicDescription(), .{}, null, 0);
        return @ptrCast(@alignCast(dr.ptr));
    }
};

/// Whether `dr`'s filter passes `payload`; null when it has no filter.
fn passes(dr: *DataReaderImpl, payload: []const u8) ?bool {
    dr.mu.lock();
    defer dr.mu.unlock();
    const f = dr.cft_filter orelse return null;
    return f.matches(payload);
}

fn acceptAll(_: *anyopaque, _: []const u8, _: bool) anyerror![16]u8 {
    return std.mem.zeroes([16]u8);
}

/// A generated getter that answers 99 for every name.
fn always99(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) ?FilterValue {
    return .{ .int = 99 };
}

var dummy: u8 = 0;

fn custom(get_field: ?*const fn (*anyopaque, []const u8, []const u8, []u8) ?FilterValue, access: zzdds.dcps.FieldAccess) zzdds.dcps.TypeSupport {
    return .{ .ctx = &dummy, .process = acceptAll, .get_field = get_field, .field_access = access };
}

fn sample(i32_: i32, y: i32) DV.AppAll {
    return .{
        .au1 = .{ ._d = 1, ._u = .{ .i = .{ .x = 3, .s = "u" } } },
        .i32 = i32_,
        .ai = .{ .y = y, .z = 0.5 },
        .s = "app",
        .mi = .{ .w = 6, .t = "t" },
    };
}

fn encode(comptime version: zidl_cdr.XcdrVersion, value: anytype) ![]u8 {
    const X = @TypeOf(value);
    const W = struct {
        fn write(w: anytype, v: X) !void {
            try w.writeEncapHeaderDelimited();
            try X.serialize(w, v);
        }
    };
    return zidl_cdr.serializeAlloc(.none, version, .little, alloc, value, W.write);
}

test "a filter on a nested member reads it through the type's TypeObjects" {
    var fx = try Fixture.init(.{}, .generated, undefined);
    defer fx.deinit();
    const dr = fx.reader("NestedOne", "ai.y = 5");
    const both = fx.reader("NestedBoth", "i32 = 3 AND ai.y = 5 AND mi.t = 't'");
    inline for (.{ .xcdr1, .xcdr2 }) |version| {
        const yes = try encode(version, sample(3, 5));
        defer alloc.free(yes);
        const no = try encode(version, sample(3, 6));
        defer alloc.free(no);
        try testing.expectEqual(@as(?bool, true), passes(dr, yes));
        try testing.expectEqual(@as(?bool, false), passes(dr, no));
        try testing.expectEqual(@as(?bool, true), passes(both, yes));
        try testing.expectEqual(@as(?bool, false), passes(both, no));
    }
}

test "with dynamic data off, a filter can't read a nested member, so passes every sample" {
    var fx = try Fixture.init(.{ .xtypes = .{ .dynamic_data_filtering = false } }, .generated, undefined);
    defer fx.deinit();
    const nested = fx.reader("OffNested", "ai.y = 5");
    const top = fx.reader("OffTop", "i32 = 4");
    const payload = try encode(.xcdr2, sample(3, 6));
    defer alloc.free(payload);
    // A filter that can't be evaluated passes the sample.
    try testing.expectEqual(@as(?bool, true), passes(nested, payload));
    try testing.expectEqual(@as(?bool, false), passes(top, payload));
}

test "a type support without get_field filters through the view alone" {
    var fx = try Fixture.init(.{}, .custom, custom(null, .auto));
    defer fx.deinit();
    try zzdds.registerTypeMetadata(fx.dp, type_name, DV.AppAll._xtypes.type_information, DV.AppAll._xtypes.type_objects);
    const one = fx.reader("ViewOne", "i32 = 3");
    const both = fx.reader("ViewBoth", "i32 = 3 AND ai.y = 5");
    const yes = try encode(.xcdr2, sample(3, 5));
    defer alloc.free(yes);
    const no = try encode(.xcdr2, sample(3, 6));
    defer alloc.free(no);
    try testing.expectEqual(@as(?bool, true), passes(one, yes));
    try testing.expectEqual(@as(?bool, true), passes(both, yes));
    try testing.expectEqual(@as(?bool, false), passes(both, no));

    // A QueryCondition needs a getter: the view is one.
    const dr = fx.sub.create_datareader(fx.topic.vtable.as_TopicDescription(fx.topic.ptr), .{}, null, 0);
    const qc = dr.create_querycondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, "ai.y = 5", null);
    try testing.expect(qc.ptr != zzdds.dcps.NIL_PTR);
}

test "field_access chooses which getter answers first" {
    const payload = try encode(.xcdr2, sample(3, 5));
    defer alloc.free(payload);
    {
        // The generated getter first: it answers 99 for every name.
        var fx = try Fixture.init(.{}, .custom, custom(always99, .auto));
        defer fx.deinit();
        try zzdds.registerTypeMetadata(fx.dp, type_name, DV.AppAll._xtypes.type_information, DV.AppAll._xtypes.type_objects);
        try testing.expectEqual(@as(?bool, false), passes(fx.reader("GenTop", "i32 = 3"), payload));
        try testing.expectEqual(@as(?bool, true), passes(fx.reader("GenBoth", "i32 = 99 AND ai.y = 99"), payload));
    }
    {
        // The view first; names it doesn't know go to the generated getter.
        var fx = try Fixture.init(.{}, .custom, custom(always99, .dynamic));
        defer fx.deinit();
        try zzdds.registerTypeMetadata(fx.dp, type_name, DV.AppAll._xtypes.type_information, DV.AppAll._xtypes.type_objects);
        try testing.expectEqual(@as(?bool, true), passes(fx.reader("DynTop", "i32 = 3"), payload));
        // Were it unanswered, the filter couldn't be evaluated and would pass.
        try testing.expectEqual(@as(?bool, false), passes(fx.reader("DynUnknown", "nosuch <> 99"), payload));
        try testing.expectEqual(@as(?bool, false), passes(fx.reader("DynBoth", "i32 = 3 AND ai.y = 5 AND nosuch <> 99"), payload));
        // An absent optional has no value, so the filter can't be evaluated
        // and passes; the generated getter, which would say 99, isn't asked.
        try testing.expectEqual(@as(?bool, true), passes(fx.reader("DynAbsent", "opt <> 99"), payload));
    }
}

test "metadata registered after a reader gives it a getter that reads through it" {
    var fx = try Fixture.init(.{}, .custom, custom(null, .auto));
    defer fx.deinit();
    const dr = fx.reader("Late", "ai.y = 5");
    const payload = try encode(.xcdr2, sample(3, 5));
    defer alloc.free(payload);
    try testing.expectEqual(@as(?bool, null), passes(dr, payload));
    try zzdds.registerTypeMetadata(fx.dp, type_name, DV.AppAll._xtypes.type_information, DV.AppAll._xtypes.type_objects);
    try testing.expectEqual(@as(?bool, true), passes(dr, payload));
    // Registering the same metadata again changes nothing.
    try zzdds.registerTypeMetadata(fx.dp, type_name, DV.AppAll._xtypes.type_information, DV.AppAll._xtypes.type_objects);
    try testing.expectEqual(@as(?bool, true), passes(dr, payload));
}

test "with the view first, a member an older writer's type lacks goes to the generated getter" {
    // The reader's type is AppV2; the writer's, AppV1, lacks `b`.
    var fx = try Fixture.init(.{}, .custom, custom(always99, .dynamic));
    defer fx.deinit();
    try zzdds.registerTypeMetadata(fx.dp, type_name, DV.AppV2._xtypes.type_information, DV.AppV2._xtypes.type_objects);
    inline for (.{ .xcdr1, .xcdr2 }) |version| {
        const payload = try encode(version, DV.AppV1{ .a = 1, .s = "x" });
        defer alloc.free(payload);
        // Its default, which the view can't know, comes from the generated getter.
        try testing.expectEqual(@as(?bool, false), passes(fx.reader("OldB" ++ @tagName(version), "b <> 99"), payload));
        try testing.expectEqual(@as(?bool, false), passes(fx.reader("OldAB" ++ @tagName(version), "a = 1 AND b <> 99"), payload));
        try testing.expectEqual(@as(?bool, true), passes(fx.reader("OldA" ++ @tagName(version), "a = 1"), payload));
    }
}
