//! A participant with the broker enabled beside SPDP is admitted by a broker
//! over UDP loopback, from its metatraffic port, while ordinary discovery
//! runs on.

const std = @import("std");
const test_domain = @import("test_domain");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const ZZDDS = zzdds.ZZDDS;
const extensions = zzdds.c_abi.extensions;

const testing = std.testing;
const UdpTransport = zzdds.udp_transport.UdpTransport;
const TcpTransport = zzdds.tcp_transport.TcpTransport;
const SpdpSedpDiscovery = zzdds.combined_discovery.SpdpSedpDiscovery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const config_mod = zzdds.config;
const broker = zzdds.broker;
const schema = broker.wire.schema;
const ServerDriver = broker.bootstrap_driver.ServerDriver;
const Locator = zzdds.transport.Locator;
const ManualPoll = zzdds.runtime.testing.ManualPoll;
const noop_security = zzdds.noop_security.noop_security_plugins;
const nil = zzdds.dcps;
const TopicImpl = zzdds.dcps.TopicImpl;

const sec = std.time.ns_per_s;

/// A broker service's SPDP sample for `domain`.
fn serverSample(alloc: std.mem.Allocator, domain: u32) ![]u8 {
    return broker.service.sample(alloc, domain, "", .{ .bytes = @splat(0x5b) });
}

const Admitted = struct {
    count: std.atomic.Value(u32) = .init(0),
    confirmed: std.atomic.Value(u32) = .init(0),

    fn run(ctx: *anyopaque, _: broker.server_admission.Token) void {
        const self: *Admitted = @ptrCast(@alignCast(ctx));
        _ = self.count.fetchAdd(1, .release);
    }

    fn confirm(ctx: *anyopaque, _: broker.server_admission.Token) void {
        const self: *Admitted = @ptrCast(@alignCast(ctx));
        _ = self.confirmed.fetchAdd(1, .release);
    }

    fn wasConfirmed(self: *Admitted) bool {
        return self.confirmed.load(.acquire) != 0;
    }
};

test "a participant with the broker beside SPDP is admitted by the broker over UDP, confirms it, and does not discover it as a peer" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    const alloc = testing.allocator;
    const domain = test_domain.get();
    // Participants run on a runtime the test drives, over real sockets.
    // Declared first, so it outlives the transports and participants.
    var mp: ManualPoll = undefined;
    try mp.init(alloc);
    try zzdds.runtime.default_registry.global.install(&mp.runtime);
    defer {
        zzdds.runtime.default_registry.global.clear();
        mp.deinit();
    }
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 1, .ipv6_enabled = false }, domain, null);
    defer udp.deinit();
    const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), domain, 1_000);
    const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, .{});
    defer {
        factory.deinit();
        disc.deinit();
    }

    // The broker listens on another participant ID's port of this domain.
    const broker_port: u16 = @intCast(7400 + 250 * domain + 10 + 2 * 60);
    var address_buf: [32]u8 = undefined;
    const address_text = try std.fmt.bufPrint(&address_buf, "udp://127.0.0.1:{d}", .{broker_port});
    const addresses = [_]config_mod.BrokerAddress{try config_mod.BrokerAddress.parse(address_text)};
    var config = config_mod.Config{};
    config.discovery.broker.enabled = true;
    config.discovery.broker.addresses = &addresses;
    config.discovery.broker.bootstrap.attempt_timeout_ms = 1_000;
    config.discovery.broker.bootstrap.retry_min_delay_ms = 50;
    config.discovery.broker.bootstrap.retry_max_delay_ms = 200;
    const dp = factory.createParticipantWithConfig(domain, &.{}, null, 0, config);
    try testing.expect(dp.ptr != nil.NIL_PTR);
    defer _ = factory.toDDSFactory().delete_participant(dp);
    const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const client = p.broker_client orelse return error.NoBrokerClient;

    // The broker starts after the participant: its first requests go
    // unanswered, and a later attempt is admitted.
    const server_udp = try UdpTransport.init(alloc, .{ .participant_id = 60, .ipv6_enabled = false }, domain, null);
    defer server_udp.deinit();
    const rt = p.runtime.?;
    try server_udp.transport().attachBackend(rt.backend);
    const sample = try serverSample(alloc, domain);
    defer alloc.free(sample);
    var admitted: Admitted = .{};
    const server = try ServerDriver.create(alloc, server_udp.transport(), rt, .{
        .admission = serverAdmission(domain, sample),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, broker_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &admitted, .run = Admitted.run },
        .on_confirmed = .{ .ctx = &admitted, .run = Admitted.confirm },
    });
    defer server.destroy();
    try server.start();
    defer server.stop();

    try driveUntil(&mp, client, established);
    try testing.expectEqual(@as(u32, 1), admitted.count.load(.acquire));
    // Its VIEW_REQUEST on the session's CONTROL stream confirms ACCEPT.
    try driveUntil(&mp, &admitted, Admitted.wasConfirmed);

    // The broker's offer reached SPDP on the same port, as a service
    // introduction, not a participant. An ordinary announcement sent to
    // that port after it is processed after it: once SPDP has discovered
    // that peer, it has seen the offer, and discovered only the peer.
    const peer: zzdds.discovery.GuidPrefix = .{ .bytes = @splat(0x6c) };
    const peer_sample = try ordinarySample(alloc, domain, peer);
    defer alloc.free(peer_sample);
    var msg_buf: [1024]u8 = undefined;
    const msg = try broker.bootstrap_rtps.writeDirectedSpdp(&msg_buf, peer, p.guid.prefix, 1, &.{}, peer_sample);
    const metatraffic = Locator.udp4(.{ 127, 0, 0, 1 }, @intCast(7400 + 250 * domain + 10 + 2 * 1));
    try server_udp.transport().send(&metatraffic, msg);
    try driveUntil(&mp, Peer{ .p = p, .prefix = peer }, Peer.discovered);
    p.mu.lock();
    defer p.mu.unlock();
    try testing.expectEqual(@as(usize, 1), p.discovered_participants.count());
}

/// What the broker's store holds of the participant: its own record's
/// revision, and its writer's record, if any.
const Held = struct {
    server: *ServerDriver,
    identity: broker.origin_store.Identity,

    fn participantRevision(self: Held) ?u64 {
        const bytes = self.server.store.get(.{
            .participant_guid = self.identity.participant_guid,
            .incarnation = self.identity.incarnation,
            .kind = .participant,
            .entity_guid = self.identity.participant_guid,
        }) orelse return null;
        return (broker.origin_record.decode(bytes) catch return null).revision;
    }

    /// How many of its writers' records are of `change`.
    fn writers(self: Held, change: broker.origin_record.ChangeKind) usize {
        var n: usize = 0;
        var it = self.server.store.entries.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.kind != .writer or !std.mem.eql(u8, &e.key_ptr.participant_guid, &self.identity.participant_guid)) continue;
            const r = broker.origin_record.decode(e.value_ptr.bytes) catch continue;
            if (r.change == change) n += 1;
        }
        return n;
    }

    fn hasParticipant(self: Held) bool {
        return self.participantRevision() != null;
    }
    fn hasWriter(self: Held) bool {
        return self.writers(.upsert) == 1;
    }
    fn writerRemoved(self: Held) bool {
        return self.writers(.upsert) == 0 and self.writers(.remove) == 1;
    }
};

/// Drops what its transport sends that carries a broker Frame of
/// `operation`, while blocked.
const MarkerGate = struct {
    operation: broker.wire.Operation = .freshness_marker,
    blocked: std.atomic.Value(bool) = .init(false),
    dropped: std.atomic.Value(u32) = .init(0),

    fn drop(ctx: *anyopaque, _: *const Locator, data: []const u8, _: u64) bool {
        const self: *MarkerGate = @ptrCast(@alignCast(ctx));
        if (!self.blocked.load(.acquire) or !self.carries(data)) return false;
        _ = self.dropped.fetchAdd(1, .monotonic);
        return true;
    }

    /// A broker Frame's operation follows its magic, after the version.
    fn carries(self: *const MarkerGate, data: []const u8) bool {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, data, from, broker.wire.magic)) |at| : (from = at + 1) {
            if (at + 14 <= data.len and std.mem.readInt(u16, data[at + 12 ..][0..2], .little) == @backingInt(self.operation)) return true;
        }
        return false;
    }

    fn hasDropped(self: *MarkerGate) bool {
        return self.dropped.load(.monotonic) != 0;
    }
};

/// A participant with the broker enabled, on a ManualPoll runtime, and,
/// once `admit` starts it, the broker.
const OriginFixture = struct {
    mp: ManualPoll,
    udp: *UdpTransport,
    disc: *SpdpSedpDiscovery,
    factory: *DomainParticipantFactoryImpl,
    addresses: [1]config_mod.BrokerAddress,
    address_buf: [32]u8,
    dp: DDS.DomainParticipant,
    p: *DomainParticipantImpl,
    publisher: DDS.Publisher,
    topic: DDS.Topic,
    server_udp: *UdpTransport,
    sample: []u8,
    admitted: Admitted,
    server: *ServerDriver,
    server_view_modes: ?[]const u16,
    /// Between the broker and its socket, when markers are gated.
    gate: ?*MarkerGate,
    lossy: ?*zzdds.lossy_transport.LossyTransport = null,
    /// Between the participant and its socket, when its sends are gated.
    client_lossy: ?*zzdds.lossy_transport.LossyTransport,
    /// `silence` stopped the broker.
    server_stopped: bool,

    const Options = struct {
        /// What the broker sends passes this gate.
        gate: ?*MarkerGate = null,
        /// What the participant sends passes this gate.
        client_gate: ?*MarkerGate = null,
        /// Whether the factory enables the participant it creates.
        autoenable: bool = true,
        /// The view modes the broker serves; null for its default, all.
        server_view_modes: ?[]const u16 = null,
        /// Whether the participant uses the broker.
        broker: bool = true,
        /// Whether the broker is its only discovery: no SPDP peers, by the
        /// preset or by turning peer discovery off.
        broker_only: bool = false,
        peer_discovery: bool = true,
        /// The participant's lease, if not the default.
        lease_duration_ms: ?u32 = null,
        /// The broker view the participant requests.
        view: config_mod.BrokerViewPolicy = .all,
    };

    /// In place: the runtime must not move. Writers made before `admit` go
    /// in the participant's first inventory.
    fn init(self: *OriginFixture, options: Options) !void {
        const alloc = testing.allocator;
        const domain = test_domain.get();
        try self.mp.init(alloc);
        errdefer self.mp.deinit();
        try zzdds.runtime.default_registry.global.install(&self.mp.runtime);
        errdefer zzdds.runtime.default_registry.global.clear();
        self.udp = try UdpTransport.init(alloc, .{ .participant_id = 2, .ipv6_enabled = false }, domain, null);
        errdefer self.udp.deinit();
        self.client_lossy = null;
        var transport = self.udp.transport();
        if (options.client_gate) |g| {
            const lossy = try zzdds.lossy_transport.LossyTransport.init(alloc, transport, .{ .ctx = g, .should_drop = MarkerGate.drop });
            self.client_lossy = lossy;
            transport = lossy.transport();
        }
        errdefer if (self.client_lossy) |l| l.deinit(alloc);
        self.disc = try SpdpSedpDiscovery.init(alloc, transport, domain, 1_000);
        errdefer self.disc.deinit();
        self.factory = try DomainParticipantFactoryImpl.init(alloc, transport, self.disc.toDiscovery(), noop_security, .spec_random, .{});
        errdefer self.factory.deinit();
        self.server_view_modes = options.server_view_modes;
        self.gate = options.gate;
        self.lossy = null;
        if (!options.autoenable) {
            var factory_qos = DDS.DomainParticipantFactoryQos{};
            factory_qos.entity_factory.autoenable_created_entities = false;
            if (self.factory.toDDSFactory().set_qos(factory_qos) != DDS.RETCODE_OK) return error.FactoryQos;
        }
        const address_text = try std.fmt.bufPrint(&self.address_buf, "udp://127.0.0.1:{d}", .{brokerPort()});
        self.addresses = .{try config_mod.BrokerAddress.parse(address_text)};
        var config = config_mod.Config{};
        config.discovery.broker.enabled = options.broker;
        if (options.broker_only) config.discovery.kind = .broker;
        if (!options.peer_discovery) {
            config.discovery.peer_discovery_enabled = false;
            config.discovery.multicast_enabled = false;
        }
        if (options.lease_duration_ms) |ms| config.participant.lease_duration_ms = ms;
        config.discovery.broker.view = options.view;
        config.discovery.broker.addresses = &self.addresses;
        config.discovery.broker.bootstrap.attempt_timeout_ms = 1_000;
        config.discovery.broker.bootstrap.retry_min_delay_ms = 50;
        config.discovery.broker.bootstrap.retry_max_delay_ms = 200;
        self.dp = self.factory.createParticipantWithConfig(domain, &.{}, null, 0, config);
        if (self.dp.ptr == nil.NIL_PTR) return error.NoParticipant;
        self.p = @ptrCast(@alignCast(self.dp.ptr));
        self.publisher = self.dp.create_publisher(.{}, null, 0);
        self.topic = self.dp.create_topic("BrokerOrigin", "OriginType", .{}, null, 0);
    }

    fn brokerPort() u16 {
        return @intCast(7400 + 250 * test_domain.get() + 10 + 2 * 61);
    }

    /// Starts the broker, with `max_records` as its bound. On failure, the
    /// participant is the caller's to drop.
    fn admit(self: *OriginFixture, max_records: u32) !Held {
        const alloc = testing.allocator;
        const domain = test_domain.get();
        self.server_udp = try UdpTransport.init(alloc, .{ .participant_id = 61, .ipv6_enabled = false }, domain, null);
        errdefer self.server_udp.deinit();
        try self.server_udp.transport().attachBackend(self.p.runtime.?.backend);
        self.sample = try serverSample(alloc, domain);
        errdefer alloc.free(self.sample);
        self.admitted = .{};
        var admission = serverAdmission(domain, self.sample);
        admission.receive_limits.maximum_records = max_records;
        if (self.server_view_modes) |modes| admission.view_modes = modes;
        var transport = self.server_udp.transport();
        if (self.gate) |g| {
            const lossy = try zzdds.lossy_transport.LossyTransport.init(alloc, transport, .{ .ctx = g, .should_drop = MarkerGate.drop });
            self.lossy = lossy;
            transport = lossy.transport();
        }
        errdefer if (self.lossy) |l| l.deinit(alloc);
        self.server = try ServerDriver.create(alloc, transport, self.p.runtime.?, .{
            .admission = admission,
            .local = Locator.udp4(.{ 127, 0, 0, 1 }, brokerPort()),
            .transport_kind = .udp,
            .on_confirmed = .{ .ctx = &self.admitted, .run = Admitted.confirm },
            // Tests commit remote origins to the store directly.
            .unregistered_lease_ns = 30 * sec,
        });
        errdefer self.server.destroy();
        try self.server.start();
        self.server_stopped = false;
        var guid: [16]u8 = undefined;
        guid[0..12].* = self.p.guid.prefix.bytes;
        guid[12..16].* = .{ 0, 0, 1, 0xc1 };
        return .{ .server = self.server, .identity = .{ .participant_guid = guid, .incarnation = self.p.origin_clock.incarnation } };
    }

    /// Without `admit`: the participant, unless the test deleted it, and
    /// the rest.
    fn deinitUnadmitted(self: *OriginFixture, participant_deleted: bool) void {
        if (!participant_deleted) _ = self.factory.toDDSFactory().delete_participant(self.dp);
        self.factory.deinit();
        self.disc.deinit();
        if (self.client_lossy) |l| l.deinit(testing.allocator);
        self.udp.deinit();
        zzdds.runtime.default_registry.global.clear();
        self.mp.deinit();
    }

    /// After a successful `admit`: the broker stops answering anything.
    fn silence(self: *OriginFixture) void {
        self.server.stop();
        self.server_stopped = true;
    }

    /// After a successful `admit`.
    fn deinit(self: *OriginFixture) void {
        self.finish(false);
    }

    fn finish(self: *OriginFixture, participant_deleted: bool) void {
        if (!self.server_stopped) self.server.stop();
        self.server.destroy();
        if (self.lossy) |l| l.deinit(testing.allocator);
        testing.allocator.free(self.sample);
        self.server_udp.deinit();
        self.deinitUnadmitted(participant_deleted);
    }
};

test "participant deletion gives queued and in-flight removals a bounded wait" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    const Case = enum { queued, in_flight, silent };
    for ([_]Case{ .queued, .in_flight, .silent }) |scenario| {
        var gate: MarkerGate = .{ .operation = .mutate };
        var fx: OriginFixture = undefined;
        try fx.init(.{ .client_gate = &gate });
        const w = fx.publisher.create_datawriter(fx.topic, .{}, null, 0);
        try testing.expect(w.ptr != nil.NIL_PTR);
        const held = try fx.admit(16);
        var deleted = false;
        defer fx.finish(deleted);
        try driveUntil(&fx.mp, held, Held.hasWriter);
        try testing.expectEqual(DDS.RETCODE_OK, fx.p.waitDiscoveryReady(ten_seconds));
        // Under Memcheck even a local round trip can exceed the shutdown
        // budget. Keep the production deadline for the timeout case.
        if (scenario != .silent and std.valgrind.runningOnValgrind() != 0)
            fx.p.broker_client.?.removal_wait_ns = 5 * sec;
        if (scenario == .silent) fx.silence();
        if (scenario == .in_flight) gate.blocked.store(true, .release);

        // In the queued case no turn runs before participant teardown.
        try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.delete_contained_entities(fx.dp.ptr));
        if (scenario == .in_flight) {
            // Drain the local queue but lose the removal on the wire.
            // Only a repair during participant deletion can deliver it.
            try driveUntil(&fx.mp, &gate, MarkerGate.hasDropped);
            try testing.expect(held.hasWriter());
            gate.blocked.store(false, .release);
        }
        const start = zzdds.util.time.monotonicNs();
        try testing.expectEqual(DDS.RETCODE_OK, fx.factory.toDDSFactory().delete_participant(fx.dp));
        deleted = true;
        if (scenario == .silent) {
            try testing.expect(zzdds.util.time.monotonicNs() - start < 2 * sec);
        } else {
            try testing.expect(held.writerRemoved());
        }
    }
}

test "an admitted participant's inventory reaches the broker's store, and its endpoint and USER_DATA changes follow" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    const mp = &fx.mp;
    const dp = fx.dp;
    const publisher = fx.publisher;
    const topic = fx.topic;
    // A writer committed before the broker admits the participant is in its
    // inventory.
    const early = publisher.create_datawriter(topic, .{}, null, 0);
    try testing.expect(early.ptr != nil.NIL_PTR);
    const held = try fx.admit(16);
    defer fx.deinit();
    try driveUntil(mp, held, Held.hasWriter);
    try testing.expect(held.hasParticipant());

    // Deleted, its removal follows.
    try testing.expectEqual(DDS.RETCODE_OK, publisher.delete_datawriter(early));
    try driveUntil(mp, held, Held.writerRemoved);

    // A new USER_DATA is a new participant sample, at a later revision.
    const before = held.participantRevision().?;
    var user_data = [_]u8{ 1, 2, 3 };
    var qos: DDS.DomainParticipantQos = .{};
    qos.user_data.value = .{ ._buffer = &user_data, ._length = 3, ._maximum = 3, ._release = false };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.set_qos(dp.ptr, &qos));
    const Later = struct {
        held: Held,
        before: u64,
        fn done(self: @This()) bool {
            return (self.held.participantRevision() orelse 0) > self.before;
        }
    };
    try driveUntil(mp, Later{ .held = held, .before = before }, Later.done);

    // A writer made now goes straight to the broker.
    const late = publisher.create_datawriter(topic, .{}, null, 0);
    try testing.expect(late.ptr != nil.NIL_PTR);
    try driveUntil(mp, held, Held.hasWriter);
    try testing.expectEqual(@as(usize, 1), held.writers(.remove));
}

test "a participant whose inventory exceeds the broker's bounds is stored once it fits again" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    const w1 = fx.publisher.create_datawriter(fx.topic, .{}, null, 0);
    const w2 = fx.publisher.create_datawriter(fx.topic, .{}, null, 0);
    try testing.expect(w1.ptr != nil.NIL_PTR and w2.ptr != nil.NIL_PTR);
    // The participant and two writers, past a bound of two records.
    const held = try fx.admit(2);
    defer fx.deinit();
    try driveUntil(&fx.mp, &fx.admitted, Admitted.wasConfirmed);
    for (0..10) |_| try fx.mp.drive(20 * std.time.ns_per_ms);
    try testing.expect(!held.hasParticipant());
    // One fewer, a retry fits.
    try testing.expectEqual(DDS.RETCODE_OK, fx.publisher.delete_datawriter(w2));
    try driveUntil(&fx.mp, held, Held.hasWriter);
    try testing.expect(held.hasParticipant());
}

const zero_wait: DDS.Duration_t = .{ .sec = 0, .nanosec = 0 };
const ten_seconds: DDS.Duration_t = .{ .sec = 10, .nanosec = 0 };

test "wait_discovery_ready returns once the participant is READY, and its status reports the session" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    // Before the broker answers: no session, and a zero wait only checks.
    const before = fx.p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.connecting, before.phase);
    try testing.expect(!before.ready and !before.has_session and !before.view_complete);
    try testing.expect(before.revision != 0);
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, fx.p.waitDiscoveryReady(zero_wait));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, fx.p.waitDiscoveryReady(.{ .sec = -1, .nanosec = 0 }));

    const held = try fx.admit(16);
    defer fx.deinit();
    // The wait itself runs the participant's manual runtime.
    try testing.expectEqual(DDS.RETCODE_OK, fx.p.waitDiscoveryReady(ten_seconds));
    const s = fx.p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.ready, s.phase);
    try testing.expect(s.ready and s.has_session and s.view_complete);
    try testing.expect(s.revision > before.revision);
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.no_failure, s.failure);
    try testing.expectEqual(config_mod.BrokerViewPolicy.all, s.view);
    try testing.expect(!std.mem.allEqual(u8, &s.session_id, 0));
    try testing.expect(!std.mem.allEqual(u8, &s.broker_epoch, 0));
    try testing.expectEqual(@as(u64, 1), s.view_generation);
    try testing.expectEqual(@as(u64, 0), s.pending_local_records);
    try testing.expectEqual(@as(u64, 0), s.rejected_local_records);
    // Ready means its inventory committed at the broker.
    try testing.expect(held.hasParticipant());
    // Reading consumes nothing; a zero wait now succeeds at once.
    try testing.expectEqual(s, fx.p.discoveryStatus());
    try testing.expectEqual(DDS.RETCODE_OK, fx.p.waitDiscoveryReady(zero_wait));
}

test "a broker the participant cannot use fails its readiness wait, and its status says why" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    // It serves no view of everything, which the participant asks for.
    try fx.init(.{ .server_view_modes = &.{schema.VIEW_TOPIC_CANDIDATES} });
    _ = try fx.admit(16);
    defer fx.deinit();
    try testing.expectEqual(DDS.RETCODE_ERROR, fx.p.waitDiscoveryReady(ten_seconds));
    const s = fx.p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.failed, s.phase);
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.incompatible, s.failure);
    try testing.expect(!s.ready and !s.has_session and !s.retry_pending);
    // It stays failed: a later wait returns at once.
    try testing.expectEqual(DDS.RETCODE_ERROR, fx.p.waitDiscoveryReady(zero_wait));
}

/// A factory on a manual runtime, and optionally a broker already
/// serving on it, for creating BROKER_REQUIRE_READY participants: their
/// creation waits on the runtime, so the broker starts first.
const StartupFixture = struct {
    mp: ManualPoll,
    udp: *UdpTransport,
    disc: *SpdpSedpDiscovery,
    factory: *DomainParticipantFactoryImpl,
    address_buf: [32]u8,
    addresses: [1]config_mod.BrokerAddress,
    server_udp: ?*UdpTransport = null,
    sample: []u8 = &.{},
    server: ?*ServerDriver = null,

    const Options = struct {
        /// Whether a broker serves; null view modes for its default, all.
        server: bool = true,
        server_view_modes: ?[]const u16 = null,
    };

    /// In place: the runtime must not move.
    fn init(self: *StartupFixture, options: Options) !void {
        const alloc = testing.allocator;
        const domain = test_domain.get();
        self.server_udp = null;
        self.sample = &.{};
        self.server = null;
        try self.mp.init(alloc);
        errdefer self.mp.deinit();
        try zzdds.runtime.default_registry.global.install(&self.mp.runtime);
        errdefer zzdds.runtime.default_registry.global.clear();
        self.udp = try UdpTransport.init(alloc, .{ .participant_id = 3, .ipv6_enabled = false }, domain, null);
        errdefer self.udp.deinit();
        self.disc = try SpdpSedpDiscovery.init(alloc, self.udp.transport(), domain, 1_000);
        errdefer self.disc.deinit();
        self.factory = try DomainParticipantFactoryImpl.init(alloc, self.udp.transport(), self.disc.toDiscovery(), noop_security, .spec_random, .{});
        errdefer self.factory.deinit();
        const address_text = try std.fmt.bufPrint(&self.address_buf, "udp://127.0.0.1:{d}", .{brokerPort()});
        self.addresses = .{try config_mod.BrokerAddress.parse(address_text)};
        if (options.server) try self.serve(options);
    }

    /// Starts a broker, with none serving.
    fn serve(self: *StartupFixture, options: Options) !void {
        const alloc = testing.allocator;
        const domain = test_domain.get();
        std.debug.assert(self.server == null and self.server_udp == null);
        const server_udp = try UdpTransport.initService(alloc, false);
        errdefer server_udp.deinit();
        try server_udp.transport().attachBackend(self.mp.runtime.backend);
        const sample = try serverSample(alloc, domain);
        errdefer alloc.free(sample);
        var admission = serverAdmission(domain, sample);
        if (options.server_view_modes) |modes| admission.view_modes = modes;
        const server = try ServerDriver.create(alloc, server_udp.transport(), &self.mp.runtime, .{
            .admission = admission,
            .local = Locator.udp4(.{ 127, 0, 0, 1 }, brokerPort()),
            .transport_kind = .udp,
            // Tests commit remote origins to the store directly.
            .unregistered_lease_ns = 2 * sec,
        });
        errdefer server.destroy();
        try server.start();
        self.server_udp = server_udp;
        self.sample = sample;
        self.server = server;
    }

    /// Stops the broker serving: it goes silent.
    fn unserve(self: *StartupFixture) void {
        const server = self.server.?;
        server.stop();
        server.destroy();
        self.server_udp.?.deinit();
        testing.allocator.free(self.sample);
        self.server = null;
        self.server_udp = null;
        self.sample = &.{};
    }

    fn brokerPort() u16 {
        return @intCast(7400 + 250 * test_domain.get() + 10 + 2 * 62);
    }

    /// A configuration using the broker, with short retries: several
    /// attempts fit in the startup deadline.
    fn config(self: *const StartupFixture, startup: config_mod.BrokerStartupPolicy, startup_timeout_ms: u32) config_mod.Config {
        var c = config_mod.Config{};
        c.discovery.broker.enabled = true;
        c.discovery.broker.addresses = &self.addresses;
        c.discovery.broker.startup = startup;
        c.discovery.broker.bootstrap.attempt_timeout_ms = @max(50, @min(1_000, startup_timeout_ms / 4));
        c.discovery.broker.bootstrap.startup_timeout_ms = startup_timeout_ms;
        c.discovery.broker.bootstrap.retry_min_delay_ms = 50;
        c.discovery.broker.bootstrap.retry_max_delay_ms = 200;
        return c;
    }

    fn create(self: *StartupFixture, c: config_mod.Config) DDS.DomainParticipant {
        return self.factory.createParticipantWithConfig(test_domain.get(), &.{}, null, 0, c);
    }

    /// Deletes `dp` first, unless nil.
    fn deinit(self: *StartupFixture, dp: DDS.DomainParticipant) void {
        if (self.server) |server| {
            server.stop();
            server.destroy();
        }
        if (self.server_udp) |t| t.deinit();
        testing.allocator.free(self.sample);
        if (dp.ptr != nil.NIL_PTR) _ = self.factory.toDDSFactory().delete_participant(dp);
        self.factory.deinit();
        self.disc.deinit();
        self.udp.deinit();
        zzdds.runtime.default_registry.global.clear();
        self.mp.deinit();
    }
};

test "a UDP broker fails to start on an occupied address and can retry after release" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    const alloc = testing.allocator;
    var mp: ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const sample = try serverSample(alloc, test_domain.get());
    defer alloc.free(sample);
    const config: ServerDriver.Config = .{
        .admission = serverAdmission(test_domain.get(), sample),
        .local = Locator.udp4(.{ 127, 0, 0, 1 }, StartupFixture.brokerPort()),
        .transport_kind = .udp,
    };
    const first = try UdpTransport.initService(alloc, false);
    defer first.deinit();
    const second = try UdpTransport.initService(alloc, false);
    defer second.deinit();
    try first.transport().attachBackend(mp.runtime.backend);
    try second.transport().attachBackend(mp.runtime.backend);
    const b = try ServerDriver.create(alloc, second.transport(), &mp.runtime, config);
    defer b.destroy();
    {
        const a = try ServerDriver.create(alloc, first.transport(), &mp.runtime, config);
        defer a.destroy();
        try a.start();
        defer a.stop();
        try testing.expectError(error.BindFailed, b.start());
    }
    try b.start();
    b.stop();
}

test "BROKER_REQUIRE_READY creation returns a participant only once it is READY" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: StartupFixture = undefined;
    try fx.init(.{});
    // Creation itself runs the manual runtime until the broker has it READY.
    const dp = fx.create(fx.config(.require_ready, 10_000));
    defer fx.deinit(dp);
    try testing.expect(dp.ptr != nil.NIL_PTR);
    const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const s = p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.ready, s.phase);
    try testing.expect(s.ready and s.has_session and s.view_complete);
    try testing.expectEqual(DDS.RETCODE_OK, p.waitDiscoveryReady(zero_wait));
    try testing.expect(fx.factory.toDDSFactory().lookup_participant(test_domain.get()).ptr == dp.ptr);
}

test "a READY participant whose broker stops renewing its registration backs off with TIMEOUT, and is READY again once a broker admits it afresh" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: StartupFixture = undefined;
    try fx.init(.{});
    var c = fx.config(.require_ready, 10_000);
    // A short lease, with a period to spare for a slow lane.
    c.participant.lease_duration_ms = 2_000;
    c.participant.announcement_period_ms = 300;
    const dp = fx.create(c);
    defer fx.deinit(dp);
    try testing.expect(dp.ptr != nil.NIL_PTR);
    const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    try testing.expect(p.discoveryStatus().ready);
    const first = p.discoveryStatus();

    // A lease and a half on, its proofs keep its registration at the
    // broker, and it stays READY.
    const held_until = fx.mp.runtime.clock.nowNs() + 3 * sec;
    while (fx.mp.runtime.clock.nowNs() < held_until) try fx.mp.drive(100 * std.time.ns_per_ms);
    try testing.expect(p.discoveryStatus().ready);
    var held: usize = 0;
    for (fx.server.?.sessions) |sn| held += @intFromBool(sn.streams != null);
    try testing.expectEqual(@as(usize, 1), held);
    // A remote participant in its view, so markers keep a refresh due.
    var remote: Remote = undefined;
    remote.init(test_domain.get());
    defer remote.deinit();
    try remote.inventory(&fx.server.?.store, &.{try remote.participantRecord()});
    const discovered: Discovered = .{ .p = p, .remote = &remote };
    try driveUntil(&fx.mp, discovered, Discovered.participant);

    // The broker goes silent: no more challenges. A lease on, the session
    // is lost, and admission backs off and tries afresh, which no broker
    // answers: never FAILED.
    fx.unserve();
    // A change made meanwhile goes as a MUTATE no broker answers: lost
    // with the session, it is not awaited by the next.
    const client = p.broker_client.?;
    var user_data = [_]u8{ 4, 5, 6 };
    var qos: DDS.DomainParticipantQos = .{};
    qos.user_data.value = .{ ._buffer = &user_data, ._length = 3, ._maximum = 3, ._release = false };
    try testing.expectEqual(DDS.RETCODE_OK, dp.vtable.set_qos(dp.ptr, &qos));
    try driveUntil(&fx.mp, client, mutating);
    const started = fx.mp.runtime.clock.nowNs();
    var s = p.discoveryStatus();
    while (s.has_session) {
        if (fx.mp.runtime.clock.nowNs() - started > 6 * sec) return error.SessionKept;
        try testing.expect(s.phase != .failed);
        try fx.mp.drive(100 * std.time.ns_per_ms);
        s = p.discoveryStatus();
    }
    try testing.expect(s.phase == .backoff or s.phase == .introducing);
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.timeout, s.failure);
    try testing.expect(!s.ready);
    // Its records are at no broker: all pending.
    try testing.expect(s.pending_local_records > 0);
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, p.waitDiscoveryReady(zero_wait));
    // With the session gone, no query is due or outstanding, so the
    // client's turns do not come back at once; its grants still lapse.
    try driveUntil(&fx.mp, discovered, Discovered.gone);
    try testing.expectEqual(@as(u32, 0), client.upload.outstanding.count());
    try testing.expectEqual(null, client.query);
    try testing.expectEqual(null, client.query_due);
    if (client.nextWake()) |at| try testing.expect(at > fx.mp.runtime.clock.nowNs());
    s = p.discoveryStatus();
    try testing.expect(s.phase != .failed and !s.has_session);

    // A broker serves again: the participant is admitted afresh, uploads a
    // fresh inventory, installs the new broker's view with a marker, and a
    // readiness wait begun without a session returns once it is READY.
    try fx.serve(.{});
    try testing.expectEqual(DDS.RETCODE_OK, p.waitDiscoveryReady(ten_seconds));
    s = p.discoveryStatus();
    try testing.expect(s.ready and s.has_session);
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.no_failure, s.failure);
    try testing.expect(!std.mem.eql(u8, &first.broker_epoch, &s.broker_epoch));
    try testing.expect(!std.mem.eql(u8, &first.session_id, &s.session_id));
    const identity: zzdds.broker.origin_store.Identity = .{ .participant_guid = client.participant_guid, .incarnation = client.incarnation };
    try testing.expect(fx.server.?.store.countOf(identity) > 0);
    // The remote's records went with the old broker: the new view, which
    // replaced the old, lacks them.
    var it = client.view.installed.keyIterator();
    while (it.next()) |k| try testing.expect(!std.mem.eql(u8, k.participant_guid[0..12], &remote.prefix));
}

test "BROKER_REQUIRE_READY creation with no broker answering fails at the startup deadline and leaves nothing behind" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: StartupFixture = undefined;
    try fx.init(.{ .server = false });
    // A 1 s deadline over 250 ms attempts and 50-200 ms backoff: it holds
    // across the retries, neither ending at the first attempt's timeout
    // nor restarting with each attempt, and isn't the 10 s default.
    const started = zzdds.util.time.monotonicNs();
    const refused = fx.create(fx.config(.require_ready, 1_000));
    const elapsed = zzdds.util.time.monotonicNs() - started;
    try testing.expect(refused.ptr == nil.NIL_PTR);
    try testing.expect(elapsed >= 1 * sec);
    try testing.expect(elapsed < 5 * sec);
    try testing.expect(fx.factory.toDDSFactory().lookup_participant(test_domain.get()).ptr == nil.NIL_PTR);
    // The rolled-back participant released its ports: the same
    // configuration, degraded, creates one at once.
    const dp = fx.create(fx.config(.allow_degraded, 1_000));
    defer fx.deinit(dp);
    try testing.expect(dp.ptr != nil.NIL_PTR);
}

test "BROKER_REQUIRE_READY creation fails without waiting out its deadline once the broker refuses the participant" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: StartupFixture = undefined;
    // It serves no view of everything, which the participant asks for.
    try fx.init(.{ .server_view_modes = &.{schema.VIEW_TOPIC_CANDIDATES} });
    const started = zzdds.util.time.monotonicNs();
    const refused = fx.create(fx.config(.require_ready, 60_000));
    defer fx.deinit(refused);
    try testing.expect(refused.ptr == nil.NIL_PTR);
    try testing.expect(zzdds.util.time.monotonicNs() - started < 30 * sec);
}

const FailureSeen = struct {
    p: *DomainParticipantImpl,
    fn done(self: @This()) bool {
        return self.p.discoveryStatus().failure == .local_resource_failure;
    }
};

test "local changes lost before the client takes them are reported until a fresh inventory commits" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    _ = try fx.admit(16);
    defer fx.deinit();
    try testing.expectEqual(DDS.RETCODE_OK, fx.p.waitDiscoveryReady(ten_seconds));
    // Each a new participant sample, more than the client holds before its
    // context takes them.
    for (0..broker.participant_client.max_held_changes + 1) |i| {
        var user_data = [_]u8{ @truncate(i), @truncate(i >> 8) };
        var qos: DDS.DomainParticipantQos = .{};
        qos.user_data.value = .{ ._buffer = &user_data, ._length = 2, ._maximum = 2, ._release = false };
        try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.set_qos(fx.dp.ptr, &qos));
    }
    try driveUntil(&fx.mp, FailureSeen{ .p = fx.p }, FailureSeen.done);
    const lost = fx.p.discoveryStatus();
    try testing.expect(!lost.ready and lost.retry_pending);
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.synchronizing, lost.phase);
    // The fresh inventory covers them, and clears the failure.
    try testing.expectEqual(DDS.RETCODE_OK, fx.p.waitDiscoveryReady(ten_seconds));
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.no_failure, fx.p.discoveryStatus().failure);
}

const DeletedWait = struct {
    p: *DomainParticipantImpl,
    rc: DDS.ReturnCode_t = DDS.RETCODE_OK,

    fn run(self: *DeletedWait) void {
        self.rc = self.p.waitDiscoveryReady(DDS.Duration_t{ .sec = DDS.DURATION_INFINITE_SEC, .nanosec = DDS.DURATION_INFINITE_NSEC });
    }

    fn waiting(self: *const DeletedWait) bool {
        const cell = &self.p.discovery_status;
        cell.mu.lock();
        defer cell.mu.unlock();
        return cell.active != 0;
    }
};

test "a participant not yet enabled waits for enable, and one deleted during a readiness wait ends it" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{ .autoenable = false });
    var deleted = false;
    defer fx.deinitUnadmitted(deleted);
    const idle = fx.p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.waiting_for_enable, idle.phase);
    try testing.expectEqual(@as(u64, 0), idle.revision);
    try testing.expectEqual(DDS.RETCODE_NOT_ENABLED, fx.p.waitDiscoveryReady(zero_wait));

    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.enable(fx.dp.ptr));
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.connecting, fx.p.discoveryStatus().phase);
    // No broker answers: the wait, helping the runtime on its own thread,
    // ends when the participant goes.
    var w: DeletedWait = .{ .p = fx.p };
    const t = try std.Thread.spawn(.{}, DeletedWait.run, .{&w});
    while (!w.waiting()) std.Thread.yield() catch {};
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.delete_contained_entities(fx.dp.ptr));
    try testing.expectEqual(DDS.RETCODE_OK, fx.factory.toDDSFactory().delete_participant(fx.dp));
    deleted = true;
    t.join();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, w.rc);
}

test "without the broker, the status is DISABLED and the readiness wait UNSUPPORTED" {
    const alloc = testing.allocator;
    const domain = test_domain.get();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 7, .ipv6_enabled = false }, domain, null);
    defer udp.deinit();
    const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), domain, 1_000);
    const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, .{});
    defer {
        factory.deinit();
        disc.deinit();
    }
    const dp = factory.createParticipantWithConfig(domain, &.{}, null, 0, config_mod.Config{});
    try testing.expect(dp.ptr != nil.NIL_PTR);
    defer _ = factory.toDDSFactory().delete_participant(dp);
    const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    try testing.expectEqual(zzdds.broker.discovery_status.Status{}, p.discoveryStatus());
    try testing.expectEqual(DDS.RETCODE_UNSUPPORTED, p.waitDiscoveryReady(zero_wait));
}

/// What a discovery status listener was told. Its calls run on the thread
/// driving the manual runtime.
const StatusSeen = struct {
    calls: u32 = 0,
    first: ZZDDS.DiscoveryStatus = .{},
    last: ZZDDS.DiscoveryStatus = .{},
    /// Each call's revision was above the one before.
    ascending: bool = true,
    /// Each call named the participant.
    domain: DDS.DomainId_t = 0,
    released: u32 = 0,
    /// Installed from the first call, into `zp`.
    replacement: ?*StatusSeen = null,
    zp: ZZDDS.DomainParticipant = undefined,
    replaced_rc: DDS.ReturnCode_t = DDS.RETCODE_OK,

    fn on(self: *StatusSeen, participant: DDS.DomainParticipant, s: ZZDDS.DiscoveryStatus) void {
        if (self.calls > 0 and s.revision <= self.last.revision) self.ascending = false;
        self.calls += 1;
        if (self.calls == 1) self.first = s;
        self.last = s;
        self.domain = participant.get_domain_id();
        if (self.replacement) |next| {
            self.replacement = null;
            // From its own callback: installs without waiting for itself.
            self.replaced_rc = self.zp.set_discovery_listener(next.listener());
        }
    }

    fn release(data: ?*anyopaque) callconv(.c) void {
        const self: *StatusSeen = @ptrCast(@alignCast(data.?));
        self.released += 1;
    }

    fn listener(self: *StatusSeen) ZZDDS.DiscoveryStatusListener {
        var l = ZZDDS.discoveryStatusListener(self, .{ .on_discovery_status = on });
        l.release_listener_data = release;
        return l;
    }

    fn called(self: *const StatusSeen) bool {
        return self.calls != 0;
    }

    fn readySeen(self: *const StatusSeen) bool {
        return self.last.ready;
    }

    fn enabled(self: *const StatusSeen) bool {
        return self.calls > 1 and self.last.phase != .DISCOVERY_WAITING_FOR_ENABLE;
    }
};

fn zzddsParticipant(dp: DDS.DomainParticipant) ZZDDS.DomainParticipant {
    return .{ .ptr = dp.ptr, .vtable = &extensions.participant_vtable };
}

test "a discovery status listener is told the status once installed, then each change, never on the stack that changed it" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    const zp = zzddsParticipant(fx.dp);
    var seen: StatusSeen = .{};
    const installed = fx.p.discoveryStatus().revision;
    try testing.expect(installed != 0);
    try testing.expectEqual(DDS.RETCODE_OK, zp.set_discovery_listener(seen.listener()));
    // A turn of the participant's runtime calls it, not the setter.
    try testing.expectEqual(@as(u32, 0), seen.calls);
    const got = zp.get_discovery_listener();
    try testing.expect(got.listener_data == @as(?*anyopaque, &seen));
    try driveUntil(&fx.mp, &seen, StatusSeen.called);
    // The status when its turn ran: no older.
    const first = seen.first.revision;
    try testing.expect(first >= installed);
    try testing.expectEqual(test_domain.get(), @as(u32, @intCast(seen.domain)));

    _ = try fx.admit(16);
    defer fx.deinit();
    try driveUntil(&fx.mp, &seen, StatusSeen.readySeen);
    const now = fx.p.discoveryStatus();
    try testing.expectEqual(now.revision, seen.last.revision);
    try testing.expect(seen.last.has_session and seen.last.view_complete);
    try testing.expectEqual(ZZDDS.DiscoveryPhase.DISCOVERY_READY, seen.last.phase);
    try testing.expectEqualSlices(u8, &now.session_id, &seen.last.session_id);
    // Each call newer than the last; changes may coalesce, never repeat.
    try testing.expect(seen.ascending);
    try testing.expect(seen.calls <= now.revision - first + 1);

    // Removed: the getter says so, and the registration is released.
    try testing.expectEqual(DDS.RETCODE_OK, zp.set_discovery_listener(null));
    try testing.expect(zp.get_discovery_listener().on_discovery_status == null);
    try testing.expectEqual(@as(u32, 1), seen.released);
}

test "a discovery status listener is told DISABLED without the broker, and WAITING_FOR_ENABLE before enable" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    {
        var fx: OriginFixture = undefined;
        try fx.init(.{ .broker = false });
        defer fx.deinitUnadmitted(false);
        var seen: StatusSeen = .{};
        try testing.expectEqual(DDS.RETCODE_OK, zzddsParticipant(fx.dp).set_discovery_listener(seen.listener()));
        try driveUntil(&fx.mp, &seen, StatusSeen.called);
        try testing.expectEqual(ZZDDS.DiscoveryPhase.DISCOVERY_DISABLED, seen.last.phase);
        try testing.expectEqual(@as(u64, 0), seen.last.revision);
    }
    var fx: OriginFixture = undefined;
    try fx.init(.{ .autoenable = false });
    defer fx.deinitUnadmitted(false);
    var seen: StatusSeen = .{};
    try testing.expectEqual(DDS.RETCODE_OK, zzddsParticipant(fx.dp).set_discovery_listener(seen.listener()));
    try driveUntil(&fx.mp, &seen, StatusSeen.called);
    try testing.expectEqual(ZZDDS.DiscoveryPhase.DISCOVERY_WAITING_FOR_ENABLE, seen.last.phase);
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.enable(fx.dp.ptr));
    try driveUntil(&fx.mp, &seen, StatusSeen.enabled);
}

test "a discovery status listener replaced from its own callback hands the status to the next, and deletion releases both" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    // Without the broker the status never changes: only the install tells
    // the next listener.
    try fx.init(.{ .broker = false });
    var deleted = false;
    defer fx.deinitUnadmitted(deleted);
    var next: StatusSeen = .{};
    var seen: StatusSeen = .{ .replacement = &next, .zp = zzddsParticipant(fx.dp) };
    try testing.expectEqual(DDS.RETCODE_OK, seen.zp.set_discovery_listener(seen.listener()));
    try driveUntil(&fx.mp, &next, StatusSeen.called);
    try testing.expectEqual(DDS.RETCODE_OK, seen.replaced_rc);
    try testing.expectEqual(@as(u32, 1), seen.calls);
    // The next listener is told the same status, which it has not seen.
    try testing.expectEqual(ZZDDS.DiscoveryPhase.DISCOVERY_DISABLED, next.last.phase);
    try testing.expectEqual(seen.last.revision, next.last.revision);
    // Told once: nothing changed after.
    try fx.mp.drive(50 * std.time.ns_per_ms);
    try testing.expectEqual(@as(u32, 1), next.calls);
    try testing.expectEqual(@as(u32, 0), next.released);

    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.delete_contained_entities(fx.dp.ptr));
    try testing.expectEqual(DDS.RETCODE_OK, fx.factory.toDDSFactory().delete_participant(fx.dp));
    deleted = true;
    try testing.expectEqual(@as(u32, 1), seen.released);
    try testing.expectEqual(@as(u32, 1), next.released);
}

/// A one-shot event.
const Event = struct {
    mu: zzdds.util.mutex.Mutex = .{},
    cond: zzdds.util.condvar.Condvar = .{},
    is_set: bool = false,

    fn set(self: *Event) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.is_set = true;
        self.cond.broadcast();
    }

    /// Whether it was set within `timeout_ns`. A wake before the deadline
    /// with the event unset waits again.
    fn waitFor(self: *Event, timeout_ns: u64) bool {
        const deadline = zzdds.util.time.monotonicNs() + @as(i64, @intCast(timeout_ns));
        self.mu.lock();
        defer self.mu.unlock();
        while (!self.is_set) {
            const left = deadline - zzdds.util.time.monotonicNs();
            if (left <= 0) break;
            self.cond.timedWaitNs(&self.mu, @intCast(left)) catch {};
        }
        return self.is_set;
    }
};

test "a discovery status listener removed from another thread is removed once its running call returns" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{ .broker = false });
    defer fx.deinitUnadmitted(false);
    const zp = zzddsParticipant(fx.dp);

    const Blocking = struct {
        entered: Event = .{},
        release: Event = .{},
        finished: std.atomic.Value(bool) = .init(false),

        fn on(self: *@This(), _: DDS.DomainParticipant, _: ZZDDS.DiscoveryStatus) void {
            self.entered.set();
            _ = self.release.waitFor(10 * sec);
            self.finished.store(true, .release);
        }

        fn done(self: *const @This()) bool {
            return self.finished.load(.acquire);
        }

        fn drive(self: *@This(), mp: *ManualPoll) void {
            driveUntil(mp, self, done) catch {};
        }
    };
    var blocking: Blocking = .{};
    try testing.expectEqual(DDS.RETCODE_OK, zp.set_discovery_listener(ZZDDS.discoveryStatusListener(&blocking, .{ .on_discovery_status = Blocking.on })));
    // The runtime's turn calls the listener on its own thread, where it blocks.
    const driver = try std.Thread.spawn(.{}, Blocking.drive, .{ &blocking, &fx.mp });
    if (!blocking.entered.waitFor(10 * sec)) {
        blocking.release.set();
        driver.join();
        return error.Timeout;
    }

    const Remove = struct {
        done: Event = .{},
        rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
        finished_first: bool = false,
        fn run(self: *@This(), participant: ZZDDS.DomainParticipant, b: *Blocking) void {
            self.rc = participant.set_discovery_listener(null);
            self.finished_first = b.finished.load(.acquire);
            self.done.set();
        }
    };
    var remove: Remove = .{};
    const remover = std.Thread.spawn(.{}, Remove.run, .{ &remove, zp, &blocking }) catch |err| {
        blocking.release.set();
        driver.join();
        return err;
    };
    // Without the wait, removal returns while the call is still blocked.
    const returned_early = remove.done.waitFor(200 * std.time.ns_per_ms);
    blocking.release.set();
    remover.join();
    driver.join();
    try testing.expect(!returned_early);
    try testing.expectEqual(DDS.RETCODE_OK, remove.rc);
    try testing.expect(remove.finished_first);
    try testing.expect(zp.get_discovery_listener().on_discovery_status == null);
}

/// Another origin, put in the broker's store directly, in the driver's
/// context as the store's own sessions are.
const Foreign = struct {
    session: broker.origin_store.Session,
    guid: [16]u8,
    made: std.ArrayList([]u8) = .empty,
    next_request: u8 = 1,

    const incarnation: [16]u8 = @splat(0x4f);

    fn init(domain: u32) Foreign {
        var guid: [16]u8 = @splat(0x77);
        guid[12..16].* = .{ 0, 0, 1, 0xc1 };
        return .{ .guid = guid, .session = .init(testing.allocator, .{ .participant_guid = guid, .incarnation = incarnation }, .{ .domain_id = domain, .domain_tag = "" }, .{
            .max_records = 8,
            .max_record_bytes = 1024,
            .max_inventory_bytes = 8192,
        }) };
    }

    fn deinit(self: *Foreign) void {
        self.session.deinit();
        for (self.made.items) |m| testing.allocator.free(m);
        self.made.deinit(testing.allocator);
    }

    fn writerGuid(self: *const Foreign) [16]u8 {
        var g = self.guid;
        g[12..16].* = .{ 0, 0, 1, 2 };
        return g;
    }

    fn key(self: *const Foreign, kind: broker.origin_record.RecordKind) broker.origin_record.Key {
        return .{ .participant_guid = self.guid, .incarnation = incarnation, .kind = kind, .entity_guid = if (kind == .participant) self.guid else self.writerGuid() };
    }

    fn make(self: *Foreign, kind: broker.origin_record.RecordKind, revision: u64, change: broker.origin_record.ChangeKind) ![]u8 {
        var buf: [64]u8 = undefined;
        buf[0..4].* = .{ 0, 0x03, 0, 0 };
        std.mem.writeInt(u16, buf[4..6], if (kind == .participant) 0x0050 else 0x005a, .little);
        std.mem.writeInt(u16, buf[6..8], 16, .little);
        buf[8..24].* = self.key(kind).entity_guid;
        // The origin version: the incarnation, then the revision.
        std.mem.writeInt(u16, buf[24..26], schema.PID_ZZDDS_ORIGIN_VERSION, .little);
        std.mem.writeInt(u16, buf[26..28], 24, .little);
        buf[28..44].* = incarnation;
        std.mem.writeInt(u64, buf[44..52], revision, .little);
        buf[52..56].* = .{ 0x0f, 0, 4, 0 };
        std.mem.writeInt(u32, buf[56..60], test_domain.get(), .little);
        buf[60..64].* = .{ 1, 0, 0, 0 };
        const bytes = try broker.origin_record.encode(testing.allocator, .{
            .key = self.key(kind),
            .revision = revision,
            .change = change,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = if (change == .upsert) &broker.origin_record.metadata_full_data else &broker.origin_record.metadata_empty,
            .payload = if (change == .upsert) &buf else &.{},
        });
        try self.made.append(testing.allocator, bytes);
        return bytes;
    }

    fn inventory(self: *Foreign, store: *broker.origin_store.Store, items: []const []const u8) !void {
        var total: u64 = 0;
        for (items) |it| total += it.len;
        try testing.expectEqual(.none, std.meta.activeTag(self.session.onBegin(@splat(1), .{ .inventory_generation = 1, .local_cut = 1, .record_count = items.len, .total_record_bytes = total })));
        for (items, 0..) |it, i| _ = self.session.onRecord(@splat(2), 1, i, it);
        try testing.expectEqual(.commit, std.meta.activeTag(self.session.onEnd(store, @splat(3), .{ .inventory_generation = 1, .record_count = items.len })));
    }

    fn mutate(self: *Foreign, store: *broker.origin_store.Store, bytes: []const u8) !void {
        self.next_request += 1;
        try testing.expectEqual(.commit, std.meta.activeTag(self.session.onMutate(store, @splat(self.next_request), bytes)));
    }
};

/// What the participant's installed broker view holds.
const Installed = struct {
    client: *broker.participant_client.Client,
    foreign: *const Foreign,

    fn has(self: Installed, kind: broker.origin_record.RecordKind, revision: u64) bool {
        const e = self.client.view.installed.get(self.foreign.key(kind)) orelse return false;
        return e.revision == revision;
    }
    fn live(self: Installed) bool {
        return self.client.view.live and self.client.view.installed.count() == 0;
    }
    fn both(self: Installed) bool {
        return self.has(.participant, 1) and self.has(.writer, 2);
    }
    fn newer(self: Installed) bool {
        return self.has(.writer, 3);
    }
    fn writerGone(self: Installed) bool {
        return self.client.view.live and !self.client.view.installed.contains(self.foreign.key(.writer)) and self.has(.participant, 1);
    }
};

test "an admitted participant installs the broker's view of other origins, and follows its changes" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    const held = try fx.admit(16);
    defer fx.deinit();
    var foreign = Foreign.init(test_domain.get());
    defer foreign.deinit();
    const client = fx.p.broker_client.?;
    const installed: Installed = .{ .client = client, .foreign = &foreign };
    // Its own records are not in its view: the first is empty.
    try driveUntil(&fx.mp, held, Held.hasParticipant);
    try driveUntil(&fx.mp, installed, Installed.live);

    // Another origin's inventory arrives as deltas, applied in sequence.
    try foreign.inventory(&held.server.store, &.{ try foreign.make(.participant, 1, .upsert), try foreign.make(.writer, 2, .upsert) });
    try driveUntil(&fx.mp, installed, Installed.both);
    try foreign.mutate(&held.server.store, try foreign.make(.writer, 3, .upsert));
    try driveUntil(&fx.mp, installed, Installed.newer);
    try foreign.mutate(&held.server.store, try foreign.make(.writer, 4, .remove));
    try driveUntil(&fx.mp, installed, Installed.writerGone);
    try testing.expectEqual(@as(u64, 1), client.view.generation);

    // A newer view is a snapshot of what the store holds now.
    client.view_retry_at = client.driver.nowNs();
    client.driver.wake();
    const Second = struct {
        installed: Installed,
        fn done(self: @This()) bool {
            return self.installed.client.view.generation == 2 and self.installed.client.view.live;
        }
    };
    try driveUntil(&fx.mp, Second{ .installed = installed }, Second.done);
    try testing.expect(installed.has(.participant, 1));
    try testing.expectEqual(@as(usize, 1), client.view.installed.count());

    // Its session gone, its records are withdrawn from the view.
    held.server.store.withdraw(foreign.session.identity);
    const Withdrawn = struct {
        installed: Installed,
        fn done(self: @This()) bool {
            return self.installed.client.view.live and self.installed.client.view.installed.count() == 0;
        }
    };
    try driveUntil(&fx.mp, Withdrawn{ .installed = installed }, Withdrawn.done);

    // Each loss of the view is recovered with a newer generation.
    var again = Foreign.init(test_domain.get());
    defer again.deinit();
    const Recovered = struct {
        client: *broker.participant_client.Client,
        past: u64,
        fn done(self: @This()) bool {
            return self.client.view.generation > self.past and self.client.view.live and self.client.view_retry_at == null;
        }
    };
    const feed = for (held.server.sessions) |*sn| {
        if (sn.feed) |*f| break f;
    } else return error.NoSession;
    // The broker invalidates it: past its bound of unacknowledged deltas.
    feed.limits.max_pending_deltas = 0;
    const g3 = client.view.generation;
    try again.inventory(&held.server.store, &.{try again.make(.participant, 1, .upsert)});
    try driveUntil(&fx.mp, Recovered{ .client = client, .past = g3 }, Recovered.done);
    try testing.expectEqual(@as(usize, 1), client.view.installed.count());
    feed.limits.max_pending_deltas = 8;

    // The client finds a gap in its deltas.
    const g4 = client.view.generation;
    try again.mutate(&held.server.store, try again.make(.writer, 2, .upsert));
    const Applied = struct {
        client: *broker.participant_client.Client,
        fn done(self: @This()) bool {
            return self.client.view.applied == 1;
        }
    };
    try driveUntil(&fx.mp, Applied{ .client = client }, Applied.done);
    client.view.applied = 0;
    try again.mutate(&held.server.store, try again.make(.writer, 3, .upsert));
    try driveUntil(&fx.mp, Recovered{ .client = client, .past = g4 }, Recovered.done);
    try testing.expectEqual(@as(usize, 2), client.view.installed.count());

    // The broker refuses its request: correlated, it is requested anew.
    const g5 = client.view.generation;
    var buf: [256]u8 = undefined;
    const refused = try broker.wire.writeEnvelope(&buf, .view_request, client.view_request, &.{}, schema.ViewRequest{
        .view_mode = schema.VIEW_TOPIC_CANDIDATES,
        .view_generation = g5 + 1,
    });
    try client.driver.streams.?.send(.control, refused);
    try driveUntil(&fx.mp, Recovered{ .client = client, .past = g5 + 1 }, Recovered.done);
    try testing.expectEqual(@as(usize, 2), client.view.installed.count());
}

/// A zzdds participant known only to the broker: its real SPDP and SEDP
/// samples, put in the broker's store as its session would.
const Remote = struct {
    session: broker.origin_store.Session,
    clock: zzdds.discovery.origin.Clock,
    prefix: [12]u8,
    made: std.ArrayList([]u8) = .empty,
    next_request: u8 = 1,

    const incarnation: [16]u8 = @splat(0x5e);

    fn init(self: *Remote, domain: u32) void {
        self.* = .{
            .prefix = @splat(0x66),
            .clock = .init(incarnation),
            .session = .init(testing.allocator, .{ .participant_guid = guidAt(@splat(0x66), .{ 0, 0, 1, 0xc1 }), .incarnation = incarnation }, .{ .domain_id = domain, .domain_tag = "" }, .{
                .max_records = 8,
                .max_record_bytes = 4096,
                .max_inventory_bytes = 16384,
            }),
        };
    }

    fn deinit(self: *Remote) void {
        self.session.deinit();
        for (self.made.items) |m| testing.allocator.free(m);
        self.made.deinit(testing.allocator);
    }

    fn guidAt(prefix: [12]u8, entity: [4]u8) [16]u8 {
        return prefix ++ entity;
    }

    fn participantGuid(self: *const Remote) [16]u8 {
        return guidAt(self.prefix, .{ 0, 0, 1, 0xc1 });
    }

    fn writerGuid(self: *const Remote) [16]u8 {
        return guidAt(self.prefix, .{ 0, 0, 1, 2 });
    }

    fn key(self: *const Remote, kind: broker.origin_record.RecordKind, guid: [16]u8) broker.origin_record.Key {
        return .{ .participant_guid = self.participantGuid(), .incarnation = incarnation, .kind = kind, .entity_guid = guid };
    }

    fn keep(self: *Remote, bytes: []u8) ![]u8 {
        try self.made.append(testing.allocator, bytes);
        return bytes;
    }

    fn participantRecord(self: *Remote) ![]u8 {
        const loc = [_]Locator{Locator.udp4(.{ 127, 0, 0, 1 }, 7911)};
        const sample = try zzdds.spdp_discovery.encodeSpdpParticipant(testing.allocator, &.{
            .guid = std.mem.bytesToValue(zzdds.discovery.Guid, &self.participantGuid()),
            .domain_id = test_domain.get(),
            .name = "remote",
            .metatraffic_unicast_locators = &loc,
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &loc,
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
            .origin_clock = &self.clock,
        });
        defer testing.allocator.free(sample);
        const v = try broker.inventory.participantVersion(sample);
        return self.keep(try broker.inventory.encodeUpsert(testing.allocator, self.key(.participant, self.participantGuid()), v, sample));
    }

    fn writerRecord(self: *Remote) ![]u8 {
        return self.writerRecordIn(&.{});
    }

    /// Its writer, in `partitions`.
    fn writerRecordIn(self: *Remote, partitions: []const []const u8) ![]u8 {
        const v = self.clock.next();
        const sample = try zzdds.sedp_discovery.encodeWriterData(testing.allocator, &.{
            .guid = std.mem.bytesToValue(zzdds.discovery.Guid, &self.writerGuid()),
            .participant_guid = std.mem.bytesToValue(zzdds.discovery.Guid, &self.participantGuid()),
            .topic_name = "BrokerOrigin",
            .type_name = "OriginType",
            .qos = .{},
            .partition_names = partitions,
            .type_object = &.{},
            .type_info_cdr = &.{},
            .origin = v,
        });
        defer testing.allocator.free(sample);
        return self.keep(try broker.inventory.encodeUpsert(testing.allocator, self.key(.writer, self.writerGuid()), v, sample));
    }

    fn writerRemoval(self: *Remote) ![]u8 {
        return self.keep(try broker.inventory.encodeRemove(testing.allocator, self.key(.writer, self.writerGuid()), self.clock.next()));
    }

    fn inventory(self: *Remote, store: *broker.origin_store.Store, items: []const []const u8) !void {
        var total: u64 = 0;
        for (items) |it| total += it.len;
        try testing.expectEqual(.none, std.meta.activeTag(self.session.onBegin(@splat(1), .{ .inventory_generation = 1, .local_cut = 1, .record_count = items.len, .total_record_bytes = total })));
        for (items, 0..) |it, i| _ = self.session.onRecord(@splat(2), 1, i, it);
        try testing.expectEqual(.commit, std.meta.activeTag(self.session.onEnd(store, @splat(3), .{ .inventory_generation = 1, .record_count = items.len })));
    }

    fn mutate(self: *Remote, store: *broker.origin_store.Store, bytes: []const u8) !void {
        self.next_request += 1;
        try testing.expectEqual(.commit, std.meta.activeTag(self.session.onMutate(store, @splat(self.next_request), bytes)));
    }
};

/// What the participant has discovered of the remote.
const Discovered = struct {
    p: *DomainParticipantImpl,
    remote: *const Remote,

    fn participant(self: Discovered) bool {
        self.p.mu.lock();
        defer self.p.mu.unlock();
        return self.p.discovered_participants.contains(.{ .bytes = self.remote.prefix });
    }
    fn writer(self: Discovered) bool {
        self.p.mu.lock();
        defer self.p.mu.unlock();
        return self.p.discovered_writers.contains(std.mem.bytesToValue(zzdds.discovery.Guid, &self.remote.writerGuid()));
    }
    fn both(self: Discovered) bool {
        return self.participant() and self.writer();
    }
    fn writerGone(self: Discovered) bool {
        return self.participant() and !self.writer();
    }
    fn gone(self: Discovered) bool {
        return !self.participant() and !self.writer();
    }
};

test "a participant discovers through the broker's view what it cannot discover directly, and loses it with the view" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    const held = try fx.admit(16);
    defer fx.deinit();
    var remote: Remote = undefined;
    remote.init(test_domain.get());
    defer remote.deinit();
    const discovered: Discovered = .{ .p = fx.p, .remote = &remote };
    try driveUntil(&fx.mp, held, Held.hasParticipant);

    // Its participant and writer, from the broker alone.
    try remote.inventory(&held.server.store, &.{ try remote.participantRecord(), try remote.writerRecord() });
    try driveUntil(&fx.mp, discovered, Discovered.both);

    // The origin removes its writer: lost.
    try remote.mutate(&held.server.store, try remote.writerRemoval());
    try driveUntil(&fx.mp, discovered, Discovered.writerGone);

    // The origin's session ends: its participant goes with the view.
    held.server.store.withdraw(remote.session.identity);
    try driveUntil(&fx.mp, discovered, Discovered.gone);
}

/// The participant's broker client status.
const Status = struct {
    client: *broker.participant_client.Client,

    fn synchronized(self: Status) bool {
        const s = self.client.currentStatus();
        return s.view_complete and s.pending_local_records == 0 and s.phase == .synchronizing;
    }
    fn ready(self: Status) bool {
        return self.client.currentStatus().ready;
    }
};

test "READY waits for a freshness marker on the installed view" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var gate: MarkerGate = .{};
    gate.blocked.store(true, .release);
    var fx: OriginFixture = undefined;
    try fx.init(.{ .gate = &gate });
    const held = try fx.admit(16);
    defer fx.deinit();
    const status: Status = .{ .client = fx.p.broker_client.? };
    // The view installed and the inventory committed, but its marker lost.
    try driveUntil(&fx.mp, held, Held.hasParticipant);
    try driveUntil(&fx.mp, status, Status.synchronized);
    try driveUntil(&fx.mp, &gate, MarkerGate.hasDropped);
    try testing.expect(!status.ready());
    // Once markers pass, it is.
    gate.blocked.store(false, .release);
    try driveUntil(&fx.mp, status, Status.ready);
}

test "a participant joining while a freshness query waits wants another, which waits for the first" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var gate: MarkerGate = .{ .operation = .freshness_query };
    gate.blocked.store(true, .release);
    var fx: OriginFixture = undefined;
    try fx.init(.{ .client_gate = &gate });
    const held = try fx.admit(16);
    defer fx.deinit();
    const client = fx.p.broker_client.?;
    // The view's first query is lost on its way to the broker.
    try driveUntil(&fx.mp, held, Held.hasParticipant);
    try driveUntil(&fx.mp, &gate, MarkerGate.hasDropped);
    // A participant joins the view meanwhile: another query is wanted, and
    // waits for the first's marker or timeout, so the client's turns do not
    // come at once.
    var remote: Remote = undefined;
    remote.init(test_domain.get());
    defer remote.deinit();
    try remote.inventory(&held.server.store, &.{try remote.participantRecord()});
    try driveUntil(&fx.mp, client, wantsQuery);
    const waited_until = fx.mp.runtime.clock.nowNs() + 400 * std.time.ns_per_ms;
    while (fx.mp.runtime.clock.nowNs() < waited_until) try fx.mp.drive(50 * std.time.ns_per_ms);
    try testing.expect(client.query != null and client.query_due != null);
    try testing.expect(client.nextWake().? > fx.mp.runtime.clock.nowNs());
    // Once queries pass, it is READY, and the participant discovered.
    gate.blocked.store(false, .release);
    try driveUntil(&fx.mp, Status{ .client = client }, Status.ready);
    try driveUntil(&fx.mp, Discovered{ .p = fx.p, .remote = &remote }, Discovered.participant);
}

/// A MUTATE awaits its result.
fn mutating(client: *broker.participant_client.Client) bool {
    return client.upload.outstanding.count() != 0;
}

/// A query is outstanding and another wanted.
fn wantsQuery(client: *broker.participant_client.Client) bool {
    return client.query != null and client.query_due != null;
}

test "a remote participant leaves discovery when its freshness lapses, though the view holds it, and returns with a later grant" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{});
    const held = try fx.admit(16);
    defer fx.deinit();
    var remote: Remote = undefined;
    remote.init(test_domain.get());
    defer remote.deinit();
    const discovered: Discovered = .{ .p = fx.p, .remote = &remote };
    const client = fx.p.broker_client.?;
    try driveUntil(&fx.mp, held, Held.hasParticipant);
    fx.server.config.unregistered_lease_ns = 2 * sec;
    try remote.inventory(&held.server.store, &.{ try remote.participantRecord(), try remote.writerRecord() });
    try driveUntil(&fx.mp, discovered, Discovered.both);

    // Markers grant it nothing more: it lapses within its last grant, and
    // the view still holds its records.
    fx.server.config.unregistered_lease_ns = 0;
    const lapsed_by = fx.mp.runtime.clock.nowNs() + 2 * sec + 500 * std.time.ns_per_ms;
    try driveUntil(&fx.mp, discovered, Discovered.gone);
    try testing.expect(fx.mp.runtime.clock.nowNs() < lapsed_by);
    try testing.expect(client.view.installed.contains(remote.key(.participant, remote.participantGuid())));
    try testing.expect(client.view.installed.contains(remote.key(.writer, remote.writerGuid())));

    // A later marker grants it again: participant and writer return.
    fx.server.config.unregistered_lease_ns = 2 * sec;
    try driveUntil(&fx.mp, discovered, Discovered.both);
}

const serverAdmission = @import("loopback_broker.zig").serverAdmission;

const Path = enum { tcp4, udp6, tcp6 };

/// A participant with the broker at `path`'s address, on loopback, is
/// admitted by a broker that starts after it.
fn admitOver(path: Path, participant_id: u16) !void {
    if (!ManualPoll.supported) return error.SkipZigTest;
    const alloc = testing.allocator;
    const domain = test_domain.get();
    var mp: ManualPoll = undefined;
    try mp.init(alloc);
    try zzdds.runtime.default_registry.global.install(&mp.runtime);
    defer {
        zzdds.runtime.default_registry.global.clear();
        mp.deinit();
    }
    const udp = try UdpTransport.init(alloc, .{ .participant_id = participant_id, .ipv6_enabled = path == .udp6 }, domain, null);
    defer udp.deinit();
    if (path != .tcp4 and !zzdds.udp_transport.ipv6LoopbackAvailable()) return error.SkipZigTest;
    const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), domain, 1_000);
    const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, .{});
    defer {
        factory.deinit();
        disc.deinit();
    }

    const broker_port: u16 = @intCast(7400 + 250 * domain + 10 + 2 * (participant_id + 60));
    var address_buf: [48]u8 = undefined;
    const address_text = try switch (path) {
        .tcp4 => std.fmt.bufPrint(&address_buf, "tcp://127.0.0.1:{d}", .{broker_port}),
        .udp6 => std.fmt.bufPrint(&address_buf, "udp://[::1]:{d}", .{broker_port}),
        .tcp6 => std.fmt.bufPrint(&address_buf, "tcp://[::1]:{d}", .{broker_port}),
    };
    const addresses = [_]config_mod.BrokerAddress{try config_mod.BrokerAddress.parse(address_text)};
    var config = config_mod.Config{};
    config.discovery.broker.enabled = true;
    config.discovery.broker.addresses = &addresses;
    config.discovery.broker.bootstrap.attempt_timeout_ms = 1_000;
    config.discovery.broker.bootstrap.retry_min_delay_ms = 50;
    config.discovery.broker.bootstrap.retry_max_delay_ms = 200;
    config.transport.udp.ipv6_enabled = path == .udp6;
    const dp = factory.createParticipantWithConfig(domain, &.{}, null, 0, config);
    try testing.expect(dp.ptr != nil.NIL_PTR);
    defer _ = factory.toDDSFactory().delete_participant(dp);
    const p: *DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    const client = p.broker_client orelse return error.NoBrokerClient;
    const rt = p.runtime.?;

    var server_udp: ?*UdpTransport = null;
    defer if (server_udp) |t| t.deinit();
    var server_tcp: ?*TcpTransport = null;
    defer if (server_tcp) |t| t.deinit();
    const sample = try serverSample(alloc, domain);
    defer alloc.free(sample);
    var admitted: Admitted = .{};
    var server: ?*ServerDriver = null;
    defer if (server) |sv| {
        sv.stop();
        sv.destroy();
    };
    const serving: Serving = .{ .path = path, .port = broker_port, .rt = rt, .sample = sample, .admitted = &admitted };
    server = try serving.start(&server_udp, &server_tcp);

    try driveUntil(&mp, client, established);
    try testing.expectEqual(@as(u32, 1), admitted.count.load(.acquire));
    // Its VIEW_REQUEST on the session's CONTROL stream confirms ACCEPT.
    try driveUntil(&mp, &admitted, Admitted.wasConfirmed);
    // A TCP client has a transport of its own, apart from user data.
    try testing.expectEqual(path != .udp6, client.tcp != null);
    if (path != .tcp4) return;

    // The broker goes, and its end of the connection with it: the
    // participant backs off with TRANSPORT_FAILURE, never FAILED, and a
    // broker serving again admits it afresh, over another connection.
    server.?.stop();
    server.?.destroy();
    server = null;
    server_tcp.?.deinit();
    server_tcp = null;
    const LostPath = struct {
        fn done(q: *DomainParticipantImpl) bool {
            const st = q.discoveryStatus();
            return !st.has_session and st.failure == .transport_failure;
        }
    };
    try driveUntil(&mp, p, LostPath.done);
    try testing.expect(p.discoveryStatus().phase != .failed);
    try testing.expectEqual(.path_closed, client.driver.client.failure);
    admitted = .{};
    server = try serving.start(&server_udp, &server_tcp);
    try driveUntil(&mp, &admitted, Admitted.wasConfirmed);
    try driveUntil(&mp, p, Ready.done);
}

/// A broker for `admitOver`, on its path.
const Serving = struct {
    path: Path,
    port: u16,
    rt: *zzdds.runtime.Runtime,
    sample: []const u8,
    admitted: *Admitted,

    fn start(self: Serving, udp: *?*UdpTransport, tcp: *?*TcpTransport) !*ServerDriver {
        const alloc = testing.allocator;
        const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        const transport = switch (self.path) {
            .udp6 => blk: {
                udp.* = try UdpTransport.initService(alloc, true);
                break :blk udp.*.?.transport();
            },
            .tcp4, .tcp6 => blk: {
                tcp.* = try TcpTransport.init(alloc, .{ .bind_address = if (self.path == .tcp4) "127.0.0.1" else "::1" });
                break :blk tcp.*.?.transport();
            },
        };
        try transport.attachBackend(self.rt.backend);
        const server = try ServerDriver.create(alloc, transport, self.rt, .{
            .admission = serverAdmission(test_domain.get(), self.sample),
            .local = switch (self.path) {
                .tcp4 => Locator.tcp4(.{ 127, 0, 0, 1 }, self.port),
                .udp6 => Locator.udp6(loopback6, self.port),
                .tcp6 => Locator.tcp6(loopback6, self.port),
            },
            .transport_kind = if (self.path == .udp6) .udp else .tcp,
            .on_admitted = .{ .ctx = self.admitted, .run = Admitted.run },
            .on_confirmed = .{ .ctx = self.admitted, .run = Admitted.confirm },
        });
        errdefer server.destroy();
        try server.start();
        return server;
    }
};

const Ready = struct {
    fn done(p: *DomainParticipantImpl) bool {
        return p.discoveryStatus().ready;
    }
};

/// A writer and a reader of one topic on one participant.
const LocalPair = struct {
    subscriber: DDS.Subscriber,
    dw: DDS.DataWriter,
    dr: DDS.DataReader,

    fn create(fx: *OriginFixture) !LocalPair {
        const subscriber = fx.dp.create_subscriber(.{}, null, 0);
        if (subscriber.ptr == nil.NIL_PTR) return error.NoSubscriber;
        const dw = fx.publisher.create_datawriter(fx.topic, .{}, null, 0);
        if (dw.ptr == nil.NIL_PTR) return error.NoWriter;
        const dr = subscriber.create_datareader((@as(*TopicImpl, @ptrCast(@alignCast(fx.topic.ptr)))).toTopicDescription(), .{}, null, 0);
        if (dr.ptr == nil.NIL_PTR) return error.NoReader;
        return .{ .subscriber = subscriber, .dw = dw, .dr = dr };
    }

    fn matched(self: LocalPair) bool {
        var ps = DDS.PublicationMatchedStatus{};
        var ss = DDS.SubscriptionMatchedStatus{};
        if (self.dw.vtable.get_publication_matched_status(self.dw.ptr, &ps) != DDS.RETCODE_OK) return false;
        if (self.dr.vtable.get_subscription_matched_status(self.dr.ptr, &ss) != DDS.RETCODE_OK) return false;
        return ps.current_count == 1 and ss.current_count == 1;
    }
};

test "a broker-only participant whose broker never answers matches its own writer and reader" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    // Broker-only by turning peer discovery off beside the broker.
    try fx.init(.{ .peer_discovery = false });
    defer fx.deinitUnadmitted(false);
    const pair = try LocalPair.create(&fx);
    try driveUntil(&fx.mp, pair, LocalPair.matched);
    const s = fx.p.discoveryStatus();
    try testing.expect(!s.ready and !s.has_session and s.phase != .failed);
}

test "a broker-only participant discovers peers only through the broker's view, ignoring what they announce by SPDP" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    const alloc = testing.allocator;
    const domain = test_domain.get();
    var fx: OriginFixture = undefined;
    try fx.init(.{ .broker_only = true });
    const held = try fx.admit(16);
    defer fx.deinit();
    try driveUntil(&fx.mp, Status{ .client = fx.p.broker_client.? }, Status.ready);

    // An SPDP peer that announces itself straight to the participant's
    // metatraffic port, unicast.
    const peer_udp = try UdpTransport.init(alloc, .{ .participant_id = 9, .ipv6_enabled = false }, domain, null);
    defer peer_udp.deinit();
    const peer_disc = try SpdpSedpDiscovery.init(alloc, peer_udp.transport(), domain, 1_000);
    defer peer_disc.deinit();
    const peer_factory = try DomainParticipantFactoryImpl.init(alloc, peer_udp.transport(), peer_disc.toDiscovery(), noop_security, .spec_random, .{});
    defer peer_factory.deinit();
    var seed_buf: [32]u8 = undefined;
    const seeds = [_][]const u8{try std.fmt.bufPrint(&seed_buf, "127.0.0.1:{d}", .{7400 + 250 * domain + 10 + 2 * 2})};
    var peer_config = config_mod.Config{};
    peer_config.discovery.multicast_enabled = false;
    peer_config.discovery.initial_peers = &seeds;
    const peer_dp = peer_factory.createParticipantWithConfig(domain, &.{}, null, 0, peer_config);
    try testing.expect(peer_dp.ptr != nil.NIL_PTR);
    defer _ = peer_factory.toDDSFactory().delete_participant(peer_dp);
    const peer_p: *DomainParticipantImpl = @ptrCast(@alignCast(peer_dp.ptr));
    const peer: Peer = .{ .p = fx.p, .prefix = peer_p.guid.prefix };

    // A remote participant in the broker's view is discovered.
    var remote: Remote = undefined;
    remote.init(domain);
    defer remote.deinit();
    try remote.inventory(&held.server.store, &.{try remote.participantRecord()});
    try driveUntil(&fx.mp, Discovered{ .p = fx.p, .remote = &remote }, Discovered.participant);
    // The SPDP peer, announcing all along, is not; nor does it discover the
    // participant, which announces to no one.
    const until = fx.mp.runtime.clock.nowNs() + 2 * sec;
    while (fx.mp.runtime.clock.nowNs() < until) try fx.mp.drive(100 * std.time.ns_per_ms);
    try testing.expect(!peer.discovered());
    try testing.expect(!(Peer{ .p = peer_p, .prefix = fx.p.guid.prefix }).discovered());
    // Though its announcements arrived.
    try testing.expect(fx.disc.spdp.ignored_announcements.load(.monotonic) > 0);
}

test "a broker-only participant's writer and reader made while its broker is out match all the same" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    // A short lease, so the session is lost soon.
    try fx.init(.{ .broker_only = true, .lease_duration_ms = 2_000 });
    _ = try fx.admit(16);
    defer fx.deinit();
    const client = fx.p.broker_client.?;
    try driveUntil(&fx.mp, Status{ .client = client }, Status.ready);
    // The broker goes silent; its session is lost a lease on.
    fx.silence();
    const Lost = struct {
        fn done(p: *DomainParticipantImpl) bool {
            return !p.discoveryStatus().has_session;
        }
    };
    try driveUntil(&fx.mp, fx.p, Lost.done);
    var pair = try LocalPair.create(&fx);
    try driveUntil(&fx.mp, pair, LocalPair.matched);
    // A reader deleted meanwhile unmatches, and another matches.
    try testing.expectEqual(DDS.RETCODE_OK, pair.subscriber.delete_datareader(pair.dr));
    const Unmatched = struct {
        fn done(dw: DDS.DataWriter) bool {
            var ps = DDS.PublicationMatchedStatus{};
            return dw.vtable.get_publication_matched_status(dw.ptr, &ps) == DDS.RETCODE_OK and ps.current_count == 0;
        }
    };
    try driveUntil(&fx.mp, pair.dw, Unmatched.done);
    pair.dr = pair.subscriber.create_datareader((@as(*TopicImpl, @ptrCast(@alignCast(fx.topic.ptr)))).toTopicDescription(), .{}, null, 0);
    try testing.expect(pair.dr.ptr != nil.NIL_PTR);
    try driveUntil(&fx.mp, pair, LocalPair.matched);
    try testing.expect(fx.p.discoveryStatus().phase != .failed);
}

test "a participant requesting topic candidates discovers a remote writer only while it reads the writer's topic" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{ .broker_only = true, .view = .topic_candidates });
    const held = try fx.admit(16);
    defer fx.deinit();
    try driveUntil(&fx.mp, Status{ .client = fx.p.broker_client.? }, Status.ready);
    var remote: Remote = undefined;
    remote.init(test_domain.get());
    defer remote.deinit();
    const discovered: Discovered = .{ .p = fx.p, .remote = &remote };

    // A remote writer on the participant's topic, which it does not read:
    // neither the writer nor its participant is in the view.
    try remote.inventory(&held.server.store, &.{ try remote.participantRecord(), try remote.writerRecord() });
    const until = fx.mp.runtime.clock.nowNs() + sec;
    while (fx.mp.runtime.clock.nowNs() < until) try fx.mp.drive(100 * std.time.ns_per_ms);
    try testing.expect(!discovered.participant());

    // A reader on the topic brings both.
    const subscriber = fx.dp.create_subscriber(.{}, null, 0);
    try testing.expect(subscriber.ptr != nil.NIL_PTR);
    const dr = subscriber.create_datareader((@as(*TopicImpl, @ptrCast(@alignCast(fx.topic.ptr)))).toTopicDescription(), .{}, null, 0);
    try testing.expect(dr.ptr != nil.NIL_PTR);
    try driveUntil(&fx.mp, discovered, Discovered.both);

    // Without it, both leave the view again.
    try testing.expectEqual(DDS.RETCODE_OK, subscriber.delete_datareader(dr));
    try driveUntil(&fx.mp, discovered, Discovered.gone);
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_subscriber(subscriber));
}

test "a participant requesting topic candidates from a broker that serves only the whole view is refused, without falling back" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{ .view = .topic_candidates, .server_view_modes = &.{schema.VIEW_ALL} });
    _ = try fx.admit(16);
    defer fx.deinit();
    try testing.expectEqual(DDS.RETCODE_ERROR, fx.p.waitDiscoveryReady(ten_seconds));
    const s = fx.p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.failed, s.phase);
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.incompatible, s.failure);
}

fn partitionPolicy(names: []const [*:0]const u8) DDS.PartitionQosPolicy {
    const len: u32 = @intCast(names.len);
    return .{ .name = .{ ._buffer = @constCast(names.ptr), ._length = len, ._maximum = len, ._release = false } };
}

test "a participant requesting topic/partition candidates discovers a remote writer only while its reader's partitions match the writer's" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{ .broker_only = true, .view = .topic_partition_candidates });
    const held = try fx.admit(16);
    defer fx.deinit();
    try driveUntil(&fx.mp, Status{ .client = fx.p.broker_client.? }, Status.ready);
    var remote: Remote = undefined;
    remote.init(test_domain.get());
    defer remote.deinit();
    const discovered: Discovered = .{ .p = fx.p, .remote = &remote };

    // A reader on the topic in partition "b"; the remote writer is in "a".
    const in_b = [_][*:0]const u8{"b"};
    var sub_qos = DDS.SubscriberQos{};
    sub_qos.partition = partitionPolicy(&in_b);
    const subscriber = fx.dp.create_subscriber(sub_qos, null, 0);
    try testing.expect(subscriber.ptr != nil.NIL_PTR);
    defer _ = fx.dp.delete_subscriber(subscriber);
    const dr = subscriber.create_datareader((@as(*TopicImpl, @ptrCast(@alignCast(fx.topic.ptr)))).toTopicDescription(), .{}, null, 0);
    try testing.expect(dr.ptr != nil.NIL_PTR);
    defer _ = subscriber.delete_datareader(dr);
    try remote.inventory(&held.server.store, &.{ try remote.participantRecord(), try remote.writerRecordIn(&.{"a"}) });
    const until = fx.mp.runtime.clock.nowNs() + sec;
    while (fx.mp.runtime.clock.nowNs() < until) try fx.mp.drive(100 * std.time.ns_per_ms);
    try testing.expect(!discovered.participant());

    // The subscriber moves to "a*": the writer and its participant come.
    const in_a = [_][*:0]const u8{"a*"};
    sub_qos.partition = partitionPolicy(&in_a);
    try testing.expectEqual(DDS.RETCODE_OK, subscriber.vtable.set_qos(subscriber.ptr, &sub_qos));
    try driveUntil(&fx.mp, discovered, Discovered.both);

    // The writer moves to "c": both leave the view.
    try remote.mutate(&held.server.store, try remote.writerRecordIn(&.{"c"}));
    try driveUntil(&fx.mp, discovered, Discovered.gone);
}

test "a participant requesting topic/partition candidates from a broker that serves only topic candidates is refused, without falling back" {
    if (!ManualPoll.supported) return error.SkipZigTest;
    var fx: OriginFixture = undefined;
    try fx.init(.{ .view = .topic_partition_candidates, .server_view_modes = &.{ schema.VIEW_ALL, schema.VIEW_TOPIC_CANDIDATES } });
    _ = try fx.admit(16);
    defer fx.deinit();
    try testing.expectEqual(DDS.RETCODE_ERROR, fx.p.waitDiscoveryReady(ten_seconds));
    const s = fx.p.discoveryStatus();
    try testing.expectEqual(zzdds.broker.discovery_status.Phase.failed, s.phase);
    try testing.expectEqual(zzdds.broker.discovery_status.Failure.incompatible, s.failure);
}

test "a participant with the broker at a TCP address is admitted and confirms it over a connection of its own" {
    try admitOver(.tcp4, 3);
}

test "a participant with the broker at an IPv6 UDP address is admitted from its metatraffic port" {
    try admitOver(.udp6, 4);
}

test "a participant with the broker at an IPv6 TCP address is admitted" {
    try admitOver(.tcp6, 5);
}

/// An ordinary participant's SPDP sample for `domain`.
fn ordinarySample(alloc: std.mem.Allocator, domain: u32, prefix: zzdds.discovery.GuidPrefix) ![]u8 {
    const ann: zzdds.discovery.ParticipantAnnouncement = .{
        .guid = .{ .prefix = prefix, .entity_id = zzdds.discovery.EntityIds.participant },
        .domain_id = domain,
        .name = "peer",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    return zzdds.spdp_discovery.encodeSpdpParticipant(alloc, &ann);
}

const Peer = struct {
    p: *DomainParticipantImpl,
    prefix: zzdds.discovery.GuidPrefix,

    fn discovered(self: Peer) bool {
        self.p.mu.lock();
        defer self.p.mu.unlock();
        return self.p.discovered_participants.contains(self.prefix);
    }
};

fn established(client: *broker.participant_client.Client) bool {
    return client.established.load(.acquire);
}

/// Drives the runtime until `done`, for at most about ten seconds.
/// Drives until `done`, for at most 10 s on the runtime's clock: traffic
/// wakes each drive early, so a count of drives is no measure of time.
fn driveUntil(mp: *ManualPoll, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
    const until = mp.runtime.clock.nowNs() + 10 * sec;
    while (!done(ctx)) {
        if (mp.runtime.clock.nowNs() >= until) return error.Timeout;
        try mp.drive(50 * std.time.ns_per_ms);
    }
}

test "a participant without IPv6 is not created with the broker at an IPv6 UDP address" {
    const alloc = testing.allocator;
    const domain = test_domain.get();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 6, .ipv6_enabled = false }, domain, null);
    defer udp.deinit();
    const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), domain, 1_000);
    const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, .{});
    defer {
        factory.deinit();
        disc.deinit();
    }
    const addresses = [_]config_mod.BrokerAddress{try config_mod.BrokerAddress.parse("udp://[::1]:7400")};
    var config = config_mod.Config{};
    config.discovery.broker.enabled = true;
    config.discovery.broker.addresses = &addresses;
    config.transport.udp.ipv6_enabled = false;
    // Its metatraffic port has no IPv6 socket for the request to leave from.
    const dp = factory.createParticipantWithConfig(domain, &.{}, null, 0, config);
    defer if (dp.ptr != nil.NIL_PTR) {
        _ = factory.toDDSFactory().delete_participant(dp);
    };
    try testing.expect(dp.ptr == nil.NIL_PTR);
}

test "a participant whose SPDP sample cannot fit the broker request in the UDP payload budget, or the TCP sample limit, is not created" {
    const alloc = testing.allocator;
    const domain = test_domain.get();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 2, .ipv6_enabled = false }, domain, null);
    defer udp.deinit();
    const disc = try SpdpSedpDiscovery.init(alloc, udp.transport(), domain, 1_000);
    const factory = try DomainParticipantFactoryImpl.init(alloc, udp.transport(), disc.toDiscovery(), noop_security, .spec_random, .{});
    defer {
        factory.deinit();
        disc.deinit();
    }
    const addresses = [_]config_mod.BrokerAddress{try config_mod.BrokerAddress.parse("udp://127.0.0.1:7400")};
    var config = config_mod.Config{};
    config.discovery.broker.enabled = true;
    config.discovery.broker.addresses = &addresses;
    var user_data: [2048]u8 = @splat(0xab);
    var qos = DDS.DomainParticipantQos{};
    qos.user_data.value = .{ ._buffer = &user_data, ._length = user_data.len, ._maximum = user_data.len, ._release = false };
    const dp = factory.createParticipantWithConfig(domain, &qos, null, 0, config);
    defer if (dp.ptr != nil.NIL_PTR) {
        _ = factory.toDDSFactory().delete_participant(dp);
    };
    try testing.expect(dp.ptr == nil.NIL_PTR);

    // A larger budget carries it.
    config.discovery.broker.bootstrap.udp_payload_limit_bytes = 4096;
    const fits = factory.createParticipantWithConfig(domain, &qos, null, 0, config);
    try testing.expect(fits.ptr != nil.NIL_PTR);
    try testing.expectEqual(DDS.RETCODE_OK, factory.toDDSFactory().delete_participant(fits));

    // Over TCP, the sample limit bounds it instead.
    const tcp_addresses = [_]config_mod.BrokerAddress{try config_mod.BrokerAddress.parse("tcp://127.0.0.1:7400")};
    config.discovery.broker.addresses = &tcp_addresses;
    config.discovery.broker.bootstrap.tcp_sample_limit_bytes = 2048;
    const over = factory.createParticipantWithConfig(domain, &qos, null, 0, config);
    defer if (over.ptr != nil.NIL_PTR) {
        _ = factory.toDDSFactory().delete_participant(over);
    };
    try testing.expect(over.ptr == nil.NIL_PTR);
    config.discovery.broker.bootstrap.tcp_sample_limit_bytes = null;
    const within = factory.createParticipantWithConfig(domain, &qos, null, 0, config);
    try testing.expect(within.ptr != nil.NIL_PTR);
    try testing.expectEqual(DDS.RETCODE_OK, factory.toDDSFactory().delete_participant(within));
}
