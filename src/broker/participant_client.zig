//! A participant's broker client: from its resolved broker configuration,
//! the service capabilities its SPDP announcement carries and the bootstrap
//! driver that takes it to ACCEPT (protocol.md "SPDP-based broker service
//! establishment"). Nothing past ACCEPT runs yet: no established
//! endpoints, inventory, view or readiness.

const std = @import("std");
const wire = @import("wire.zig");
const intro = @import("introduction.zig");
const bootstrap = @import("bootstrap_rtps.zig");
const driver_mod = @import("bootstrap_driver.zig");
const client_admission = @import("client_admission.zig");
const config_mod = @import("../config/schema.zig");
const tr = @import("../transport/interface.zig");
const runtime_mod = @import("../runtime/core.zig");
const guid_gen = @import("../util/guid_gen.zig");
const log_mod = @import("../log.zig");

const schema = wire.schema;
const Locator = tr.Locator;
const ClientDriver = driver_mod.ClientDriver;

/// Why a broker configuration cannot run yet, or null when it can: one
/// IPv4 UDP address, the whole view, and no startup wait, since readiness
/// needs synchronization, which comes later.
pub fn unsupported(broker: *const config_mod.BrokerConfig) ?[]const u8 {
    if (broker.addresses.len != 1) return "only one broker address is implemented";
    const address = broker.addresses[0];
    if (address.transport != .udp) return "only UDP broker addresses are implemented";
    if (address.ip != .ip4) return "only IPv4 broker addresses are implemented";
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
    /// Set once the broker's ACCEPT is validated.
    established: std.atomic.Value(bool) = .init(false),

    pub const Params = struct {
        domain_id: u32,
        domain_tag: []const u8,
        guid_prefix: [12]u8,
        /// The participant's announced SPDP payload; copied.
        sample: []const u8,
        /// The participant's metatraffic unicast port: the request leaves
        /// from it, so the broker's replies return to it.
        metatraffic_port: u16,
        lease_duration_ms: u32,
        seed: ?driver_mod.Seed = null,
    };

    /// Fails for a broker configuration `unsupported` refuses, or one whose
    /// bootstrap limits are invalid, and with `error.MessageTooLarge` when
    /// the directed request, `params.sample` included, cannot fit the UDP
    /// payload budget.
    pub fn create(alloc: std.mem.Allocator, transport: tr.Transport, rt: *runtime_mod.Runtime, broker: *const config_mod.BrokerConfig, params: Params) !*Client {
        if (unsupported(broker) != null) return error.UnsupportedBrokerConfig;
        const limits = try broker.bootstrap.resolve();
        const ms = std.time.ns_per_ms;
        const attempt_ns = @as(u64, limits.attempt_timeout_ms) * ms;
        // The largest Frame a reply can carry in one datagram.
        const max_frame: u32 = limits.udp_payload_limit_bytes - @as(u32, bootstrap.introduction_overhead);
        var incarnation: schema.Id128 = undefined;
        guid_gen.fillOsRandom(&incarnation);

        const self = try alloc.create(Client);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .driver = undefined };
        self.driver = try ClientDriver.create(alloc, transport, rt, .{
            .admission = .{
                .transport = .udp,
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
            .local = Locator.udp4(.{ 0, 0, 0, 0 }, params.metatraffic_port),
            .broker = brokerLocator(broker.addresses[0]),
            .max_frame_bytes = max_frame,
            // Bootstrap is unfragmented: every message sent fits one datagram.
            .max_message_bytes = limits.udp_payload_limit_bytes,
            .on_established = .{ .ctx = self, .run = onEstablished },
            .seed = params.seed,
        });
        return self;
    }

    /// Starts the first attempt. Discovery must already listen on the
    /// metatraffic port.
    pub fn start(self: *Client) !void {
        try self.driver.start();
    }

    /// Not from the driver's own context.
    pub fn stop(self: *Client) void {
        self.driver.stop();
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

fn brokerLocator(address: config_mod.BrokerAddress) Locator {
    const ip4 = address.ip.ip4;
    return Locator.udp4(ip4.bytes, ip4.port);
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "only one IPv4 UDP address, the whole view and no startup wait run yet" {
    const udp = try config_mod.BrokerAddress.parse("udp://192.0.2.1:7400");
    const tcp = try config_mod.BrokerAddress.parse("tcp://192.0.2.1:7400");
    const v6 = try config_mod.BrokerAddress.parse("udp://[2001:db8::1]:7400");
    var broker: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{udp} };
    try testing.expectEqual(null, unsupported(&broker));

    const cases = [_]config_mod.BrokerConfig{
        .{ .enabled = true },
        .{ .enabled = true, .addresses = &.{ udp, udp } },
        .{ .enabled = true, .addresses = &.{tcp} },
        .{ .enabled = true, .addresses = &.{v6} },
        .{ .enabled = true, .addresses = &.{udp}, .view = .topic_candidates },
        .{ .enabled = true, .addresses = &.{udp}, .view = .topic_partition_candidates },
        .{ .enabled = true, .addresses = &.{udp}, .startup = .require_ready },
    };
    for (&cases) |*c| try testing.expect(unsupported(c) != null);
    broker.addresses = &.{udp};
    try testing.expectEqual(Locator.udp4(.{ 192, 0, 2, 1 }, 7400), brokerLocator(broker.addresses[0]));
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
