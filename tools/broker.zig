//! Standalone discovery broker. One authority, domain and listener per process.
const std = @import("std");
const builtin = @import("builtin");
const dds = @import("zzdds");
const broker = dds.broker;
const Driver = broker.bootstrap_driver.ServerDriver;
const sec = std.time.ns_per_s;
pub const std_options: std.Options = .{ .log_level = .info };

const Config = struct {
    listen: []const u8,
    address: dds.config.BrokerAddress,
    domain_id: u32,
    domain_tag: []const u8,
    max_clients: u16,

    fn parse(t: dds.toml.Table) !Config {
        if (t.table_arrays.count() != 0) return error.UnknownSetting;
        for (t.entries.keys()) |key| {
            inline for (.{ "listen", "domain_id", "domain_tag", "max_clients" }) |allowed| {
                if (std.mem.eql(u8, key, allowed)) break;
            } else return error.UnknownSetting;
        }
        const listen = try t.getString("listen") orelse return error.MissingListen;
        const address = dds.config.BrokerAddress.parse(listen) catch return error.InvalidListen;
        switch (address.ip) {
            .ip4 => |a| if (a.bytes[0] >= 224) return error.InvalidListen,
            .ip6 => |a| if (a.bytes[0] == 0xff or std.Io.net.Ip4Address.fromIp6(a) != null) return error.InvalidListen,
        }
        const domain = std.math.cast(u32, try t.getInt("domain_id") orelse 0) orelse return error.InvalidDomain;
        const tag = try t.getString("domain_tag") orelse "";
        if (tag.len > dds.config.DomainConfig.max_tag_len or std.mem.indexOfScalar(u8, tag, 0) != null) return error.InvalidDomainTag;
        const clients = std.math.cast(u16, try t.getInt("max_clients") orelse 64) orelse return error.InvalidMaxClients;
        if (clients == 0) return error.InvalidMaxClients;
        return .{ .listen = listen, .address = address, .domain_id = domain, .domain_tag = tag, .max_clients = clients };
    }

    fn admission(self: Config, sample: []const u8) broker.server_admission.Config {
        return .{
            .domain_id = self.domain_id,
            .domain_tag = self.domain_tag,
            .server_sample = sample,
            .receive_limits = .{
                .maximum_frame_bytes = 65535,
                .maximum_records = 256,
                .maximum_record_bytes = 32768,
                .maximum_inventory_bytes = 1024 * 1024,
            },
            .min_lease_ns = sec,
            .max_lease_ns = 30 * sec,
            .establishment_timeout_ns = 5 * sec,
            .admission_retry_window_ns = 2 * sec,
            .cookie_lifetime_ns = sec,
            .introduction_lifetime_ns = 3 * sec,
            .max_reply_frame_bytes = 1232 - broker.bootstrap_rtps.introduction_overhead,
            .reply_overhead_bytes = 0,
            .max_pending = self.max_clients,
            .max_introductions = self.max_clients,
            .max_registrations = self.max_clients,
        };
    }
};

var stopping = std.atomic.Value(bool).init(false);
fn signal(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
}

extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) i32, add: i32) callconv(.winapi) i32;
fn console(control: u32) callconv(.winapi) i32 {
    if (control > 1) return 0;
    stopping.store(true, .release);
    return 1;
}

fn installHandlers() !void {
    if (builtin.os.tag == .windows) {
        if (SetConsoleCtrlHandler(console, 1) == 0) return error.ConsoleHandlerRegistrationFailed;
    } else {
        const action = std.posix.Sigaction{ .handler = .{ .handler = signal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(std.posix.SIG.INT, &action, null);
        std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    }
}

const Stats = struct {
    confirmations: u64 = 0,

    fn confirm(ctx: *anyopaque, _: broker.server_admission.Token) void {
        const self: *Stats = @ptrCast(@alignCast(ctx));
        self.confirmations +|= 1;
    }
};

fn serve(alloc: std.mem.Allocator, io: std.Io, cfg: Config) !void {
    const sample = try broker.service.sample(alloc, cfg.domain_id, cfg.domain_tag, dds.util.guid_gen.generate(.spec_random));
    defer alloc.free(sample);
    var registry: dds.runtime.default_registry.Registry = .{ .alloc = alloc };
    const rt = try registry.acquire();
    defer {
        rt.releaseOwner();
        registry.reap(true);
    }
    const addr = cfg.address;
    const local = broker.participant_client.brokerLocator(addr);
    const udp = if (addr.transport == .udp) try dds.udp_transport.UdpTransport.initService(alloc, addr.ip == .ip6) else null;
    defer if (udp) |u| u.deinit();
    // BrokerAddress already validated the literal including IPv6 brackets.
    const tcp = if (addr.transport == .tcp) blk: {
        const host = cfg.listen["tcp://".len..std.mem.lastIndexOfScalar(u8, cfg.listen, ':').?];
        break :blk try dds.tcp_transport.TcpTransport.init(alloc, .{
            .bind_address = if (addr.ip == .ip6) host[1 .. host.len - 1] else host,
        });
    } else null;
    defer if (tcp) |t| t.deinit();
    const transport = if (udp) |u| u.transport() else tcp.?.transport();
    try transport.attachBackend(rt.backend);
    var stats: Stats = .{};
    const server = try Driver.create(alloc, transport, rt, .{
        .admission = cfg.admission(sample),
        .local = local,
        .transport_kind = if (udp != null) .udp else .tcp,
        .on_confirmed = .{ .ctx = &stats, .run = Stats.confirm },
    });
    defer server.destroy();
    try server.start();
    defer {
        server.stop();
        std.log.info("zzdds-broker stopped, {d} sessions confirmed", .{stats.confirmations});
    }
    std.log.info("zzdds-broker listening on {s} domain={d} max_clients={d}", .{ cfg.listen, cfg.domain_id, cfg.max_clients });
    while (!stopping.load(.acquire)) {
        try (std.Io.Clock.Duration{ .raw = .{ .nanoseconds = 100 * std.time.ns_per_ms }, .clock = .awake }).sleep(io);
    }
}

const example = @embedFile("broker.example.toml");
const usage = "Usage: zzdds-broker --config FILE\nExample TOML:\n" ++ example;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    defer args.deinit();
    _ = args.next();
    const opt = args.next() orelse "";
    if (std.mem.eql(u8, opt, "--help")) {
        std.debug.print(usage, .{});
        return 0;
    }
    const path = args.next();
    if (!std.mem.eql(u8, opt, "--config") or path == null or args.next() != null) {
        std.debug.print(usage, .{});
        return 2;
    }
    const table = dds.toml.parseFile(arena, path.?) catch |err| {
        std.log.err("{s}: {s}", .{ path.?, @errorName(err) });
        return 2;
    };
    const cfg = Config.parse(table) catch |err| {
        std.log.err("{s}: {s}", .{ path.?, @errorName(err) });
        return 2;
    };
    try installHandlers();
    serve(init.gpa, init.io, cfg) catch |err| {
        std.log.err("cannot serve {s}: {s}", .{ cfg.listen, @errorName(err) });
        return 1;
    };
    return 0;
}

test "the installed example configures a local TCP listener" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(try dds.toml.parse(arena.allocator(), example));
    try std.testing.expectEqualStrings("tcp://127.0.0.1:7500", cfg.listen);
    try std.testing.expectEqual(0, cfg.domain_id);
    try std.testing.expectEqualStrings("", cfg.domain_tag);
}

test "broker configuration requires one explicit unicast listener" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const minimal = try Config.parse(try dds.toml.parse(a, "listen = \"udp://127.0.0.1:7500\""));
    try std.testing.expectEqual(.udp, minimal.address.transport);
    try std.testing.expectEqual(0, minimal.domain_id);
    const full = try Config.parse(try dds.toml.parse(a,
        \\listen = "tcp://[::1]:7501"
        \\domain_id = 42
        \\domain_tag = "test"
        \\max_clients = 12
    ));
    try std.testing.expectEqual(.tcp, full.address.transport);
    try std.testing.expectEqual(42, full.domain_id);
    try std.testing.expectEqualStrings("test", full.domain_tag);
    try std.testing.expectEqual(12, full.admission("").max_registrations);
    try std.testing.expectError(error.MissingListen, Config.parse(try dds.toml.parse(a, "")));
    for ([_][]const u8{ "udp://0.0.0.0:7500", "udp://239.1.1.1:7500", "tcp://[::]:7500", "tcp://localhost:7500", "tcp://127.0.0.1:0" }) |bad| {
        const text = try std.fmt.allocPrint(a, "listen = \"{s}\"", .{bad});
        try std.testing.expectError(error.InvalidListen, Config.parse(try dds.toml.parse(a, text)));
    }
    const base = "listen = \"tcp://127.0.0.1:7500\"\n";
    try std.testing.expectError(error.UnknownSetting, Config.parse(try dds.toml.parse(a, base ++ "domains = 1")));
    try std.testing.expectError(error.InvalidDomain, Config.parse(try dds.toml.parse(a, base ++ "domain_id = -1")));
    try std.testing.expectError(error.InvalidMaxClients, Config.parse(try dds.toml.parse(a, base ++ "max_clients = 0")));
}
