//! Tests for the get_field wiring a DataReader takes at creation, through
//! the participant/subscriber refresh callback (see reader.zig's cft_ptr
//! field and subscriber.zig's ParticipantCbs.register_get_field_refresh doc
//! comment). Registrations are immutable, so the reader is refreshed once,
//! synchronously under the participant's lock, as it is created.

const std = @import("std");
const test_domain = @import("test_domain");
const testing = std.testing;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const filter = zzdds.dcps.filter;
const FilterValue = filter.FilterValue;
const ContentFilteredTopicImpl = zzdds.dcps.ContentFilteredTopicImpl;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const DataReaderImpl = zzdds.dcps.DataReaderImpl;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const noop_security = zzdds.noop_security.noop_security_plugins;

// get_field implementations distinguishable by identity (compared via
// function pointer equality on TypeSupport.get_field / CdrFieldGetter.func).
fn getFieldA(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) ?FilterValue {
    return .{ .int = 1 };
}
fn acceptAll(_: *anyopaque, _: []const u8, _: bool) anyerror![16]u8 {
    return std.mem.zeroes([16]u8);
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    delivery: zzdds.intraprocess.IntraProcessDelivery,
    t_r: *zzdds.intraprocess.MemoryTransport,
    d_r: *zzdds.intraprocess.DirectDiscovery,
    factory_r: *DomainParticipantFactoryImpl,
    dp_r: DDS.DomainParticipant,
    sub_r: DDS.Subscriber,
    topic_r: DDS.Topic,

    /// Registers `ts`, if given, before creating the topic.
    fn init(alloc: std.mem.Allocator, ts: ?zzdds.dcps.TypeSupport) !Fixture {
        var delivery = try zzdds.intraprocess.IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();
        const t_r = try delivery.newTransport();
        errdefer t_r.deinit();
        const d_r = try delivery.newDiscovery();
        errdefer d_r.deinit();
        const factory_r = try DomainParticipantFactoryImpl.init(alloc, t_r.transport(), d_r.toDiscovery(), noop_security, .spec_random, .{});
        errdefer factory_r.deinit();
        const dp_r = factory_r.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        if (ts) |support| {
            const dp_impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp_r.ptr));
            if (!dp_impl.registerTypeSupport("GfrType", support)) return error.RegistrationFailed;
        }
        const sub_r = dp_r.create_subscriber(.{}, null, 0);
        const topic_r = dp_r.create_topic("GfrTopic", "GfrType", .{}, null, 0);

        return .{
            .alloc = alloc,
            .delivery = delivery,
            .t_r = t_r,
            .d_r = d_r,
            .factory_r = factory_r,
            .dp_r = dp_r,
            .sub_r = sub_r,
            .topic_r = topic_r,
        };
    }

    fn deinit(self: *Fixture) void {
        _ = self.factory_r.toDDSFactory().delete_participant(self.dp_r);
        self.factory_r.deinit();
        self.d_r.deinit();
        self.t_r.deinit();
        self.delivery.deinit();
    }

    fn dpImpl(self: *const Fixture) *DomainParticipantImpl {
        return @ptrCast(@alignCast(self.dp_r.ptr));
    }
};

test "get_field refresh: a reader created against a CFT takes the registered getters" {
    const alloc = testing.allocator;
    const Project = struct {
        fn batch(ctx: *anyopaque, _: []const u8, _: []const []const u8, results: []zzdds.dcps.filter.FieldResult) bool {
            const calls: *usize = @ptrCast(@alignCast(ctx));
            calls.* += 1;
            for (results) |*result| result.value = .{ .int = 1 };
            return true;
        }
    };
    var calls: usize = 0;
    var fx = try Fixture.init(alloc, .{
        .ctx = &calls,
        .process = acceptAll,
        .get_field = getFieldA,
        .get_fields = Project.batch,
    });
    defer fx.deinit();

    const cft_dds = fx.dp_r.create_contentfilteredtopic("GfrCft", fx.topic_r, "x = 1 AND y = 1", &DDS.StringSeq{});
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    const dr_raw = fx.sub_r.create_datareader(cft.toTopicDescription(), .{}, null, 0);
    const dr: *DataReaderImpl = @ptrCast(@alignCast(dr_raw.ptr));

    dr.mu.lock();
    defer dr.mu.unlock();
    try testing.expect(dr.cft_ptr == cft);
    try testing.expect(dr.cft_filter != null);
    // The registration's own getter, behind its checked context.
    try testing.expect(dr.cft_filter.?.get_field_fn.func != &getFieldA);
    try testing.expectEqual(@as(i64, 1), dr.cft_filter.?.get_field_fn.get("", "x", &.{}).?.int);
    try testing.expect(dr.cft_filter.?.matches(""));
    if (cft.parsed_expr != null) try testing.expectEqual(1, calls);
}

test "get_field refresh: reader created against a CFT of an unregistered type has no cft_filter" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc, null);
    defer fx.deinit();

    const cft_dds = fx.dp_r.create_contentfilteredtopic("GfrCft2", fx.topic_r, "", &DDS.StringSeq{});
    defer _ = fx.dp_r.vtable.delete_contentfilteredtopic(fx.dp_r.ptr, cft_dds);
    const cft: *ContentFilteredTopicImpl = @ptrCast(@alignCast(cft_dds.ptr));

    const dr_raw = fx.sub_r.create_datareader(cft.toTopicDescription(), .{}, null, 0);
    const dr: *DataReaderImpl = @ptrCast(@alignCast(dr_raw.ptr));

    dr.mu.lock();
    try testing.expect(dr.cft_ptr == cft);
    try testing.expect(dr.cft_filter == null);
    try testing.expect(dr.get_field_fn == null);
    dr.mu.unlock();
}
