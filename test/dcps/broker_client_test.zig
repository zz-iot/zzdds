//! A participant with the broker enabled beside SPDP is admitted by a broker
//! over UDP loopback, from its metatraffic port, while ordinary discovery
//! runs on.

const std = @import("std");
const test_domain = @import("test_domain");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const testing = std.testing;
const UdpTransport = zzdds.udp_transport.UdpTransport;
const SpdpSedpDiscovery = zzdds.combined_discovery.SpdpSedpDiscovery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const config_mod = zzdds.config;
const broker = zzdds.broker;
const schema = broker.wire.schema;
const intro = broker.introduction;
const ServerDriver = broker.bootstrap_driver.ServerDriver;
const Locator = zzdds.transport.Locator;
const ManualPoll = zzdds.runtime.testing.ManualPoll;
const noop_security = zzdds.noop_security.noop_security_plugins;
const nil = zzdds.dcps;

const sec = std.time.ns_per_s;

/// A broker service's SPDP sample for `domain`.
fn serverSample(alloc: std.mem.Allocator, domain: u32) ![]u8 {
    var caps: schema.ServiceCapabilities = .{ .descriptor_version = intro.descriptor_version };
    var service: schema.ServiceDescriptor = .{
        .service_kind = intro.broker_discovery,
        .roles = schema.ROLE_SERVER,
        .introduction_writer = intro.introduction_writer,
        .introduction_reader = intro.introduction_reader,
    };
    service.versions.appendAssumeCapacity(.{ .major_version = broker.wire.major_version, .minimum_minor = 0, .maximum_minor = broker.wire.baseline_minor });
    service.encodings.appendAssumeCapacity(broker.wire.body_encoding);
    caps.services.appendAssumeCapacity(service);
    var param_buf: [128]u8 = undefined;
    const param = try intro.writeParameter(&param_buf, .little, intro.pid_capabilities, caps);
    const ann: zzdds.discovery.ParticipantAnnouncement = .{
        .guid = .{ .prefix = .{ .bytes = @splat(0x5b) }, .entity_id = zzdds.discovery.EntityIds.participant },
        .domain_id = domain,
        .name = "broker",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .service_parameters = param,
    };
    return zzdds.spdp_discovery.encodeSpdpParticipant(alloc, &ann);
}

const Admitted = struct {
    count: std.atomic.Value(u32) = .init(0),

    fn run(ctx: *anyopaque, _: broker.server_admission.Token) void {
        const self: *Admitted = @ptrCast(@alignCast(ctx));
        _ = self.count.fetchAdd(1, .release);
    }
};

test "a participant with the broker beside SPDP is admitted by the broker over UDP, and does not discover it as a peer" {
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
        .admission = .{
            .domain_id = domain,
            .domain_tag = "",
            .server_sample = sample,
            .receive_limits = .{ .maximum_frame_bytes = 8192 },
            .min_lease_ns = 1 * sec,
            .max_lease_ns = 30 * sec,
            .establishment_timeout_ns = 5 * sec,
            .admission_retry_window_ns = 2 * sec,
            .cookie_lifetime_ns = 1 * sec,
            .introduction_lifetime_ns = 3 * sec,
            .max_reply_frame_bytes = 1200,
            .reply_overhead_bytes = 0,
            .max_pending = 4,
            .max_introductions = 4,
            .max_registrations = 4,
        },
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, broker_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &admitted, .run = Admitted.run },
    });
    defer server.destroy();
    try server.start();
    defer server.stop();

    try driveUntil(&mp, client, established);
    try testing.expectEqual(@as(u32, 1), admitted.count.load(.acquire));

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
fn driveUntil(mp: *ManualPoll, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
    for (0..200) |_| {
        if (done(ctx)) return;
        try mp.drive(50 * std.time.ns_per_ms);
    }
    if (!done(ctx)) return error.Timeout;
}

test "a participant whose SPDP sample cannot fit the broker request in the UDP payload budget is not created" {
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
}
