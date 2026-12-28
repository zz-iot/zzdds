//! Built-in topic data (DDS 1.4 §2.2.5) of discovered endpoints and topics,
//! from their discovery data, with the members DDS-XTypes 1.3 Annex D adds.
//!
//! Each value borrows from what it is made of: serialize it as it is, or
//! `clone` it to keep it. A policy an endpoint didn't announce is left at
//! its default, which is the value of an unset policy in a local QoS.

const std = @import("std");
const DDS = @import("zzdds_generated").DDS;
const zidl_cdr = @import("zidl_cdr");
const disc = @import("../discovery/interface.zig");
const time_mod = @import("../util/time.zig");
const writer_mod = @import("writer.zig");

const wire = disc.wire;

/// NUL-terminated copies of an endpoint's PARTITION names, which a built-in
/// value's `partition` borrows.
pub const Partition = struct {
    names: std.ArrayListUnmanaged([*:0]const u8) = .empty,

    pub fn init(alloc: std.mem.Allocator, names: []const []const u8) !Partition {
        var self: Partition = .{};
        errdefer self.deinit(alloc);
        try self.names.ensureTotalCapacity(alloc, names.len);
        for (names) |name| self.names.appendAssumeCapacity((try alloc.dupeSentinel(u8, name, 0)).ptr);
        return self;
    }

    pub fn deinit(self: *Partition, alloc: std.mem.Allocator) void {
        for (self.names.items) |n| alloc.free(std.mem.span(n));
        self.names.deinit(alloc);
    }

    fn policy(self: *const Partition) DDS.PartitionQosPolicy {
        return .{ .name = borrowed(DDS.StringSeq, self.names.items) };
    }
};

/// Whether the built-in values carry `type_information` (with XTypes).
const has_type_information = @hasField(DDS.PublicationBuiltinTopicData, "type_information");

/// The TypeInformation a built-in value's `type_information` borrows: what
/// an endpoint announced in PID_TYPE_INFORMATION, or a local type's,
/// decoded. Absent when there is none or it doesn't decode.
pub const TypeInformation = if (has_type_information) struct {
    value: ?DDS.XTypes.TypeInformation = null,

    /// `bytes` as announced and registered: XCDR2 little-endian without an
    /// encapsulation header (see xtypes/metadata.zig).
    pub fn init(alloc: std.mem.Allocator, bytes: []const u8) TypeInformation {
        if (bytes.len == 0) return .{};
        const framed = alloc.alloc(u8, bytes.len + 4) catch return .{};
        defer alloc.free(framed);
        framed[0..4].* = .{ 0x00, 0x07, 0x00, 0x00 };
        @memcpy(framed[4..], bytes);
        var r = zidl_cdr.CdrReader.init(framed) catch return .{};
        var v: DDS.XTypes.TypeInformation = .{};
        // Frees what it read when it fails.
        DDS.XTypes.TypeInformation.deserializeInto(&v, &r, alloc) catch return .{};
        return .{ .value = v };
    }

    pub fn deinit(self: *TypeInformation, alloc: std.mem.Allocator) void {
        if (self.value) |*v| v.deinit(alloc);
        self.* = .{};
    }
} else struct {
    pub fn init(_: std.mem.Allocator, _: []const u8) @This() {
        return .{};
    }
    pub fn deinit(_: *@This(), _: std.mem.Allocator) void {}
};

/// DCPSPublication's value for a writer.
pub fn publication(w: *const disc.WriterData, partition: *const Partition, type_information: *const TypeInformation) DDS.PublicationBuiltinTopicData {
    const q = w.qos;
    var v: DDS.PublicationBuiltinTopicData = .{
        .key = writer_mod.guidToBuiltinKey(w.guid),
        .participant_key = writer_mod.guidToBuiltinKey(w.participant_guid),
        .topic_name = w.topic_name,
        .type_name = w.type_name,
        .durability = durability(q.durabilityKind),
        .durability_service = durabilityService(q.durabilityService),
        .deadline = .{ .period = duration(q.deadline) },
        .latency_budget = .{ .duration = duration(q.latencyBudget) },
        .liveliness = liveliness(q.liveliness),
        .reliability = reliability(q.reliability),
        .lifespan = .{ .duration = duration(q.lifespan) },
        .user_data = .{ .value = octets(@FieldType(DDS.UserDataQosPolicy, "value"), q.userData) },
        .ownership = ownership(q.ownershipKind),
        .ownership_strength = .{ .value = q.ownershipStrength orelse 0 },
        .destination_order = destinationOrder(q.destinationOrder),
        .presentation = presentation(q.presentation),
        .partition = partition.policy(),
        .topic_data = .{ .value = octets(@FieldType(DDS.TopicDataQosPolicy, "value"), q.topicData) },
        .group_data = .{ .value = octets(@FieldType(DDS.GroupDataQosPolicy, "value"), q.groupData) },
    };
    if (comptime @hasField(DDS.PublicationBuiltinTopicData, "representation")) v.representation = representation(q.dataRepresentation);
    if (comptime has_type_information) v.type_information = type_information.value;
    return v;
}

/// DCPSSubscription's value for a reader.
pub fn subscription(r: *const disc.ReaderData, partition: *const Partition, type_information: *const TypeInformation) DDS.SubscriptionBuiltinTopicData {
    const q = r.qos;
    var v: DDS.SubscriptionBuiltinTopicData = .{
        .key = writer_mod.guidToBuiltinKey(r.guid),
        .participant_key = writer_mod.guidToBuiltinKey(r.participant_guid),
        .topic_name = r.topic_name,
        .type_name = r.type_name,
        .durability = durability(q.durabilityKind),
        .deadline = .{ .period = duration(q.deadline) },
        .latency_budget = .{ .duration = duration(q.latencyBudget) },
        .liveliness = liveliness(q.liveliness),
        .reliability = reliability(q.reliability),
        .ownership = ownership(q.ownershipKind),
        .destination_order = destinationOrder(q.destinationOrder orelse 0),
        .user_data = .{ .value = octets(@FieldType(DDS.UserDataQosPolicy, "value"), q.userData) },
        .time_based_filter = .{ .minimum_separation = duration(q.timeBasedFilter) },
        .presentation = presentation(q.presentation),
        .partition = partition.policy(),
        .topic_data = .{ .value = octets(@FieldType(DDS.TopicDataQosPolicy, "value"), q.topicData) },
        .group_data = .{ .value = octets(@FieldType(DDS.GroupDataQosPolicy, "value"), q.groupData) },
    };
    if (comptime @hasField(DDS.SubscriptionBuiltinTopicData, "representation")) {
        v.representation = representation(q.dataRepresentation);
        // The policy the reader is judged by: as it announced it, else as
        // its absence is read (`TypeConsistency.ofAbsent`).
        const tc = r.type_consistency orelse disc.TypeConsistency.ofAbsent(r.type_object.len > 0);
        v.type_consistency = typeConsistency(tc);
    }
    if (comptime has_type_information) v.type_information = type_information.value;
    return v;
}

/// DCPSTopic's value for a topic first discovered through `w`, a writer of
/// it: the topic's QoS as the writer's.
pub fn topicOfWriter(w: *const disc.WriterData, type_information: *const TypeInformation) DDS.TopicBuiltinTopicData {
    const q = w.qos;
    var v: DDS.TopicBuiltinTopicData = .{
        .key = topicKey(w.topic_name),
        .name = w.topic_name,
        .type_name = w.type_name,
        .durability = durability(q.durabilityKind),
        .durability_service = durabilityService(q.durabilityService),
        .deadline = .{ .period = duration(q.deadline) },
        .latency_budget = .{ .duration = duration(q.latencyBudget) },
        .liveliness = liveliness(q.liveliness),
        .reliability = reliability(q.reliability),
        .lifespan = .{ .duration = duration(q.lifespan) },
        .destination_order = destinationOrder(q.destinationOrder),
        .history = history(q.history),
        .ownership = ownership(q.ownershipKind),
        .topic_data = .{ .value = octets(@FieldType(DDS.TopicDataQosPolicy, "value"), q.topicData) },
    };
    if (comptime @hasField(DDS.TopicBuiltinTopicData, "representation")) v.representation = representation(q.dataRepresentation);
    if (comptime has_type_information) v.type_information = type_information.value;
    return v;
}

/// DCPSTopic's value for a topic first discovered through `r`, a reader of it.
pub fn topicOfReader(r: *const disc.ReaderData, type_information: *const TypeInformation) DDS.TopicBuiltinTopicData {
    const q = r.qos;
    var v: DDS.TopicBuiltinTopicData = .{
        .key = topicKey(r.topic_name),
        .name = r.topic_name,
        .type_name = r.type_name,
        .durability = durability(q.durabilityKind),
        .deadline = .{ .period = duration(q.deadline) },
        .latency_budget = .{ .duration = duration(q.latencyBudget) },
        .liveliness = liveliness(q.liveliness),
        .reliability = reliability(q.reliability),
        .destination_order = destinationOrder(q.destinationOrder orelse 0),
        .ownership = ownership(q.ownershipKind),
        .topic_data = .{ .value = octets(@FieldType(DDS.TopicDataQosPolicy, "value"), q.topicData) },
    };
    if (comptime @hasField(DDS.TopicBuiltinTopicData, "representation")) v.representation = representation(q.dataRepresentation);
    if (comptime has_type_information) v.type_information = type_information.value;
    return v;
}

/// DCPSTopic's value for a local Topic.
pub fn topicOfQos(name: []const u8, type_name: []const u8, qos: *const DDS.TopicQos, type_information: *const TypeInformation) DDS.TopicBuiltinTopicData {
    var v: DDS.TopicBuiltinTopicData = .{
        .key = topicKey(name),
        .name = name,
        .type_name = type_name,
        .durability = qos.durability,
        .durability_service = qos.durability_service,
        .deadline = qos.deadline,
        .latency_budget = qos.latency_budget,
        .liveliness = qos.liveliness,
        .reliability = qos.reliability,
        .transport_priority = qos.transport_priority,
        .lifespan = qos.lifespan,
        .destination_order = qos.destination_order,
        .history = qos.history,
        .resource_limits = qos.resource_limits,
        .ownership = qos.ownership,
        .topic_data = qos.topic_data,
    };
    if (comptime @hasField(DDS.TopicBuiltinTopicData, "representation")) v.representation = qos.data_representation;
    if (comptime has_type_information) v.type_information = type_information.value;
    return v;
}

/// Deterministic BuiltinTopicKey_t derived from the topic name.
/// Three independent FNV-1a passes with different initial values.
pub fn topicKey(topic_name: []const u8) DDS.BuiltinTopicKey_t {
    const ivs = [3]u32{ 0xd95c1265, 0x811c9dc5, 0x40503259 };
    var vals: [3]i32 = undefined;
    for (&vals, ivs) |*v, iv| {
        var h: u32 = iv;
        for (topic_name) |b| {
            h ^= b;
            h *%= 16777619;
        }
        v.* = @bitCast(h);
    }
    return .{ .value = vals };
}

// ── Wire → DDS policies ─────────────────────────────────────────────────────

/// A wire kind as `E`, or `fallback` when it names no kind of `E`. The
/// generated enums are non-exhaustive, so any value converts: only a named
/// one is taken.
fn kindOf(comptime E: type, value: anytype, fallback: E) E {
    const info = @typeInfo(E).@"enum";
    inline for (info.field_names, info.field_values) |name, v| {
        if (v == value) return @field(E, name);
    }
    return fallback;
}

fn duration(d: ?wire.Duration_t) DDS.Duration_t {
    const w = d orelse return .{};
    const dd = (time_mod.RtpsDuration{ .seconds = w.seconds, .fraction = w.fraction }).toDuration();
    return .{ .sec = dd.sec, .nanosec = dd.nanosec };
}

fn durability(kind: u32) DDS.DurabilityQosPolicy {
    return .{ .kind = kindOf(DDS.DurabilityQosPolicyKind, kind, .VOLATILE_DURABILITY_QOS) };
}

fn durabilityService(ds: ?wire.DurabilityServiceWire) DDS.DurabilityServiceQosPolicy {
    const w = ds orelse return .{};
    return .{
        .service_cleanup_delay = duration(w.service_cleanup_delay),
        .history_kind = kindOf(DDS.HistoryQosPolicyKind, w.history_kind, .KEEP_LAST_HISTORY_QOS),
        .history_depth = w.history_depth,
        .max_samples = w.max_samples,
        .max_instances = w.max_instances,
        .max_samples_per_instance = w.max_samples_per_instance,
    };
}

fn liveliness(l: ?wire.LivelinessWire) DDS.LivelinessQosPolicy {
    const w = l orelse return .{};
    return .{
        .kind = kindOf(DDS.LivelinessQosPolicyKind, w.kind, .AUTOMATIC_LIVELINESS_QOS),
        .lease_duration = duration(w.lease_duration),
    };
}

/// RELIABILITY, whose wire kind is 1-based (RTPS 2.5 §9.3.2.1): 2 is RELIABLE.
fn reliability(r: wire.ReliabilityWire) DDS.ReliabilityQosPolicy {
    return .{
        .kind = if (r.kind >= 2) .RELIABLE_RELIABILITY_QOS else .BEST_EFFORT_RELIABILITY_QOS,
        .max_blocking_time = duration(r.max_blocking_time),
    };
}

fn ownership(kind: u32) DDS.OwnershipQosPolicy {
    return .{ .kind = kindOf(DDS.OwnershipQosPolicyKind, kind, .SHARED_OWNERSHIP_QOS) };
}

fn destinationOrder(kind: u32) DDS.DestinationOrderQosPolicy {
    return .{ .kind = kindOf(DDS.DestinationOrderQosPolicyKind, kind, .BY_RECEPTION_TIMESTAMP_DESTINATIONORDER_QOS) };
}

fn history(h: wire.HistoryWire) DDS.HistoryQosPolicy {
    return .{ .kind = kindOf(DDS.HistoryQosPolicyKind, h.kind, .KEEP_LAST_HISTORY_QOS), .depth = h.depth };
}

fn presentation(p: ?wire.PresentationWire) DDS.PresentationQosPolicy {
    const w = p orelse return .{};
    return .{
        .access_scope = kindOf(DDS.PresentationQosPolicyAccessScopeKind, w.access_scope, .INSTANCE_PRESENTATION_QOS),
        .coherent_access = w.coherent_access,
        .ordered_access = w.ordered_access,
    };
}

fn representation(ids: anytype) DDS.DataRepresentationQosPolicy {
    const items: []const i16 = if (ids._buffer) |b| b[0..ids._length] else &.{};
    return .{ .value = borrowed(DDS.DataRepresentationIdSeq, items) };
}

fn typeConsistency(tc: disc.TypeConsistency) @FieldType(DDS.SubscriptionBuiltinTopicData, "type_consistency") {
    return .{
        .kind = if (tc.allow_type_coercion) .ALLOW_TYPE_COERCION else .DISALLOW_TYPE_COERCION,
        .ignore_sequence_bounds = tc.ignore_sequence_bounds,
        .ignore_string_bounds = tc.ignore_string_bounds,
        .ignore_member_names = tc.ignore_member_names,
        .prevent_type_widening = tc.prevent_type_widening,
        .force_type_validation = tc.force_type_validation,
    };
}

/// USER_DATA, TOPIC_DATA or GROUP_DATA bytes; empty when absent.
fn octets(comptime Seq: type, seq: anytype) Seq {
    const s = seq orelse return .{};
    const items: []const u8 = if (s._buffer) |b| b[0..s._length] else &.{};
    return borrowed(Seq, items);
}

/// A sequence of `Seq` lending `items`: not released with it.
fn borrowed(comptime Seq: type, items: anytype) Seq {
    if (items.len == 0) return .{};
    return .{
        ._maximum = @intCast(items.len),
        ._length = @intCast(items.len),
        ._buffer = @constCast(items.ptr),
        ._release = false,
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const guid_mod = @import("../rtps/guid.zig");

fn testGuid(kind: u8) disc.Guid {
    return .{
        .prefix = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = kind },
    };
}

fn testReader(q: *const disc.DiscoveredReaderData) disc.ReaderData {
    const guid = testGuid(0x07);
    return .{
        .guid = guid,
        .participant_guid = .{ .prefix = guid.prefix, .entity_id = guid_mod.EntityIds.participant },
        .topic_name = "T",
        .type_name = "Y",
        .qos = q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
    };
}

test "a policy an endpoint didn't announce is left unset, and a kind it names no kind of is the default" {
    const q = disc.DiscoveredWriterData{
        .reliability = .{ .kind = 1, .max_blocking_time = .{} },
        .durabilityKind = 9,
        .ownershipKind = 7,
        .destinationOrder = 5,
        .history = .{ .kind = 4, .depth = 3 },
        .liveliness = .{ .kind = 6, .lease_duration = .{ .seconds = 1, .fraction = 0x8000_0000 } },
        .presentation = .{ .access_scope = 8, .coherent_access = true, .ordered_access = false },
    };
    const guid = testGuid(0x03);
    const w = disc.WriterData{
        .guid = guid,
        .participant_guid = .{ .prefix = guid.prefix, .entity_id = guid_mod.EntityIds.participant },
        .topic_name = "T",
        .type_name = "Y",
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
    };
    const none: Partition = .{};
    const v = publication(&w, &none, &.{});
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.BEST_EFFORT_RELIABILITY_QOS, v.reliability.kind);
    try testing.expectEqual(DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS, v.durability.kind);
    try testing.expectEqual(DDS.OwnershipQosPolicyKind.SHARED_OWNERSHIP_QOS, v.ownership.kind);
    try testing.expectEqual(DDS.DestinationOrderQosPolicyKind.BY_RECEPTION_TIMESTAMP_DESTINATIONORDER_QOS, v.destination_order.kind);
    try testing.expectEqual(DDS.LivelinessQosPolicyKind.AUTOMATIC_LIVELINESS_QOS, v.liveliness.kind);
    try testing.expectEqual(DDS.Duration_t{ .sec = 1, .nanosec = 500_000_000 }, v.liveliness.lease_duration);
    try testing.expectEqual(DDS.PresentationQosPolicyAccessScopeKind.INSTANCE_PRESENTATION_QOS, v.presentation.access_scope);
    try testing.expect(v.presentation.coherent_access and !v.presentation.ordered_access);
    try testing.expectEqual(DDS.DeadlineQosPolicy{}, v.deadline);
    try testing.expectEqual(DDS.DurabilityServiceQosPolicy{}, v.durability_service);
    try testing.expectEqual(@as(i32, 0), v.ownership_strength.value);
    try testing.expectEqual(@as(u32, 0), v.partition.name._length);
    try testing.expectEqual(@as(u32, 0), v.user_data.value._length);

    const t = topicOfWriter(&w, &.{});
    try testing.expectEqual(DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS, t.history.kind);
    try testing.expectEqual(@as(i32, 3), t.history.depth);
    try testing.expectEqual(topicKey("T"), t.key);
}

test "a reader's TYPE_CONSISTENCY is as it announced it, else as its absence is read" {
    if (comptime !@hasField(DDS.SubscriptionBuiltinTopicData, "type_consistency")) return error.SkipZigTest;
    const q = disc.DiscoveredReaderData{ .reliability = .{ .kind = 2, .max_blocking_time = .{} } };
    var r = testReader(&q);
    const none: Partition = .{};

    // Without TypeInformation, DISALLOW_TYPE_COERCION.
    var v = subscription(&r, &none, &.{});
    try testing.expectEqual(DDS.TypeConsistencyKind.DISALLOW_TYPE_COERCION, v.type_consistency.kind);
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, v.reliability.kind);

    // With it, 1.3's defaults.
    r.type_object = &.{0};
    v = subscription(&r, &none, &.{});
    try testing.expectEqual(DDS.TypeConsistencyKind.ALLOW_TYPE_COERCION, v.type_consistency.kind);
    try testing.expect(v.type_consistency.ignore_sequence_bounds and v.type_consistency.ignore_string_bounds);

    r.type_consistency = .{ .allow_type_coercion = false, .force_type_validation = true };
    v = subscription(&r, &none, &.{});
    try testing.expectEqual(DDS.TypeConsistencyKind.DISALLOW_TYPE_COERCION, v.type_consistency.kind);
    try testing.expect(v.type_consistency.force_type_validation);
}

test "a value lends its partition names, and a clone keeps them" {
    const alloc = testing.allocator;
    const q = disc.DiscoveredReaderData{ .reliability = .{ .kind = 1, .max_blocking_time = .{} } };
    var r = testReader(&q);
    r.partition_names = &.{ "a", "bc" };
    var partition = try Partition.init(alloc, r.partition_names);
    const v = subscription(&r, &partition, &.{});
    var kept = try v.clone(alloc);
    defer kept.deinit(alloc);
    partition.deinit(alloc);
    try testing.expectEqual(@as(u32, 2), kept.partition.name._length);
    try testing.expectEqualStrings("a", std.mem.span(kept.partition.name._buffer.?[0]));
    try testing.expectEqualStrings("bc", std.mem.span(kept.partition.name._buffer.?[1]));
    try testing.expectEqualStrings("T", kept.topic_name);
}

test "a value lends the TypeInformation its endpoint announced, and a clone keeps it" {
    if (comptime !has_type_information) return error.SkipZigTest;
    const alloc = testing.allocator;
    const xtypes = @import("../xtypes/root.zig");
    const minimal = xtypes.metadata.testHash(0xF1, 1);
    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = minimal, .object = "topic" },
        .{ .key = xtypes.metadata.testHash(0xF1, 2), .object = "member type" },
    }, &.{.{ .key = xtypes.metadata.testHash(0xF2, 1), .object = "complete" }});
    defer md.deinit(alloc);

    const q = disc.DiscoveredWriterData{ .reliability = .{ .kind = 1, .max_blocking_time = .{} } };
    const guid = testGuid(0x05);
    const w = disc.WriterData{
        .guid = guid,
        .participant_guid = .{ .prefix = guid.prefix, .entity_id = guid_mod.EntityIds.participant },
        .topic_name = "T",
        .type_name = "Y",
        .qos = &q,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .type_object = md.type_information,
    };
    const none: Partition = .{};
    var info = TypeInformation.init(alloc, w.type_object);
    const v = publication(&w, &none, &info);
    var kept = try v.clone(alloc);
    defer kept.deinit(alloc);
    info.deinit(alloc);

    const ti = kept.type_information orelse return error.TestExpectedEqual;
    const id = ti.minimal.typeid_with_size.type_id;
    try testing.expectEqual(@as(u8, 0xF1), id._d);
    try testing.expectEqualSlices(u8, minimal.hash[1..], &id._u.equivalence_hash);
    // Its TypeObject's serialized size: the object and its length.
    try testing.expectEqual(@as(u32, 4 + "topic".len), ti.minimal.typeid_with_size.typeobject_serialized_size);
    try testing.expectEqual(@as(i32, 1), ti.minimal.dependent_typeid_count);
    try testing.expectEqual(@as(u32, 1), ti.minimal.dependent_typeids._length);
    try testing.expectEqual(@as(u8, 0xF2), ti.complete.typeid_with_size.type_id._d);

    // None announced, or bytes that don't decode: absent.
    var empty = TypeInformation.init(alloc, &.{});
    defer empty.deinit(alloc);
    try testing.expect(empty.value == null);
    var bad = TypeInformation.init(alloc, md.type_information[0 .. md.type_information.len / 2]);
    defer bad.deinit(alloc);
    try testing.expect(bad.value == null);
    try testing.expect(publication(&w, &none, &bad).type_information == null);
}

