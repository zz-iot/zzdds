//! One hosted discovery broker for DCPS loopback tests.
const std = @import("std");
const zzdds = @import("zzdds");
const test_domain = @import("test_domain");
const ServerDriver = zzdds.broker.bootstrap_driver.ServerDriver;
const UdpTransport = zzdds.udp_transport.UdpTransport;
const sec = std.time.ns_per_s;
const alloc = std.testing.allocator;
const Self = @This();

udp: *UdpTransport,
server: *ServerDriver,
rt: *zzdds.runtime.Runtime,
addresses: [1]zzdds.config.BrokerAddress,

pub fn init() !Self {
    const domain = test_domain.get();
    const port: u16 = @intCast(7400 + 250 * domain + 10 + 2 * 90);
    var buf: [32]u8 = undefined;
    const address = try zzdds.config.BrokerAddress.parse(try std.fmt.bufPrint(&buf, "udp://127.0.0.1:{d}", .{port}));
    const rt = try zzdds.runtime.default_registry.global.acquire();
    errdefer release(rt);
    const udp = try UdpTransport.initService(alloc, false);
    errdefer udp.deinit();
    try udp.transport().attachBackend(rt.backend);
    const sample = try zzdds.broker.service.sample(alloc, domain, "", .{ .bytes = @splat(0x5b) });
    defer alloc.free(sample);
    const server = try ServerDriver.create(alloc, udp.transport(), rt, .{
        .admission = serverAdmission(domain, sample),
        .local = zzdds.broker.participant_client.brokerLocator(address),
        .transport_kind = .udp,
    });
    errdefer server.destroy();
    try server.start();
    return .{ .udp = udp, .server = server, .rt = rt, .addresses = .{address} };
}

pub fn config(self: *const Self) zzdds.config.Config {
    return .{ .discovery = .{
        .kind = .broker,
        .broker = .{ .addresses = &self.addresses, .startup = .require_ready },
    } };
}

fn release(rt: *zzdds.runtime.Runtime) void {
    rt.releaseOwner();
    zzdds.runtime.default_registry.global.reap(true);
}

pub fn deinit(self: *Self) void {
    self.server.stop();
    self.server.destroy();
    self.udp.deinit();
    release(self.rt);
}

pub fn serverAdmission(domain: u32, sample: []const u8) @FieldType(ServerDriver.Config, "admission") {
    return .{
        .domain_id = domain,
        .domain_tag = "",
        .server_sample = sample,
        .receive_limits = .{ .maximum_frame_bytes = 8192, .maximum_records = 16, .maximum_record_bytes = 4096, .maximum_inventory_bytes = 65536 },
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
    };
}
