//! INCONSISTENT_TOPIC (DDS 1.4 §2.2.4.1): a Topic counts each discovered
//! DataWriter and DataReader with its name and a type inconsistent with its
//! own (DDS-XTypes 1.3 §7.6.3.4.2), and reports
//! it through its StatusCondition and `on_inconsistent_topic`, else the
//! participant's (§2.2.4.1.5).

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const TopicImpl = zzdds.dcps.TopicImpl;
const noop_security = zzdds.noop_security.noop_security_plugins;

const testing = std.testing;

const TOPIC = "InconsistentTopic";

/// Two participants over IntraProcessDelivery, on a ManualRuntime: `dp_a`
/// makes the endpoints, `dp_b` the Topic under test.
const Fixture = struct {
    mr: *ManualRuntime,
    delivery: IntraProcessDelivery,
    t_a: *zzdds.intraprocess.MemoryTransport,
    d_a: *zzdds.intraprocess.DirectDiscovery,
    factory_a: *DomainParticipantFactoryImpl,
    dp_a: DDS.DomainParticipant,
    t_b: *zzdds.intraprocess.MemoryTransport,
    d_b: *zzdds.intraprocess.DirectDiscovery,
    factory_b: *DomainParticipantFactoryImpl,
    dp_b: DDS.DomainParticipant,

    fn init(alloc: std.mem.Allocator, b_qos: DDS.DomainParticipantQos) !Fixture {
        return initWith(alloc, b_qos, .{});
    }

    /// `dp_b`'s factory takes `b_config`.
    fn initWith(alloc: std.mem.Allocator, b_qos: DDS.DomainParticipantQos, b_config: zzdds.config.Config) !Fixture {
        return initAs(alloc, b_qos, b_config, false);
    }

    /// Type checks are answered by `Judge`, as a TypeLookup service would.
    fn initJudged(alloc: std.mem.Allocator) !Fixture {
        Judge.reset();
        return initAs(alloc, .{}, .{}, true);
    }

    fn initAs(alloc: std.mem.Allocator, b_qos: DDS.DomainParticipantQos, b_config: zzdds.config.Config, with_judge: bool) !Fixture {
        const mr = try std.heap.page_allocator.create(ManualRuntime);
        errdefer std.heap.page_allocator.destroy(mr);
        mr.init();
        errdefer mr.deinit();
        var delivery = try IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();

        const t_a = try delivery.newTransport();
        errdefer t_a.deinit();
        const d_a = try delivery.newDiscovery();
        errdefer d_a.deinit();
        if (with_judge) Judge.a = d_a;
        const factory_a = try DomainParticipantFactoryImpl.init(alloc, t_a.transport(), Judge.discovery(d_a, with_judge), noop_security, .spec_random, .{});
        errdefer factory_a.deinit();
        const dp_a = factory_a.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);

        const t_b = try delivery.newTransport();
        errdefer t_b.deinit();
        const d_b = try delivery.newDiscovery();
        errdefer d_b.deinit();
        const factory_b = try DomainParticipantFactoryImpl.init(alloc, t_b.transport(), Judge.discovery(d_b, with_judge), noop_security, .spec_random, b_config);
        errdefer factory_b.deinit();
        const dp_b = factory_b.toDDSFactory().create_participant(test_domain.get(), b_qos, null, 0);
        mr.settle();

        return .{
            .mr = mr,
            .delivery = delivery,
            .t_a = t_a,
            .d_a = d_a,
            .factory_a = factory_a,
            .dp_a = dp_a,
            .t_b = t_b,
            .d_b = d_b,
            .factory_b = factory_b,
            .dp_b = dp_b,
        };
    }

    fn deinit(self: *Fixture) void {
        self.mr.settle();
        _ = self.factory_a.toDDSFactory().delete_participant(self.dp_a);
        _ = self.factory_b.toDDSFactory().delete_participant(self.dp_b);
        self.mr.settle();
        self.factory_a.deinit();
        self.factory_b.deinit();
        self.d_a.deinit();
        self.d_b.deinit();
        self.t_a.deinit();
        self.t_b.deinit();
        self.delivery.deinit();
        self.mr.deinit();
        std.heap.page_allocator.destroy(self.mr);
    }

    /// `p` hears that the types of `dp_a`'s endpoints were judged: it
    /// decides their pairs again.
    fn judged(self: *Fixture, p: DDS.DomainParticipant) void {
        const a: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(self.dp_a.ptr));
        const impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(p.ptr));
        impl.disc_callbacks.on_types_judged.?(impl.disc_callbacks.ctx, a.guid.prefix);
        self.mr.settle();
    }

    /// A DataWriter and a DataReader of the reliability kinds given on
    /// `dp`'s Topic of `type_name`.
    fn endpointsOn(self: *Fixture, dp: DDS.DomainParticipant, type_name: [:0]const u8, writer: DDS.ReliabilityQosPolicyKind, reader: DDS.ReliabilityQosPolicyKind) BEndpoints {
        const topic = dp.create_topic(TOPIC, type_name, .{}, null, 0);
        var wq = DDS.DataWriterQos{};
        wq.reliability.kind = writer;
        const dw = dp.create_publisher(.{}, null, 0).create_datawriter(topic, wq, null, 0);
        var rq = DDS.DataReaderQos{};
        rq.reliability.kind = reader;
        const dr = dp.create_subscriber(.{}, null, 0).create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription(), rq, null, 0);
        self.mr.settle();
        return .{ .topic = topic, .dw = dw, .dr = dr };
    }

    /// A DataWriter and a DataReader on `dp_a`'s Topic of `type_name`.
    fn endpointsOfType(self: *Fixture, type_name: [:0]const u8) DDS.Topic {
        const topic = self.dp_a.create_topic(TOPIC, type_name, .{}, null, 0);
        const pub_ = self.dp_a.create_publisher(.{}, null, 0);
        _ = pub_.create_datawriter(topic, .{}, null, 0);
        const sub_ = self.dp_a.create_subscriber(.{}, null, 0);
        _ = sub_.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription(), .{}, null, 0);
        self.mr.settle();
        return topic;
    }
};

/// Answers the type checks of a Fixture's participants, in place of a
/// TypeLookup service, which in-process discovery doesn't have: null waits.
const Judge = struct {
    const Judgement = zzdds.discovery.TypeJudgement;
    var a: ?*zzdds.intraprocess.DirectDiscovery = null;
    var answer_a: ?Judgement = null;
    var answer_b: ?Judgement = null;
    /// `dp_b`'s answer for pairs in encoding version 2, when it differs.
    var answer_b_v2: ??Judgement = null;
    /// How often `dp_b` asked: in all, and of pairs in encoding version 1.
    var asked_b: u32 = 0;
    var asked_b_v1: u32 = 0;
    /// The readers' policies `dp_b` asked with, in order.
    var policies_b: [16]zzdds.discovery.TypeConsistency = undefined;
    var policies_b_len: usize = 0;
    var vtable: zzdds.discovery.Discovery.Vtable = undefined;

    fn reset() void {
        a = null;
        answer_a = null;
        answer_b = null;
        answer_b_v2 = null;
        asked_b = 0;
        asked_b_v1 = 0;
        policies_b_len = 0;
    }

    /// Whether `dp_b` asked with `policy`.
    fn askedWith(policy: zzdds.discovery.TypeConsistency) bool {
        for (policies_b[0..policies_b_len]) |p| if (std.meta.eql(p, policy)) return true;
        return false;
    }

    fn discovery(d: *zzdds.intraprocess.DirectDiscovery, with_judge: bool) zzdds.discovery.Discovery {
        const plain = d.toDiscovery();
        if (!with_judge) return plain;
        vtable = plain.vtable.*;
        vtable.type_judgement = judgement;
        return .{ .ctx = plain.ctx, .vtable = &vtable };
    }

    fn judgement(ctx: *anyopaque, q: *const zzdds.discovery.TypeQuery) ?Judgement {
        if (a != null and ctx == @as(*anyopaque, @ptrCast(a.?))) return answer_a;
        asked_b += 1;
        if (!q.encoding_version_2) asked_b_v1 += 1;
        if (policies_b_len < policies_b.len) {
            policies_b[policies_b_len] = q.consistency;
            policies_b_len += 1;
        }
        if (q.encoding_version_2) if (answer_b_v2) |v2| return v2;
        return answer_b;
    }
};

const Seen = struct {
    calls: u32 = 0,
    change_sum: i32 = 0,
    last: DDS.InconsistentTopicStatus = .{},
    handle: ?*anyopaque = null,
    /// Deletes `topic` from its own callback.
    delete_from: ?DDS.DomainParticipant = null,
    topic: DDS.Topic = undefined,
};

fn onInconsistent(handle: *anyopaque, status: *const DDS.InconsistentTopicStatus, ld: ?*anyopaque) callconv(.c) void {
    const seen: *Seen = @ptrCast(@alignCast(ld.?));
    seen.calls += 1;
    seen.change_sum += status.total_count_change;
    seen.last = status.*;
    seen.handle = handle;
    if (seen.delete_from) |dp| std.debug.assert(dp.vtable.delete_topic(dp.ptr, seen.topic) == DDS.RETCODE_OK);
}

fn topicListener(seen: *Seen) DDS.TopicListener {
    return .{ .listener_data = seen, .on_inconsistent_topic = onInconsistent };
}

fn statusOf(topic: DDS.Topic) DDS.InconsistentTopicStatus {
    var st: DDS.InconsistentTopicStatus = .{};
    std.debug.assert(topic.vtable.get_inconsistent_topic_status(topic.ptr, &st) == DDS.RETCODE_OK);
    return st;
}

fn statusChanges(topic: DDS.Topic) DDS.StatusMask {
    return topic.vtable.get_status_changes(topic.ptr);
}

fn cAbiHandle(topic: DDS.Topic) *anyopaque {
    return topic.vtable.get_c_abi_handle(topic.ptr);
}

fn topicOctets(bytes: []const u8) @FieldType(DDS.TopicDataQosPolicy, "value") {
    return .{ ._buffer = @constCast(bytes.ptr), ._length = @intCast(bytes.len), ._maximum = @intCast(bytes.len), ._release = false };
}

test "a discovered DataWriter and DataReader of another type count once each, and reach the Topic's listener" {
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    var seen = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);

    const topic_a = fx.endpointsOfType("TypeA");
    try testing.expect(seen.calls > 0);
    try testing.expectEqual(@as(i32, 2), seen.last.total_count);
    try testing.expectEqual(@as(i32, 2), seen.change_sum);
    try testing.expectEqual(cAbiHandle(topic_b), seen.handle.?);
    // The listener took the change.
    try testing.expect(statusChanges(topic_b) & DDS.INCONSISTENT_TOPIC_STATUS == 0);

    // Announced again, they are not counted again.
    var qos = DDS.TopicQos{};
    qos.topic_data.value = topicOctets("again");
    try testing.expectEqual(DDS.RETCODE_OK, topic_a.set_qos(qos));
    fx.mr.settle();
    const st = statusOf(topic_b);
    try testing.expectEqual(@as(i32, 2), st.total_count);
    try testing.expectEqual(@as(i32, 0), st.total_count_change);
    try testing.expectEqual(@as(i32, 2), seen.change_sum);
}

test "endpoints of the same type are not inconsistent" {
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    var seen = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);

    _ = fx.endpointsOfType("TypeB");
    try testing.expectEqual(@as(u32, 0), seen.calls);
    try testing.expect(statusChanges(topic_b) & DDS.INCONSISTENT_TOPIC_STATUS == 0);
    try testing.expectEqual(@as(i32, 0), statusOf(topic_b).total_count);
}

test "a Topic created after them counts the endpoints discovered already" {
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    _ = fx.endpointsOfType("TypeA");

    var seen = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);
    fx.mr.settle();
    try testing.expectEqual(@as(u32, 1), seen.calls);
    try testing.expectEqual(@as(i32, 2), seen.last.total_count);
    try testing.expectEqual(@as(i32, 2), seen.last.total_count_change);
    try testing.expectEqual(cAbiHandle(topic_b), seen.handle.?);
}

test "a Topic with no listener of its own reaches the participant's on_inconsistent_topic, with the Topic's handle" {
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    var seen = Seen{};
    const dp_listener = DDS.DomainParticipantListener{ .listener_data = &seen, .on_inconsistent_topic = onInconsistent };
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp_b.vtable.set_listener(fx.dp_b.ptr, &dp_listener, DDS.INCONSISTENT_TOPIC_STATUS));
    // Its own listener, without the status in its mask, does not take it.
    var own = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&own), 0);

    _ = fx.endpointsOfType("TypeA");
    try testing.expectEqual(@as(u32, 0), own.calls);
    try testing.expect(seen.calls > 0);
    try testing.expectEqual(@as(i32, 2), seen.change_sum);
    try testing.expectEqual(cAbiHandle(topic_b), seen.handle.?);
}

test "with no listener, the status waits for the getter and wakes the StatusCondition" {
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const cond = topic_b.vtable.get_statuscondition(topic_b.ptr);
    try testing.expectEqual(DDS.RETCODE_OK, cond.vtable.set_enabled_statuses(cond.ptr, DDS.INCONSISTENT_TOPIC_STATUS));
    try testing.expect(!cond.vtable.get_trigger_value(cond.ptr));

    _ = fx.endpointsOfType("TypeA");
    try testing.expect(cond.vtable.get_trigger_value(cond.ptr));
    const st = statusOf(topic_b);
    try testing.expectEqual(@as(i32, 2), st.total_count);
    try testing.expectEqual(@as(i32, 2), st.total_count_change);
    try testing.expect(!cond.vtable.get_trigger_value(cond.ptr));
    try testing.expectEqual(@as(i32, 0), statusOf(topic_b).total_count_change);
}

test "a disabled Topic counts them, and its listener runs once it is enabled" {
    var b_qos = DDS.DomainParticipantQos{};
    b_qos.entity_factory.autoenable_created_entities = false;
    var fx = try Fixture.init(testing.allocator, b_qos);
    defer fx.deinit();
    var seen = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);

    _ = fx.endpointsOfType("TypeA");
    try testing.expectEqual(@as(u32, 0), seen.calls);
    try testing.expect(statusChanges(topic_b) & DDS.INCONSISTENT_TOPIC_STATUS != 0);

    try testing.expectEqual(DDS.RETCODE_OK, topic_b.vtable.enable(topic_b.ptr));
    fx.mr.settle();
    try testing.expectEqual(@as(u32, 1), seen.calls);
    try testing.expectEqual(@as(i32, 2), seen.last.total_count);
    try testing.expectEqual(@as(i32, 2), seen.last.total_count_change);
}

test "a Topic deleted from its own on_inconsistent_topic is freed once the callback returns" {
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    var seen = Seen{ .delete_from = fx.dp_b };
    seen.topic = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);

    _ = fx.endpointsOfType("TypeA");
    try testing.expectEqual(@as(u32, 1), seen.calls);
    const p: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(fx.dp_b.ptr));
    try testing.expectEqual(@as(usize, 0), p.topics.items.len);
}

test "endpoints whose TypeInformation names other minimal types wait, with no TypeLookup service to compare them" {
    // A library without the service matches them on type names.
    if (!((zzdds.config.XTypesConfig{}).typeLookup() catch unreachable)) return error.SkipZigTest;
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    const md = zzdds.xtypes.metadata;
    const wire = zzdds.xtypes.wire;
    const a = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 1), .object = "a" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 1), .object = "a complete" }});
    defer a.deinit(testing.allocator);
    const b = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 2), .object = "b" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 2), .object = "b complete" }});
    defer b.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", a.type_information, a.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", b.type_information, b.type_objects);

    var seen = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);
    const pub_b = fx.dp_b.create_publisher(.{}, null, 0);
    const dw_b = pub_b.create_datawriter(topic_b, .{}, null, 0);
    const sub_b = fx.dp_b.create_subscriber(.{}, null, 0);
    const dr_b = sub_b.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription(), .{}, null, 0);

    // dp_a's writer and reader announce the other identifiers, under the
    // same type name. In-process discovery fetches no types: the pairs wait,
    // unmatched, and aren't inconsistent.
    _ = fx.endpointsOfType("TypeB");
    try testing.expectEqual(@as(i32, 0), publicationsMatched(dw_b));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(dr_b));
    try testing.expectEqual(@as(u32, 0), seen.calls);
}

test "endpoints of differently named types with one identifier match, and aren't inconsistent" {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    const md = zzdds.xtypes.metadata;
    const wire = zzdds.xtypes.wire;
    const one = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 1), .object = "a" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 1), .object = "a complete" }});
    defer one.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeA", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", one.type_information, one.type_objects);

    var seen = Seen{};
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, topicListener(&seen), DDS.INCONSISTENT_TOPIC_STATUS);
    const pub_b = fx.dp_b.create_publisher(.{}, null, 0);
    const dw_b = pub_b.create_datawriter(topic_b, .{}, null, 0);
    const sub_b = fx.dp_b.create_subscriber(.{}, null, 0);
    const dr_b = sub_b.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription(), .{}, null, 0);

    // DDS-XTypes 1.3 §7.6.3.4.2: with type information on both sides, type
    // names aren't compared.
    _ = fx.endpointsOfType("TypeA");
    try testing.expectEqual(@as(i32, 1), publicationsMatched(dw_b));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(dr_b));
    try testing.expectEqual(@as(u32, 0), seen.calls);
    try testing.expectEqual(@as(i32, 0), statusOf(topic_b).total_count);
}

test "a remote reader's type consistency policy, or its absence, decides its match" {
    try checkPolicies(true);
}

test "without the TypeLookup service, type names decide what differing identifiers would wait for" {
    try checkPolicies(false);
}

/// A remote reader of each policy case against `dp_b`'s writer, with
/// `dp_b` running the TypeLookup service or not. In-process discovery
/// fetches no types, so with the service a pair that needs its types
/// compared waits.
fn checkPolicies(type_lookup: bool) !void {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    const xt: zzdds.config.XTypesConfig = .{ .type_lookup_enabled = type_lookup };
    _ = xt.typeLookup() catch return error.SkipZigTest; // -Dtype-lookup=false
    var fx = try Fixture.initWith(testing.allocator, .{}, .{ .xtypes = xt });
    defer fx.deinit();
    const md = zzdds.xtypes.metadata;
    const wire = zzdds.xtypes.wire;
    const ours = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 1), .object = "a" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 1), .object = "a complete" }});
    defer ours.deinit(testing.allocator);
    const other = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 2), .object = "b" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 2), .object = "b complete" }});
    defer other.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", ours.type_information, ours.type_objects);
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const pub_b = fx.dp_b.create_publisher(.{}, null, 0);
    const dw_b = pub_b.create_datawriter(topic_b, .{}, null, 0);
    fx.mr.settle();

    const TC = zzdds.discovery.TypeConsistency;
    const disallow = TC.decode(&.{ 0, 0 }, true);
    const Outcome = enum { matches, waits, inconsistent };
    const Case = struct { type_name: []const u8, info: []const u8, policy: ?TC, with: Outcome, without: Outcome };
    const cases = [_]Case{
        // Differing identifiers: DISALLOW needs them equal, with or without
        // the service.
        .{ .type_name = "TypeB", .info = other.type_information, .policy = disallow, .with = .inconsistent, .without = .inconsistent },
        .{ .type_name = "Other", .info = other.type_information, .policy = disallow, .with = .inconsistent, .without = .inconsistent },
        // No policy, with TypeInformation: 1.3's default, ALLOW, which waits
        // for the types to be compared; without the service, names decide.
        .{ .type_name = "TypeB", .info = other.type_information, .policy = null, .with = .waits, .without = .matches },
        .{ .type_name = "Other", .info = other.type_information, .policy = null, .with = .waits, .without = .inconsistent },
        // Equal identifiers match, whatever the policy and names.
        .{ .type_name = "Other", .info = ours.type_information, .policy = disallow, .with = .matches, .without = .matches },
        // No type information: type names decide...
        .{ .type_name = "TypeB", .info = &.{}, .policy = null, .with = .matches, .without = .matches },
        .{ .type_name = "Other", .info = &.{}, .policy = null, .with = .inconsistent, .without = .inconsistent },
        // ...unless the reader forces type validation.
        .{ .type_name = "TypeB", .info = &.{}, .policy = .{ .force_type_validation = true }, .with = .inconsistent, .without = .inconsistent },
    };
    const p: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(fx.dp_b.ptr));
    var matched: i32 = 0;
    var inconsistent: i32 = 0;
    for (cases, 0..) |c, i| {
        fireRemoteReader(p, @intCast(i), c.type_name, c.info, c.policy);
        fx.mr.settle();
        switch (if (type_lookup) c.with else c.without) {
            .matches => matched += 1,
            .waits => {},
            .inconsistent => inconsistent += 1,
        }
        errdefer std.debug.print("case {d}: matched {d}, inconsistent {d}\n", .{ i, publicationsMatched(dw_b), statusOf(topic_b).total_count });
        try testing.expectEqual(matched, publicationsMatched(dw_b));
        try testing.expectEqual(inconsistent, statusOf(topic_b).total_count);
    }
}

/// Whether the library matches on types fetched with TypeLookup, which the
/// Judge stands in for.
fn typeLookupBuilt() bool {
    return (zzdds.config.XTypesConfig{}).typeLookup() catch unreachable;
}

test "a pair matched by type name waits, unmatched, once a type registered gives it identifiers to compare, and matches again once they're found assignable" {
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    const b = fx.endpointsOn(fx.dp_b, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .BEST_EFFORT_RELIABILITY_QOS);
    _ = fx.endpointsOfType("TypeB");
    // dp_b has no type information of its own: type names decide.
    try testing.expectEqual(@as(i32, 1), publicationsMatched(b.dw));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(b.dr));

    // Its own now differs from dp_a's: both pairs wait, and nothing passes.
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 0), publicationsMatched(b.dw));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(b.dr));

    Judge.answer_b = .assignable;
    fx.judged(fx.dp_b);
    try testing.expectEqual(@as(i32, 1), publicationsMatched(b.dw));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(b.dr));
    try testing.expectEqual(@as(i32, 0), statusOf(b.topic).total_count);
}

test "a local reader's TYPE_CONSISTENCY judges the remote writers it pairs with, and is what TypeLookup compares by" {
    if (comptime !@hasField(DDS.DataReaderQos, "type_consistency")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;

    const topic = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const td = @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    const sub_ = fx.dp_b.create_subscriber(.{}, null, 0);
    var rq = DDS.DataReaderQos{};
    rq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const allow = sub_.create_datareader(td, rq, null, 0);
    rq.type_consistency.kind = .DISALLOW_TYPE_COERCION;
    const disallow = sub_.create_datareader(td, rq, null, 0);
    rq.type_consistency = .{ .ignore_member_names = true, .prevent_type_widening = true };
    const strict_names = sub_.create_datareader(td, rq, null, 0);
    fx.mr.settle();
    _ = fx.endpointsOfType("TypeB");

    // The identifiers differ: ALLOW asks for the types to be compared, by
    // the reader's own flags, and matches the assignable writer; DISALLOW
    // needs them equal, whatever the comparison would say.
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(allow));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(disallow));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(strict_names));
    try testing.expect(Judge.askedWith(.{}));
    try testing.expect(Judge.askedWith(.{ .ignore_member_names = true, .prevent_type_widening = true }));
    for (Judge.policies_b[0..Judge.policies_b_len]) |p| try testing.expect(p.allow_type_coercion);
    // The Topic counts by the 1.3 defaults, which find them assignable.
    try testing.expectEqual(@as(i32, 0), statusOf(topic).total_count);
}

test "readers of one Topic whose policies judge a writer differently each count its incompatible QoS once" {
    if (comptime !@hasField(DDS.DataReaderQos, "type_consistency")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;

    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const td = @as(*TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription();
    const sub_b = fx.dp_b.create_subscriber(.{}, null, 0);
    // RELIABLE, against a best-effort writer: incompatible, once its types
    // are found assignable.
    var rq = DDS.DataReaderQos{};
    rq.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const reliable = sub_b.create_datareader(td, rq, null, 0);
    // Best effort, compatible, until it asks for a deadline the writer
    // doesn't offer.
    rq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const best_effort = sub_b.create_datareader(td, rq, null, 0);
    // Differing identifiers are inconsistent with DISALLOW.
    rq.type_consistency.kind = .DISALLOW_TYPE_COERCION;
    _ = sub_b.create_datareader(td, rq, null, 0);
    fx.mr.settle();

    const topic_a = fx.dp_a.create_topic(TOPIC, "TypeB", .{}, null, 0);
    var wq = DDS.DataWriterQos{};
    wq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const dw_a = fx.dp_a.create_publisher(.{}, null, 0).create_datawriter(topic_a, wq, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), try requestedIncompatibleCount(reliable));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(best_effort));

    // The writer announces itself again: nothing new is incompatible.
    const again = "again";
    wq.user_data.value = .{ ._buffer = @constCast(again.ptr), ._length = again.len, ._maximum = again.len, ._release = false };
    try testing.expectEqual(DDS.RETCODE_OK, dw_a.set_qos(wq));
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), try requestedIncompatibleCount(reliable));

    // The reader's own change makes the writer incompatible.
    var deadline = rq;
    deadline.type_consistency = .{};
    deadline.deadline.period = .{ .sec = 1, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, best_effort.set_qos(deadline));
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), try requestedIncompatibleCount(best_effort));
}

test "readers of different policies keep their answers for a writer, and stay matched once the client has dropped them" {
    if (comptime !@hasField(DDS.DataReaderQos, "type_consistency")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;

    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const td = @as(*TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription();
    const sub_b = fx.dp_b.create_subscriber(.{}, null, 0);
    var rq = DDS.DataReaderQos{};
    rq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const defaults = sub_b.create_datareader(td, rq, null, 0);
    rq.type_consistency.ignore_member_names = true;
    const names = sub_b.create_datareader(td, rq, null, 0);
    rq.type_consistency = .{ .kind = .DISALLOW_TYPE_COERCION };
    const disallow = sub_b.create_datareader(td, rq, null, 0);
    fx.mr.settle();

    const topic_a = fx.dp_a.create_topic(TOPIC, "TypeB", .{}, null, 0);
    var wq = DDS.DataWriterQos{};
    wq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const dw_a = fx.dp_a.create_publisher(.{}, null, 0).create_datawriter(topic_a, wq, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(defaults));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(names));

    // The client no longer answers, as once its bounded answers drop them:
    // the writer's refresh is judged by what its record kept, for each.
    Judge.answer_b = null;
    const again = "again";
    wq.user_data.value = .{ ._buffer = @constCast(again.ptr), ._length = again.len, ._maximum = again.len, ._release = false };
    try testing.expectEqual(DDS.RETCODE_OK, dw_a.set_qos(wq));
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(defaults));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(names));

    // A reader deleted is forgotten by the writers it found inconsistent.
    const p: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(fx.dp_b.ptr));
    const dw_rec = &p.discovered_writers.values()[0];
    try testing.expectEqual(@as(usize, 1), dw_rec.unchecked.ids.items.len);
    try testing.expectEqual(DDS.RETCODE_OK, sub_b.delete_datareader(disallow));
    try testing.expectEqual(@as(usize, 0), p.discovered_writers.values()[0].unchecked.ids.items.len);
}

test "a reader's TYPE_CONSISTENCY reaches the remote writers that judge it" {
    if (comptime !@hasField(DDS.DataReaderQos, "type_consistency")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    var wq = DDS.DataWriterQos{};
    wq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const dw_b = fx.dp_b.create_publisher(.{}, null, 0).create_datawriter(topic_b, wq, null, 0);
    fx.mr.settle();

    const topic_a = fx.dp_a.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const td = @as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription();
    const sub_a = fx.dp_a.create_subscriber(.{}, null, 0);
    var rq = DDS.DataReaderQos{};
    rq.type_consistency.kind = .DISALLOW_TYPE_COERCION;
    _ = sub_a.create_datareader(td, rq, null, 0);
    fx.mr.settle();
    // DISALLOW, with differing identifiers: dp_b's writer doesn't match it.
    try testing.expectEqual(@as(i32, 0), publicationsMatched(dw_b));
    _ = sub_a.create_datareader(td, .{}, null, 0);
    fx.mr.settle();
    // ALLOW, the default, and the Judge finds them assignable.
    try testing.expectEqual(@as(i32, 1), publicationsMatched(dw_b));
}

test "a local reader that forces type validation matches no writer without type information" {
    if (comptime !@hasField(DDS.DataReaderQos, "type_consistency")) return error.SkipZigTest;
    var fx = try Fixture.init(testing.allocator, .{});
    defer fx.deinit();
    const ours = try metadata(1);
    defer ours.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", ours.type_information, ours.type_objects);
    const topic = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const td = @as(*TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    const sub_ = fx.dp_b.create_subscriber(.{}, null, 0);
    var rq = DDS.DataReaderQos{};
    rq.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    const plain = sub_.create_datareader(td, rq, null, 0);
    rq.type_consistency.force_type_validation = true;
    const forced = sub_.create_datareader(td, rq, null, 0);
    fx.mr.settle();
    // dp_a registered no type information: its writer has only a name.
    _ = fx.endpointsOfType("TypeB");
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(plain));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(forced));
}

test "a waiting pair's incompatible QoS counts while it waits, and not again once its types are found assignable" {
    try checkWaitingQos(.remote_first);
    try checkWaitingQos(.local_first);
}

/// dp_b's best-effort writer and reliable reader against dp_a's, of types
/// to compare, discovered before dp_b's endpoints or after them.
fn checkWaitingQos(order: enum { remote_first, local_first }) !void {
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    var b: BEndpoints = undefined;
    if (order == .local_first) b = fx.endpointsOn(fx.dp_b, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .RELIABLE_RELIABILITY_QOS);
    _ = fx.endpointsOn(fx.dp_a, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .RELIABLE_RELIABILITY_QOS);
    if (order == .remote_first) b = fx.endpointsOn(fx.dp_b, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .RELIABLE_RELIABILITY_QOS);
    errdefer std.debug.print("{s}\n", .{@tagName(order)});
    try testing.expectEqual(@as(i32, 1), try offeredIncompatibleCount(b.dw));
    try testing.expectEqual(@as(i32, 1), try requestedIncompatibleCount(b.dr));

    Judge.answer_b = .assignable;
    fx.judged(fx.dp_b);
    try testing.expectEqual(@as(i32, 1), try offeredIncompatibleCount(b.dw));
    try testing.expectEqual(@as(i32, 1), try requestedIncompatibleCount(b.dr));
    try testing.expectEqual(@as(i32, 0), publicationsMatched(b.dw));
    try testing.expectEqual(@as(i32, 0), subscriptionsMatched(b.dr));
}

test "a pair of differently named types counts its incompatible QoS once a type registered makes it consistent" {
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeA", one.type_information, one.type_objects);
    const b = fx.endpointsOn(fx.dp_b, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .RELIABLE_RELIABILITY_QOS);
    _ = fx.endpointsOn(fx.dp_a, "TypeA", .BEST_EFFORT_RELIABILITY_QOS, .RELIABLE_RELIABILITY_QOS);
    // Inconsistent, by type name: their QoS isn't checked.
    try testing.expectEqual(@as(i32, 2), statusOf(b.topic).total_count);
    try testing.expectEqual(@as(i32, 0), try offeredIncompatibleCount(b.dw));
    try testing.expectEqual(@as(i32, 0), try requestedIncompatibleCount(b.dr));

    // One identifier: consistent, and their QoS is checked.
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", one.type_information, one.type_objects);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), try offeredIncompatibleCount(b.dw));
    try testing.expectEqual(@as(i32, 1), try requestedIncompatibleCount(b.dr));
}

test "a newly available type server reopens unresolved reader and writer pairs only" {
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .unresolved;
    const b = fx.endpointsOn(fx.dp_b, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .BEST_EFFORT_RELIABILITY_QOS);
    _ = fx.endpointsOfType("TypeB");
    try testing.expectEqual(0, publicationsMatched(b.dw));
    try testing.expectEqual(0, subscriptionsMatched(b.dr));
    const asked = Judge.asked_b;
    try testing.expect(asked > 0);

    // An ordinary completion for this peer leaves the cached answers alone.
    Judge.answer_b = .assignable;
    fx.judged(fx.dp_b);
    try testing.expectEqual(asked, Judge.asked_b);
    const peer: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(fx.dp_a.ptr));
    const impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(fx.dp_b.ptr));
    const cbs = impl.disc_callbacks;
    cbs.on_type_server_available.?(cbs.ctx, peer.guid.prefix);
    fx.mr.settle();
    try testing.expectEqual(1, publicationsMatched(b.dw));
    try testing.expectEqual(1, subscriptionsMatched(b.dr));

    const resolved = Judge.asked_b;
    Judge.answer_b = null;
    cbs.on_type_server_available.?(cbs.ctx, peer.guid.prefix);
    fx.mr.settle();
    try testing.expectEqual(resolved, Judge.asked_b);
}

test "a type check's answer is kept with the endpoint's record, and not asked for again" {
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;
    const b = fx.endpointsOn(fx.dp_b, "TypeB", .BEST_EFFORT_RELIABILITY_QOS, .BEST_EFFORT_RELIABILITY_QOS);
    _ = fx.endpointsOfType("TypeB");
    try testing.expectEqual(@as(i32, 1), publicationsMatched(b.dw));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(b.dr));
    const asked = Judge.asked_b;

    // The service no longer has the answer (it keeps a bounded number):
    // decided again, the pairs keep theirs.
    Judge.answer_b = null;
    fx.judged(fx.dp_b);
    try testing.expectEqual(asked, Judge.asked_b);
    try testing.expectEqual(@as(i32, 1), publicationsMatched(b.dw));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(b.dr));
}

test "a pair in XCDR1 is compared in encoding version 1, and one in XCDR2 in version 2" {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;
    var xcdr1 = [_]i16{DDS.XCDR_DATA_REPRESENTATION};
    const repr: DDS.DataRepresentationIdSeq = .{ ._maximum = 1, ._length = 1, ._buffer = &xcdr1, ._release = false };

    // A's XCDR1 writer and reader: B compares each pair in version 1.
    const topic_a = fx.dp_a.create_topic(TOPIC, "TypeB", .{}, null, 0);
    var wq = DDS.DataWriterQos{};
    wq.data_representation.value = repr;
    _ = fx.dp_a.create_publisher(.{}, null, 0).create_datawriter(topic_a, wq, null, 0);
    var rq = DDS.DataReaderQos{};
    rq.data_representation.value = repr;
    _ = fx.dp_a.create_subscriber(.{}, null, 0).create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), rq, null, 0);
    fx.mr.settle();
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const dw = fx.dp_b.create_publisher(.{}, null, 0).create_datawriter(topic_b, wq, null, 0);
    const dr = fx.dp_b.create_subscriber(.{}, null, 0).create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_b.ptr))).toTopicDescription(), rq, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), publicationsMatched(dw));
    try testing.expectEqual(@as(i32, 1), subscriptionsMatched(dr));
    try testing.expect(Judge.asked_b > 0);
    try testing.expectEqual(Judge.asked_b, Judge.asked_b_v1);

    // A's reader of the default representation accepts both: B's XCDR1
    // writer, and B's Topic, pair with it in version 1.
    var asked = Judge.asked_b;
    _ = fx.dp_a.create_subscriber(.{}, null, 0).create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), .{}, null, 0);
    fx.mr.settle();
    try testing.expect(Judge.asked_b > asked);
    try testing.expectEqual(Judge.asked_b, Judge.asked_b_v1);
    try testing.expectEqual(@as(i32, 2), publicationsMatched(dw));

    // A's XCDR2 writer: B compares its pair in version 2.
    asked = Judge.asked_b;
    var xcdr2 = [_]i16{DDS.XCDR2_DATA_REPRESENTATION};
    wq.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &xcdr2, ._release = false };
    _ = fx.dp_a.create_publisher(.{}, null, 0).create_datawriter(topic_a, wq, null, 0);
    fx.mr.settle();
    try testing.expect(Judge.asked_b > asked);
    try testing.expectEqual(asked, Judge.asked_b_v1);
}

test "a remote reader keeps its pairs' type answers apart in each encoding version" {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    Judge.answer_b = .assignable;
    // B's XCDR1 and XCDR2 writers pair with A's reader of the default
    // representation, which accepts both, in each version.
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const v1 = writerOf(fx, topic_b, DDS.XCDR_DATA_REPRESENTATION, .{});
    const v2 = writerOf(fx, topic_b, DDS.XCDR2_DATA_REPRESENTATION, .{});
    const topic_a = fx.dp_a.create_topic(TOPIC, "TypeB", .{}, null, 0);
    _ = fx.dp_a.create_subscriber(.{}, null, 0).create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), .{}, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), publicationsMatched(v1));
    try testing.expectEqual(@as(i32, 1), publicationsMatched(v2));
    const asked = Judge.asked_b;

    // The service no longer has the answers: decided again, both pairs keep
    // theirs.
    Judge.answer_b = null;
    fx.judged(fx.dp_b);
    try testing.expectEqual(asked, Judge.asked_b);
    try testing.expectEqual(@as(i32, 1), publicationsMatched(v1));
    try testing.expectEqual(@as(i32, 1), publicationsMatched(v2));
}

test "a remote reader's QoS is checked apart in each encoding version, and its incompatibility counts once" {
    try checkQosByVersion(.remote_first);
    try checkQosByVersion(.local_first);
}

/// B's XCDR2 and XCDR1 writers against A's reader, discovered before B's
/// writers or after them.
fn checkQosByVersion(order: enum { remote_first, local_first }) !void {
    if (comptime !@hasField(DDS.DataWriterQos, "data_representation")) return error.SkipZigTest;
    if (!typeLookupBuilt()) return error.SkipZigTest;
    errdefer std.debug.print("{s}\n", .{@tagName(order)});
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeB", one.type_information, one.type_objects);
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeB", two.type_information, two.type_objects);
    // A's reader accepts both, but its type is assignable in version 2
    // alone. It requests a shorter deadline than B's XCDR2 writer offers.
    Judge.answer_b = .not_assignable;
    Judge.answer_b_v2 = .assignable;
    var long = DDS.DataWriterQos{};
    long.deadline.period = .{ .sec = 2, .nanosec = 0 };
    const topic_b = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    const topic_a = fx.dp_a.create_topic(TOPIC, "TypeB", .{}, null, 0);
    var rq = DDS.DataReaderQos{};
    rq.deadline.period = .{ .sec = 1, .nanosec = 0 };
    const sub_a = fx.dp_a.create_subscriber(.{}, null, 0);
    if (order == .remote_first) _ = sub_a.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), rq, null, 0);
    fx.mr.settle();
    const v2 = writerOf(fx, topic_b, DDS.XCDR2_DATA_REPRESENTATION, long);
    const v1 = writerOf(fx, topic_b, DDS.XCDR_DATA_REPRESENTATION, long);
    if (order == .local_first) _ = sub_a.create_datareader(@as(*TopicImpl, @ptrCast(@alignCast(topic_a.ptr))).toTopicDescription(), rq, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 0), try offeredIncompatibleCount(v1));
    try testing.expectEqual(@as(i32, 1), try offeredIncompatibleCount(v2));

    // Decided again, still incompatible: not counted again.
    fx.judged(fx.dp_b);
    try testing.expectEqual(@as(i32, 1), try offeredIncompatibleCount(v2));

    // Its writer's QoS changed, compatible and then not: counted again.
    var short = DDS.DataWriterQos{};
    try testing.expectEqual(DDS.RETCODE_OK, v2.vtable.get_qos(v2.ptr, &short));
    defer short.deinit(testing.allocator);
    short.deadline.period = .{ .sec = 1, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, v2.vtable.set_qos(v2.ptr, &short));
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 1), publicationsMatched(v2));
    short.deadline.period = .{ .sec = 2, .nanosec = 0 };
    try testing.expectEqual(DDS.RETCODE_OK, v2.vtable.set_qos(v2.ptr, &short));
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 2), try offeredIncompatibleCount(v2));
    try testing.expectEqual(@as(i32, 0), try offeredIncompatibleCount(v1));
}

/// A writer on `dp_b`'s `topic` offering `representation`, with `qos`
/// otherwise.
fn writerOf(fx: Fixture, topic: DDS.Topic, representation: i16, qos: DDS.DataWriterQos) DDS.DataWriter {
    var repr = [_]i16{representation};
    var wq = qos;
    if (comptime @hasField(DDS.DataWriterQos, "data_representation")) {
        wq.data_representation.value = .{ ._maximum = 1, ._length = 1, ._buffer = &repr, ._release = false };
    }
    const dw = fx.dp_b.create_publisher(.{}, null, 0).create_datawriter(topic, wq, null, 0);
    fx.mr.settle();
    return dw;
}

test "a Topic created again counts what its predecessor counted, once found inconsistent with it" {
    if (!typeLookupBuilt()) return error.SkipZigTest;
    var fx = try Fixture.initJudged(testing.allocator);
    defer fx.deinit();
    const one = try metadata(1);
    defer one.deinit(testing.allocator);
    const two = try metadata(2);
    defer two.deinit(testing.allocator);
    try zzdds.registerTypeMetadata(fx.dp_a, "TypeA", one.type_information, one.type_objects);
    _ = fx.endpointsOfType("TypeA");
    const first = fx.dp_b.create_topic(TOPIC, "TypeB", .{}, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 2), statusOf(first).total_count);
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp_b.vtable.delete_topic(fx.dp_b.ptr, first));

    // Of their type name, with no type information of its own: consistent.
    const again = fx.dp_b.create_topic(TOPIC, "TypeA", .{}, null, 0);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 0), statusOf(again).total_count);
    // Its type registered, compared with theirs, isn't assignable.
    Judge.answer_b = .not_assignable;
    try zzdds.registerTypeMetadata(fx.dp_b, "TypeA", two.type_information, two.type_objects);
    fx.mr.settle();
    try testing.expectEqual(@as(i32, 2), statusOf(again).total_count);
}

/// Metadata whose minimal identifier is the `n`th test hash.
fn metadata(n: u8) !zzdds.xtypes.metadata.TestMetadata {
    const md = zzdds.xtypes.metadata;
    const wire = zzdds.xtypes.wire;
    return md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, n), .object = "minimal" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, n), .object = "complete" }});
}

const BEndpoints = struct { topic: DDS.Topic, dw: DDS.DataWriter, dr: DDS.DataReader };

fn offeredIncompatibleCount(dw: DDS.DataWriter) !i32 {
    var st: DDS.OfferedIncompatibleQosStatus = .{};
    defer st.policies.deinit(testing.allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_offered_incompatible_qos_status(dw.ptr, &st));
    return st.total_count;
}

fn requestedIncompatibleCount(dr: DDS.DataReader) !i32 {
    var st: DDS.RequestedIncompatibleQosStatus = .{};
    defer st.policies.deinit(testing.allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_requested_incompatible_qos_status(dr.ptr, &st));
    return st.total_count;
}

/// A remote reader on TOPIC, discovered by `p`.
fn fireRemoteReader(p: *zzdds.dcps.DomainParticipantImpl, n: u8, type_name: []const u8, type_information: []const u8, policy: ?zzdds.discovery.TypeConsistency) void {
    const iface = zzdds.discovery;
    const pfx = zzdds.rtps.GuidPrefix{ .bytes = .{ 0xCC, 0xDD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } };
    // As a reader of the default representation announces.
    var repr = [_]i16{ 2, 0 };
    var q = iface.DiscoveredReaderData{
        .reliability = .{ .kind = 1, .max_blocking_time = .{} }, // best effort
        .dataRepresentation = .{ ._maximum = 2, ._length = 2, ._buffer = &repr, ._release = false },
    };
    const data = iface.ReaderData{
        .guid = .{ .prefix = pfx, .entity_id = .{ .entity_key = .{ 0, n, 4 }, .entity_kind = 0x07 } },
        .participant_guid = .{ .prefix = pfx, .entity_id = zzdds.rtps.EntityIds.participant },
        .topic_name = TOPIC,
        .type_name = type_name,
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .type_object = type_information,
        .type_consistency = policy,
    };
    p.disc_callbacks.on_reader_discovered(p.disc_callbacks.ctx, &data);
}

fn publicationsMatched(dw: DDS.DataWriter) i32 {
    var pm: DDS.PublicationMatchedStatus = .{};
    std.debug.assert(dw.vtable.get_publication_matched_status(dw.ptr, &pm) == DDS.RETCODE_OK);
    return pm.current_count;
}

fn subscriptionsMatched(dr: DDS.DataReader) i32 {
    var sm: DDS.SubscriptionMatchedStatus = .{};
    std.debug.assert(dr.vtable.get_subscription_matched_status(dr.ptr, &sm) == DDS.RETCODE_OK);
    return sm.current_count;
}
