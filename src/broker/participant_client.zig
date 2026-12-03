//! A participant's broker client: from its resolved broker configuration,
//! the service capabilities its SPDP announcement carries and the bootstrap
//! driver that takes it to ACCEPT and confirms it on the session's CONTROL
//! stream (protocol.md "SPDP-based broker service establishment" and
//! "Establishment ordering"). Nothing past that runs yet: no inventory,
//! view or readiness.

const std = @import("std");
const wire = @import("wire.zig");
const intro = @import("introduction.zig");
const bootstrap = @import("bootstrap_rtps.zig");
const driver_mod = @import("bootstrap_driver.zig");
const established = @import("established.zig");
const writer_sm = @import("../rtps/writer_sm.zig");
const client_admission = @import("client_admission.zig");
const config_mod = @import("../config/schema.zig");
const tr = @import("../transport/interface.zig");
const runtime_mod = @import("../runtime/core.zig");
const guid_gen = @import("../util/guid_gen.zig");
const log_mod = @import("../log.zig");
const TcpTransport = @import("../transport/tcp.zig").TcpTransport;

const schema = wire.schema;
const Locator = tr.Locator;
const ClientDriver = driver_mod.ClientDriver;

/// Why a broker configuration cannot run yet, or null when it can: one
/// address, UDP or TCP, IPv4 or IPv6; the whole view; and no startup wait,
/// since readiness needs synchronization, which comes later.
pub fn unsupported(broker: *const config_mod.BrokerConfig) ?[]const u8 {
    if (broker.addresses.len != 1) return "only one broker address is implemented";
    if (broker.view != .all) return "only the whole broker view is implemented";
    if (broker.startup != .allow_degraded) return "a broker startup wait needs readiness, which is not implemented";
    return null;
}

pub const capability_parameter_capacity = 128;

/// The SPDP parameter announcing this participant as a broker discovery
/// client, little endian, written into `buf`.
pub fn capabilityParameter(buf: *[capability_parameter_capacity]u8) []const u8 {
    var caps: schema.ServiceCapabilities = .{ .descriptor_version = intro.descriptor_version };
    var service: schema.ServiceDescriptor = .{
        .service_kind = intro.broker_discovery,
        .roles = schema.ROLE_CLIENT,
        .introduction_writer = intro.introduction_writer,
        .introduction_reader = intro.introduction_reader,
    };
    service.versions.appendAssumeCapacity(.{ .major_version = wire.major_version, .minimum_minor = 0, .maximum_minor = wire.baseline_minor });
    service.encodings.appendAssumeCapacity(wire.body_encoding);
    caps.services.appendAssumeCapacity(service);
    return intro.writeParameter(buf, .little, intro.pid_capabilities, caps) catch unreachable;
}

pub const Client = struct {
    alloc: std.mem.Allocator,
    driver: *ClientDriver,
    /// For a TCP broker: the client's own transport, apart from user data.
    tcp: ?*TcpTransport = null,
    /// Set once the broker's ACCEPT is validated.
    established: std.atomic.Value(bool) = .init(false),

    pub const Params = struct {
        domain_id: u32,
        domain_tag: []const u8,
        guid_prefix: [12]u8,
        /// The participant's announced SPDP payload; copied.
        sample: []const u8,
        /// The participant's discovery transport, for a UDP broker.
        udp: tr.Transport,
        /// The participant's metatraffic unicast locators: a UDP request
        /// leaves from their port, on the broker address's family, so the
        /// broker's replies return to it.
        metatraffic: []const Locator,
        /// Socket options for a TCP broker's connections.
        tcp: config_mod.TcpConfig = .{},
        lease_duration_ms: u32,
        seed: ?driver_mod.Seed = null,
    };

    /// Fails for a broker configuration `unsupported` refuses, or one whose
    /// bootstrap limits are invalid; with `error.MessageTooLarge` when the
    /// directed request, `params.sample` included, cannot fit the UDP
    /// payload budget, or the sample the TCP sample limit; and with
    /// `error.NoMetatrafficPort` when the participant has no UDP
    /// metatraffic port.
    pub fn create(alloc: std.mem.Allocator, rt: *runtime_mod.Runtime, broker: *const config_mod.BrokerConfig, params: Params) !*Client {
        if (unsupported(broker) != null) return error.UnsupportedBrokerConfig;
        const limits = try broker.bootstrap.resolve();
        const address = broker.addresses[0];
        const ms = std.time.ns_per_ms;
        const attempt_ns = @as(u64, limits.attempt_timeout_ms) * ms;
        // UDP: the largest Frame a reply can carry in one datagram. TCP:
        // the sample limit bounds the Frames as well.
        const max_frame: u32 = switch (address.transport) {
            .udp => limits.udp_payload_limit_bytes - @as(u32, bootstrap.introduction_overhead),
            .tcp => limits.tcp_sample_limit_bytes,
        };
        if (address.transport == .tcp and params.sample.len > limits.tcp_sample_limit_bytes) return error.MessageTooLarge;
        const local: Locator = switch (address.transport) {
            .udp => try metatrafficLocal(params.metatraffic, address),
            // Its listen socket only registers the driver for its
            // connection's frames: nothing is announced or dialled to it.
            .tcp => switch (address.ip) {
                .ip4 => Locator.tcp4(.{ 127, 0, 0, 1 }, 0),
                .ip6 => Locator.tcp6(loopback6, 0),
            },
        };
        var incarnation: schema.Id128 = undefined;
        guid_gen.fillOsRandom(&incarnation);

        const self = try alloc.create(Client);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .driver = undefined };
        const transport: tr.Transport = switch (address.transport) {
            .udp => params.udp,
            .tcp => blk: {
                var tcp_config = params.tcp;
                tcp_config.bind_address = if (address.ip == .ip4) "127.0.0.1" else "::1";
                // A broker connection is its own session: never reused by
                // host (protocol.md "Transport and channel requirements").
                tcp_config.reuse_connection_by_host = false;
                const tcp = try TcpTransport.init(alloc, tcp_config);
                errdefer tcp.deinit();
                try tcp.transport().attachBackend(rt.backend);
                self.tcp = tcp;
                break :blk tcp.transport();
            },
        };
        errdefer if (self.tcp) |t| t.deinit();
        self.driver = try ClientDriver.create(alloc, transport, rt, .{
            .admission = .{
                .transport = switch (address.transport) {
                    .udp => .udp,
                    .tcp => .tcp,
                },
                .domain_id = params.domain_id,
                .domain_tag = params.domain_tag,
                .guid_prefix = params.guid_prefix,
                .incarnation_id = incarnation,
                .client_sample = params.sample,
                .view_mode = schema.VIEW_ALL,
                .receive_limits = .{ .maximum_frame_bytes = max_frame },
                .requested_lease_ns = @as(u64, params.lease_duration_ms) * ms,
                // Resent four times within an attempt.
                .retransmit_ns = @max(attempt_ns / 4, ms),
                .attempt_timeout_ns = attempt_ns,
                .retry_min_ns = @as(u64, limits.retry_min_delay_ms) * ms,
                .retry_max_ns = @as(u64, limits.retry_max_delay_ms) * ms,
            },
            .local = local,
            .broker = brokerLocator(address),
            .max_frame_bytes = max_frame,
            // UDP bootstrap is unfragmented: every message sent fits one
            // datagram.
            .max_message_bytes = if (address.transport == .udp) limits.udp_payload_limit_bytes else null,
            // Established messages fit a datagram too, in fragments.
            .fragment_size = switch (address.transport) {
                .udp => @intCast(@min(limits.udp_payload_limit_bytes -| established.message_overhead, std.math.maxInt(u16))),
                .tcp => writer_sm.DEFAULT_FRAG_SIZE,
            },
            .on_established = .{ .ctx = self, .run = onEstablished },
            .seed = params.seed,
        });
        return self;
    }

    /// Starts the first attempt. For a UDP broker, discovery must already
    /// listen on the metatraffic port.
    pub fn start(self: *Client) !void {
        try self.driver.start();
    }

    /// Not from the driver's own context. A TCP client's transport closes
    /// here too, so that nothing it receives reaches the driver after.
    pub fn stop(self: *Client) void {
        self.driver.stop();
        if (self.tcp) |t| t.deinit();
        self.tcp = null;
    }

    pub fn destroy(self: *Client) void {
        self.driver.destroy();
        self.alloc.destroy(self);
    }

    fn onEstablished(ctx: *anyopaque, session: *const client_admission.Session) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        _ = session;
        self.established.store(true, .release);
        log_mod.dcps.info("participant: admitted by the broker", .{});
    }
};

const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

fn brokerLocator(address: config_mod.BrokerAddress) Locator {
    return switch (address.transport) {
        .udp => switch (address.ip) {
            .ip4 => |a| Locator.udp4(a.bytes, a.port),
            .ip6 => |a| Locator.udp6(a.bytes, a.port),
        },
        .tcp => switch (address.ip) {
            .ip4 => |a| Locator.tcp4(a.bytes, a.port),
            .ip6 => |a| Locator.tcp6(a.bytes, a.port),
        },
    };
}

/// The wildcard of the UDP broker address's family on the metatraffic port,
/// which both families share. A participant may announce no IPv6 locator
/// and still have a socket there for ::1, which is not announced.
fn metatrafficLocal(metatraffic: []const Locator, address: config_mod.BrokerAddress) error{NoMetatrafficPort}!Locator {
    const port = for (metatraffic) |loc| switch (loc) {
        .udp_v4 => |u| break u.port,
        .udp_v6 => |u| break u.port,
        else => {},
    } else return error.NoMetatrafficPort;
    return switch (address.ip) {
        .ip4 => Locator.udp4(.{ 0, 0, 0, 0 }, port),
        .ip6 => Locator.udp6(@splat(0), port),
    };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "one address of either transport and family, the whole view and no startup wait run yet" {
    const udp = try config_mod.BrokerAddress.parse("udp://192.0.2.1:7400");
    const tcp = try config_mod.BrokerAddress.parse("tcp://192.0.2.1:7400");
    const v6 = try config_mod.BrokerAddress.parse("udp://[2001:db8::1]:7400");
    for ([_]config_mod.BrokerAddress{ udp, tcp, v6 }) |a| {
        const broker: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{a} };
        try testing.expectEqual(null, unsupported(&broker));
    }

    const cases = [_]config_mod.BrokerConfig{
        .{ .enabled = true },
        .{ .enabled = true, .addresses = &.{ udp, tcp } },
        .{ .enabled = true, .addresses = &.{udp}, .view = .topic_candidates },
        .{ .enabled = true, .addresses = &.{udp}, .view = .topic_partition_candidates },
        .{ .enabled = true, .addresses = &.{udp}, .startup = .require_ready },
    };
    for (&cases) |*c| try testing.expect(unsupported(c) != null);
}

test "a broker address names its transport and family; a UDP request leaves from the metatraffic port on its family" {
    const udp4 = try config_mod.BrokerAddress.parse("udp://192.0.2.1:7400");
    const udp6 = try config_mod.BrokerAddress.parse("udp://[2001:db8::1]:7401");
    const tcp4 = try config_mod.BrokerAddress.parse("tcp://192.0.2.1:7402");
    const tcp6 = try config_mod.BrokerAddress.parse("tcp://[2001:db8::1]:7403");
    const db8: [16]u8 = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try testing.expectEqual(Locator.udp4(.{ 192, 0, 2, 1 }, 7400), brokerLocator(udp4));
    try testing.expectEqual(Locator.udp6(db8, 7401), brokerLocator(udp6));
    try testing.expectEqual(Locator.tcp4(.{ 192, 0, 2, 1 }, 7402), brokerLocator(tcp4));
    try testing.expectEqual(Locator.tcp6(db8, 7403), brokerLocator(tcp6));

    // Either family's locator names the port.
    const v4_only = [_]Locator{ Locator.tcp4(.{ 10, 0, 0, 1 }, 7000), Locator.udp4(.{ 10, 0, 0, 1 }, 7410) };
    const v6_only = [_]Locator{Locator.udp6(db8, 7410)};
    for ([_][]const Locator{ &v4_only, &v6_only }) |meta| {
        try testing.expectEqual(Locator.udp4(.{ 0, 0, 0, 0 }, 7410), try metatrafficLocal(meta, udp4));
        try testing.expectEqual(Locator.udp6(@splat(0), 7410), try metatrafficLocal(meta, udp6));
    }
    try testing.expectError(error.NoMetatrafficPort, metatrafficLocal(v4_only[0..1], udp4));
}

test "the capability parameter announces a broker discovery client the broker can parse" {
    var buf: [capability_parameter_capacity]u8 = undefined;
    const param = capabilityParameter(&buf);
    // As SPDP's list carries it, before the sentinel.
    var list: [capability_parameter_capacity + 4]u8 = undefined;
    @memcpy(list[0..param.len], param);
    @memcpy(list[param.len..][0..4], &[_]u8{ 1, 0, 0, 0 });
    var caps: schema.ServiceCapabilities = .{};
    const found = (try intro.findParameter(list[0 .. param.len + 4], .little, intro.pid_capabilities)) orelse return error.NotFound;
    try found.decode(schema.ServiceCapabilities, &caps);
    try intro.validateCapabilities(&caps);
    const service = intro.findService(&caps, intro.broker_discovery) orelse return error.NotFound;
    try testing.expectEqual(schema.ROLE_CLIENT, service.roles);
    try testing.expectEqualSlices(u16, &.{wire.body_encoding}, service.encodings.slice());
}
