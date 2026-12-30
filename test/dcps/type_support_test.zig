//! Tests for TypeSupport registration and the key hashes its processor
//! derives.
//!
//! The central scenario is Ownership_4: two writers each publish a
//! different keyed instance.  Without TypeSupport the per-instance key
//! hash is absent, all samples collapse to InstanceHandle NIL, and
//! exclusive ownership blocks the weaker writer globally.  With
//! TypeSupport the reader's participant derives distinct key hashes from
//! the CDR payloads and correctly applies ownership per-instance.

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const testing = std.testing;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const DataWriterImpl = zzdds.dcps.DataWriterImpl;
const DataReaderImpl = zzdds.dcps.DataReaderImpl;
const nil = zzdds.dcps;
const noop_security = zzdds.noop_security.noop_security_plugins;
const RtpsTimestamp = zzdds.util.time.RtpsTimestamp;
const history_mod = zzdds.rtps.history;

// Minimal CDR-LE payloads: 4-byte encapsulation header + 1 discriminator byte.
const PAYLOAD_A = [_]u8{ 0x00, 0x01, 0x00, 0x03, 0xAA, 0x00, 0x00, 0x00 };
const PAYLOAD_B = [_]u8{ 0x00, 0x01, 0x00, 0x03, 0xBB, 0x00, 0x00, 0x00 };

fn writeNilKey(dw: *DataWriterImpl, payload: []const u8) !void {
    _ = try dw.writeRaw(
        .alive,
        RtpsTimestamp.now(),
        std.mem.zeroes([16]u8),
        payload,
    );
}

fn writeNilKeyKind(dw: *DataWriterImpl, kind: history_mod.ChangeKind, payload: []const u8) !void {
    _ = try dw.writeRaw(
        kind,
        RtpsTimestamp.now(),
        std.mem.zeroes([16]u8),
        payload,
    );
}

fn pendingCount(dr: *DataReaderImpl) usize {
    dr.mu.lock();
    defer dr.mu.unlock();
    return dr.pending.items.len;
}

/// TypeSupport that uses payload byte [4] as the entire key discriminator.
fn testProcess(_: *anyopaque, payload: []const u8, _: bool) anyerror![16]u8 {
    var h = std.mem.zeroes([16]u8);
    if (payload.len > 4) h[0] = payload[4];
    return h;
}

/// TypeSupport that always returns the same hash regardless of payload.
fn constProcess(_: *anyopaque, _: []const u8, _: bool) anyerror![16]u8 {
    var h = std.mem.zeroes([16]u8);
    h[0] = 0xAA;
    return h;
}

const ProcessFn = *const fn (*anyopaque, []const u8, bool) anyerror![16]u8;

/// One context for every registration, so that a repeat is identical.
var no_ctx: u8 = 0;

fn register(dp: DDS.DomainParticipant, name: []const u8, process: ProcessFn, has_key: bool) bool {
    const impl: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    return impl.registerTypeSupport(name, .{ .ctx = &no_ctx, .process = process, .has_key = has_key });
}

/// TSType's registration, made on the chosen participants before their
/// topics exist.
const Registration = struct {
    process: ?ProcessFn = null,
    has_key: bool = true,
    a: bool = false,
    b: bool = false,
    r: bool = false,

    fn on(self: Registration, dp: DDS.DomainParticipant, chosen: bool) !void {
        if (!chosen) return;
        if (!register(dp, "TSType", self.process.?, self.has_key)) return error.RegistrationFailed;
    }
};

// ── Shared fixture ────────────────────────────────────────────────────────────

const MemoryTransport = zzdds.intraprocess.MemoryTransport;
const DirectDiscovery = zzdds.intraprocess.DirectDiscovery;

const Fixture = struct {
    alloc: std.mem.Allocator,
    mr: *ManualRuntime,
    delivery: IntraProcessDelivery,

    t_a: *MemoryTransport,
    d_a: *DirectDiscovery,
    factory_a: *DomainParticipantFactoryImpl,
    dp_a: DDS.DomainParticipant,
    pub_a: DDS.Publisher,
    topic_a: DDS.Topic,

    t_b: *MemoryTransport,
    d_b: *DirectDiscovery,
    factory_b: *DomainParticipantFactoryImpl,
    dp_b: DDS.DomainParticipant,
    pub_b: DDS.Publisher,
    topic_b: DDS.Topic,

    t_r: *MemoryTransport,
    d_r: *DirectDiscovery,
    factory_r: *DomainParticipantFactoryImpl,
    dp_r: DDS.DomainParticipant,
    sub_r: DDS.Subscriber,
    topic_r: DDS.Topic,

    fn init(alloc: std.mem.Allocator) !Fixture {
        return initWith(alloc, .{});
    }

    fn initWith(alloc: std.mem.Allocator, reg: Registration) !Fixture {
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
        const factory_a = try DomainParticipantFactoryImpl.init(
            alloc,
            t_a.transport(),
            d_a.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        errdefer factory_a.deinit();
        const dp_a = factory_a.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const pub_a = dp_a.create_publisher(.{}, null, 0);
        try reg.on(dp_a, reg.a);
        const topic_a = dp_a.create_topic("TSTopic", "TSType", .{}, null, 0);

        const t_b = try delivery.newTransport();
        errdefer t_b.deinit();
        const d_b = try delivery.newDiscovery();
        errdefer d_b.deinit();
        const factory_b = try DomainParticipantFactoryImpl.init(
            alloc,
            t_b.transport(),
            d_b.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        errdefer factory_b.deinit();
        const dp_b = factory_b.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const pub_b = dp_b.create_publisher(.{}, null, 0);
        try reg.on(dp_b, reg.b);
        const topic_b = dp_b.create_topic("TSTopic", "TSType", .{}, null, 0);

        const t_r = try delivery.newTransport();
        errdefer t_r.deinit();
        const d_r = try delivery.newDiscovery();
        errdefer d_r.deinit();
        const factory_r = try DomainParticipantFactoryImpl.init(
            alloc,
            t_r.transport(),
            d_r.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        errdefer factory_r.deinit();
        const dp_r = factory_r.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const sub_r = dp_r.create_subscriber(.{}, null, 0);
        try reg.on(dp_r, reg.r);
        const topic_r = dp_r.create_topic("TSTopic", "TSType", .{}, null, 0);

        return .{
            .mr = mr,
            .alloc = alloc,
            .delivery = delivery,
            .t_a = t_a,
            .d_a = d_a,
            .factory_a = factory_a,
            .dp_a = dp_a,
            .pub_a = pub_a,
            .topic_a = topic_a,
            .t_b = t_b,
            .d_b = d_b,
            .factory_b = factory_b,
            .dp_b = dp_b,
            .pub_b = pub_b,
            .topic_b = topic_b,
            .t_r = t_r,
            .d_r = d_r,
            .factory_r = factory_r,
            .dp_r = dp_r,
            .sub_r = sub_r,
            .topic_r = topic_r,
        };
    }

    fn deinit(self: *Fixture) void {
        _ = self.factory_a.toDDSFactory().delete_participant(self.dp_a);
        _ = self.factory_b.toDDSFactory().delete_participant(self.dp_b);
        _ = self.factory_r.toDDSFactory().delete_participant(self.dp_r);
        self.mr.settle();
        self.factory_a.deinit();
        self.d_a.deinit();
        self.t_a.deinit();
        self.factory_b.deinit();
        self.d_b.deinit();
        self.t_b.deinit();
        self.factory_r.deinit();
        self.d_r.deinit();
        self.t_r.deinit();
        self.delivery.deinit();
        self.mr.deinit();
        std.heap.page_allocator.destroy(self.mr);
    }

    /// Delivers what was sent so far (a no-op on the default build).
    fn settle(self: *Fixture) void {
        self.mr.settle();
    }

    fn dpImpl(self: *const Fixture, dp: DDS.DomainParticipant) *DomainParticipantImpl {
        _ = self;
        return @ptrCast(@alignCast(dp.ptr));
    }

    fn makeWriterA(self: *Fixture, qos: DDS.DataWriterQos) *DataWriterImpl {
        const dw = self.pub_a.create_datawriter(self.topic_a, qos, null, 0);
        // Matching runs on the runtime too.
        self.mr.settle();
        return @ptrCast(@alignCast(dw.ptr));
    }

    fn makeWriterB(self: *Fixture, qos: DDS.DataWriterQos) *DataWriterImpl {
        const dw = self.pub_b.create_datawriter(self.topic_b, qos, null, 0);
        // Matching runs on the runtime too.
        self.mr.settle();
        return @ptrCast(@alignCast(dw.ptr));
    }

    fn makeReader(self: *Fixture, qos: DDS.DataReaderQos) *DataReaderImpl {
        const td = @as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(self.topic_r.ptr))).toTopicDescription();
        const dr = self.sub_r.create_datareader(td, qos, null, 0);
        // Matching runs on the runtime too.
        self.mr.settle();
        return @ptrCast(@alignCast(dr.ptr));
    }
};

fn exclusiveDwQos(strength: i32) DDS.DataWriterQos {
    var q = DDS.DataWriterQos{};
    q.ownership.kind = .EXCLUSIVE_OWNERSHIP_QOS;
    q.ownership_strength.value = strength;
    return q;
}

fn exclusiveDrQos() DDS.DataReaderQos {
    var q = DDS.DataReaderQos{};
    q.ownership.kind = .EXCLUSIVE_OWNERSHIP_QOS;
    return q;
}

fn keepAllDrQos() DDS.DataReaderQos {
    var q = DDS.DataReaderQos{};
    q.history.kind = .KEEP_ALL_HISTORY_QOS;
    return q;
}

// ── Tests ─────────────────────────────────────────────────────────────────────

test "TypeSupport: has_key decides the RTPS endpoint kinds" {
    const EntityKind = zzdds.rtps.guid.EntityKind;
    for ([_]bool{ false, true }) |has_key| {
        var fx = try Fixture.initWith(testing.allocator, .{ .process = testProcess, .has_key = has_key, .a = true, .r = true });
        defer fx.deinit();
        const writer = fx.makeWriterA(.{});
        const reader = fx.makeReader(.{});
        try testing.expectEqual(if (has_key) EntityKind.user_writer_with_key else EntityKind.user_writer_no_key, writer.guid.entity_id.entity_kind);
        try testing.expectEqual(if (has_key) EntityKind.user_reader_with_key else EntityKind.user_reader_no_key, reader.guid.entity_id.entity_kind);
    }
}

test "TypeSupport: registerTypeSupport stores a checked registration" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dp_impl = fx.dpImpl(fx.dp_r);
    try testing.expect(dp_impl.type_support_registry.get("Fresh") == null);

    try testing.expect(register(fx.dp_r, "Fresh", testProcess, true));
    try testing.expect(dp_impl.type_support_registry.get("Fresh").?.sample_processor != null);
    // An identical repeat changes nothing; a different registration is refused.
    try testing.expect(register(fx.dp_r, "Fresh", testProcess, true));
    try testing.expect(!register(fx.dp_r, "Fresh", constProcess, true));
    // So is one without a processor.
    try testing.expect(!dp_impl.registerTypeSupport("Unchecked", .{ .ctx = undefined }));
    try testing.expect(dp_impl.type_support_registry.get("Unchecked") == null);
}

const OwnedCtx = struct {
    freed: usize = 0,
    fn deinit(ctx: *anyopaque) void {
        const self: *OwnedCtx = @ptrCast(@alignCast(ctx));
        self.freed += 1;
    }
};

test "TypeSupport: a repeat that runs out of memory keeps the installed registration's ctx" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var fx = try Fixture.init(failing.allocator());
    defer fx.deinit();
    const dp_impl = fx.dpImpl(fx.dp_r);

    var owned: OwnedCtx = .{};
    const ts: zzdds.dcps.TypeSupport = .{ .ctx = &owned, .process = testProcess, .has_key = true, .deinit = OwnedCtx.deinit };
    try testing.expect(dp_impl.registerTypeSupport("Owned", ts));
    // Fail each allocation the repeat makes in turn: the adapter, then any
    // the install makes before finding the registration already there.
    var index: usize = 0;
    while (index < 8) : (index += 1) {
        failing.fail_index = failing.alloc_index + index;
        _ = dp_impl.registerTypeSupport("Owned", ts);
        failing.fail_index = std.math.maxInt(usize);
        try testing.expectEqual(@as(usize, 0), owned.freed);
    }
    try testing.expect(dp_impl.type_support_registry.get("Owned") != null);
}

test "TypeSupport: registration is refused once a topic of the type exists" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // The fixture made TSTopic, of TSType.
    try testing.expect(!register(fx.dp_r, "TSType", testProcess, true));
    try testing.expect(fx.dpImpl(fx.dp_r).type_support_registry.get("TSType") == null);
}

test "TypeSupport: without TypeSupport, nil-key instances collapse and EXCLUSIVE ownership is global" {
    // Control group: without TypeSupport, both writers write nil key_hash →
    // one instance → only the high-strength writer is delivered.
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dw_a = fx.makeWriterA(exclusiveDwQos(10));
    const dw_b = fx.makeWriterB(exclusiveDwQos(5));
    const dr = fx.makeReader(exclusiveDrQos());

    try writeNilKey(dw_a, &PAYLOAD_A);
    try writeNilKey(dw_b, &PAYLOAD_B);
    fx.settle();

    try testing.expectEqual(@as(usize, 1), pendingCount(dr));
    dr.mu.lock();
    const data = dr.pending.items[0].data;
    dr.mu.unlock();
    try testing.expectEqualSlices(u8, &PAYLOAD_A, data);
}

test "TypeSupport: with TypeSupport, EXCLUSIVE ownership is per-instance (Ownership_4 scenario)" {
    // Each writer publishes a different keyed instance (PAYLOAD_A vs PAYLOAD_B).
    // The writers send nil key_hash; the reader's TypeSupport derives distinct
    // hashes, so both instances are delivered despite EXCLUSIVE ownership.
    const alloc = testing.allocator;
    var fx = try Fixture.initWith(alloc, .{ .process = testProcess, .r = true });
    defer fx.deinit();

    const dw_a = fx.makeWriterA(exclusiveDwQos(10));
    const dw_b = fx.makeWriterB(exclusiveDwQos(5));
    const dr = fx.makeReader(exclusiveDrQos());

    try writeNilKey(dw_a, &PAYLOAD_A); // instance key 0xAA
    try writeNilKey(dw_b, &PAYLOAD_B); // instance key 0xBB — different instance
    fx.settle();

    try testing.expectEqual(@as(usize, 2), pendingCount(dr));
}

test "TypeSupport: the processor's hash replaces an inline key_hash" {
    // The processor always returns 0xAA. Writer A sends an explicit inline
    // key_hash 0xBB, writer B none. A checked reader trusts the payload, not
    // the inline hash: both are one instance, and EXCLUSIVE ownership
    // delivers only the stronger writer's sample.
    const alloc = testing.allocator;
    var fx = try Fixture.initWith(alloc, .{ .process = constProcess, .r = true });
    defer fx.deinit();

    const dw_a = fx.makeWriterA(exclusiveDwQos(10));
    const dw_b = fx.makeWriterB(exclusiveDwQos(5));
    const dr = fx.makeReader(exclusiveDrQos());

    var kh_bb = std.mem.zeroes([16]u8);
    kh_bb[0] = 0xBB;
    _ = try dw_a.writeRaw(.alive, RtpsTimestamp.now(), kh_bb, &PAYLOAD_A);
    try writeNilKey(dw_b, &PAYLOAD_B);
    fx.settle();

    try testing.expectEqual(@as(usize, 1), pendingCount(dr));
    dr.mu.lock();
    const data = dr.pending.items[0].data;
    dr.mu.unlock();
    try testing.expectEqualSlices(u8, &PAYLOAD_A, data);
}

test "TypeSupport: has_key writer sends inline PID_KEY_HASH for a zero-valued key" {
    // A keyed writer (TypeSupport.has_key = true) must put an inline
    // PID_KEY_HASH on every alive sample per RTPS §8.7.9 — including when the
    // hash is all-zeros (a zero-valued key). A reader without a registration
    // routes by that *present* hash: both samples land on one instance.
    const alloc = testing.allocator;
    // has_key must be registered on the *writer* participants, before the
    // writers are created, for pubCreateProtoWriter to mark them keyed.
    var fx = try Fixture.initWith(alloc, .{ .process = testProcess, .a = true, .b = true });
    defer fx.deinit();

    const dw_a = fx.makeWriterA(.{});
    const dw_b = fx.makeWriterB(.{});
    const dr = fx.makeReader(keepAllDrQos());

    try writeNilKey(dw_a, &PAYLOAD_A); // payload[4] = 0xAA — not consulted
    try writeNilKey(dw_b, &PAYLOAD_B); // payload[4] = 0xBB — not consulted
    fx.settle();

    // Both carry an inline all-zero key hash → same instance → both retained
    // (KEEP_ALL) under one instance handle.
    try testing.expectEqual(@as(usize, 2), pendingCount(dr));
    dr.mu.lock();
    const ih0 = dr.pending.items[0].info.instance_handle;
    const ih1 = dr.pending.items[1].info.instance_handle;
    dr.mu.unlock();
    try testing.expectEqual(ih0, ih1);
}

test "TypeSupport: a registered reader derives each sample's key hash from its payload" {
    // Same writers as above, but the reader is registered too: its processor
    // reads the key from the payload (0xAA / 0xBB) → two instances.
    const alloc = testing.allocator;
    var fx = try Fixture.initWith(alloc, .{ .process = testProcess, .a = true, .b = true, .r = true });
    defer fx.deinit();

    const dw_a = fx.makeWriterA(.{});
    const dw_b = fx.makeWriterB(.{});
    const dr = fx.makeReader(keepAllDrQos());

    try writeNilKey(dw_a, &PAYLOAD_A);
    try writeNilKey(dw_b, &PAYLOAD_B);
    fx.settle();

    try testing.expectEqual(@as(usize, 2), pendingCount(dr));
    dr.mu.lock();
    const ih0 = dr.pending.items[0].info.instance_handle;
    const ih1 = dr.pending.items[1].info.instance_handle;
    dr.mu.unlock();
    try testing.expect(ih0 != ih1);
}

/// Payload-independent hashes, one per kind of call -- the only thing this
/// proves is *which* decode the processor was asked for.
fn tagProcess(_: *anyopaque, _: []const u8, key_only: bool) anyerror![16]u8 {
    var h = std.mem.zeroes([16]u8);
    h[0] = if (key_only) 0xC0 else 0xA1;
    return h;
}

test "TypeSupport: the processor decodes ALIVE as a complete sample, DISPOSE/UNREGISTER as key-only" {
    // A DISPOSE/UNREGISTER payload is *key-only* (RTPS §8.7.9's K-flag
    // convention): feeding it to the complete-sample decoder misreads it.
    const alloc = testing.allocator;
    var fx = try Fixture.initWith(alloc, .{ .process = tagProcess, .r = true });
    defer fx.deinit();

    const dw_a = fx.makeWriterA(.{});
    const dr = fx.makeReader(keepAllDrQos());

    try writeNilKeyKind(dw_a, .alive, &PAYLOAD_A);
    try writeNilKeyKind(dw_a, .not_alive_disposed, &PAYLOAD_A);
    try writeNilKeyKind(dw_a, .not_alive_unregistered, &PAYLOAD_A);
    fx.settle();

    try testing.expectEqual(@as(usize, 3), pendingCount(dr));
    dr.mu.lock();
    const ih_alive = dr.pending.items[0].info.instance_handle;
    const ih_disposed = dr.pending.items[1].info.instance_handle;
    const ih_unregistered = dr.pending.items[2].info.instance_handle;
    dr.mu.unlock();

    try testing.expect(ih_alive != ih_disposed);
    try testing.expectEqual(ih_disposed, ih_unregistered);
}
