//! Runs broker bootstrap on a transport and a runtime: `ClientDriver` takes a
//! client from its directed SPDP request to ACCEPT, and `ServerDriver`
//! answers on the broker's side (protocol.md "SPDP-based broker service
//! establishment"). Each owns one runtime context, in which its received
//! messages and its timer run one at a time, so its state machine needs no
//! lock. Neither installs established CONTROL/STATE endpoints yet.

const std = @import("std");
const wire = @import("wire.zig");
const intro = @import("introduction.zig");
const client_admission = @import("client_admission.zig");
const server_admission = @import("server_admission.zig");
const bootstrap = @import("bootstrap_rtps.zig");
const tr = @import("../transport/interface.zig");
const QueuedReceive = @import("../transport/queued_receive.zig").QueuedReceive;
const IngressBudget = @import("../transport/ingress_budget.zig").IngressBudget;
const runtime_mod = @import("../runtime/core.zig");
const CloseLatch = @import("../runtime/close_latch.zig").CloseLatch;
const guid_gen = @import("../util/guid_gen.zig");
const GuidPrefix = @import("../rtps/guid.zig").GuidPrefix;

const Transport = tr.Transport;
const Locator = tr.Locator;
const Channel = tr.Channel;
const ReceiveHandler = tr.ReceiveHandler;
const Runtime = runtime_mod.Runtime;
const Context = runtime_mod.Context;
const Timer = runtime_mod.Timer;

pub const Seed = [std.Random.DefaultCsprng.secret_seed_length]u8;

/// Bootstrap messages are unfragmented: a datagram's worth bounds them.
const message_capacity = 2048;
const pending_limit: u32 = 64;

/// The context, timer and receive queue a driver runs on.
const Pump = struct {
    runtime: *Runtime,
    context: Context = undefined,
    latch: CloseLatch = .{},
    budget: IngressBudget = undefined,
    rx: QueuedReceive = undefined,
    timer: Timer = undefined,

    fn init(self: *Pump, alloc: std.mem.Allocator, handler: ReceiveHandler, on_timer: *const fn (*Timer, *runtime_mod.Turn) void) void {
        self.context = Context.init(self.runtime, pending_limit);
        self.context.on_closed = self.latch.hook();
        self.budget = QueuedReceive.budgetFor(&self.context);
        self.rx = QueuedReceive.init(alloc, &self.context, &self.budget, handler);
        self.timer = Timer.init(&self.context, on_timer);
    }

    fn now(self: *const Pump) u64 {
        return @intCast(@max(self.runtime.clock.nowNs(), 0));
    }

    fn arm(self: *Pump, deadline: ?u64) void {
        if (deadline) |d| {
            _ = self.runtime.armTimer(&self.timer, @intCast(@min(d, std.math.maxInt(i64))));
        } else self.runtime.cancelTimer(&self.timer);
    }

    /// After the transport stops delivering: no turn runs once it returns.
    /// Not from inside one of the context's turns.
    fn close(self: *Pump) void {
        self.runtime.cancelTimer(&self.timer);
        std.debug.assert(self.latch.close(&self.context, discardTimerOrDatagram));
        self.context.deinit();
    }

    fn discardTimerOrDatagram(req: *runtime_mod.Request) void {
        // A queued timer fire is the timer's own request, with nothing to
        // free; a queued datagram frees itself when done.
        if (req.on_done != null) QueuedReceive.discard(req);
    }
};

fn seeded(seed: ?Seed) std.Random.DefaultCsprng {
    var s: Seed = undefined;
    if (seed) |given| s = given else guid_gen.fillOsRandom(&s);
    return .init(s);
}

// ── Client ───────────────────────────────────────────────────────────────

pub const ClientDriver = struct {
    pub const Config = struct {
        /// `client_sample` is copied; the attempt binds that copy.
        admission: client_admission.Config,
        /// The listening locator the request leaves from, so the broker's
        /// replies return to it.
        local: Locator,
        broker: Locator,
        /// The largest bootstrap Frame accepted.
        max_frame_bytes: usize = 4096,
        /// Called in the driver's context once ACCEPT is validated.
        on_established: ?Callback = null,
        seed: ?Seed = null,
    };

    pub const Callback = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, session: *const client_admission.Session) void,
    };

    alloc: std.mem.Allocator,
    transport: Transport,
    config: Config,
    prng: std.Random.DefaultCsprng,
    client: client_admission.Client = undefined,
    sample: []u8,
    pump: Pump,
    channel: Channel = Channel.none,
    local_prefix: GuidPrefix,
    /// Learned from the broker's first correlated message.
    broker_prefix: GuidPrefix = GuidPrefix.unknown,
    spdp_sn: i64 = 0,
    introduction_sn: i64 = 0,
    out: [message_capacity]u8 = undefined,
    listening: bool = false,

    pub fn create(alloc: std.mem.Allocator, transport: Transport, rt: *Runtime, config: Config) !*ClientDriver {
        const self = try alloc.create(ClientDriver);
        errdefer alloc.destroy(self);
        const sample = try alloc.dupe(u8, config.admission.client_sample);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .config = config,
            .prng = seeded(config.seed),
            .sample = sample,
            .pump = .{ .runtime = rt },
            .local_prefix = .{ .bytes = config.admission.guid_prefix },
        };
        self.config.admission.client_sample = sample;
        self.client = .init(self.config.admission, self.prng.random());
        self.pump.init(alloc, .{ .ctx = self, .on_receive = onReceive }, onTimer);
        return self;
    }

    /// Listens for the broker's replies, opens the channel the request
    /// leaves from, and starts the first attempt in the driver's context.
    pub fn start(self: *ClientDriver) !void {
        try self.transport.listen(&self.config.local, self.pump.rx.handler());
        self.listening = true;
        errdefer self.unlisten();
        self.channel = try self.transport.openChannel(&self.config.local, &self.config.broker);
        // The first attempt starts on the timer, in the context.
        self.pump.arm(self.pump.now());
    }

    /// Stops receiving and running; then `destroy`. Not from the driver's
    /// own context.
    pub fn stop(self: *ClientDriver) void {
        self.unlisten();
        self.pump.close();
        self.transport.closeChannel(self.channel);
    }

    pub fn destroy(self: *ClientDriver) void {
        self.alloc.free(self.sample);
        self.alloc.destroy(self);
    }

    fn unlisten(self: *ClientDriver) void {
        if (!self.listening) return;
        self.transport.unlisten(&self.config.local, self.pump.rx.handler());
        self.listening = false;
    }

    fn onTimer(t: *Timer, turn: *runtime_mod.Turn) void {
        const pump: *Pump = @fieldParentPtr("timer", t);
        const self: *ClientDriver = @fieldParentPtr("pump", pump);
        const now: u64 = @intCast(@max(turn.now_ns, 0));
        const action = if (self.client.phase == .idle) self.client.start(now) else self.client.poll(now);
        self.act(action);
    }

    fn onReceive(ctx: *anyopaque, data: []const u8, from: Locator, channel: Channel) void {
        const self: *ClientDriver = @ptrCast(@alignCast(ctx));
        if (!self.fromBroker(from, channel)) return;
        var reader = bootstrap.Reader.init(data, self.local_prefix) catch return;
        while (reader.next()) |item| {
            const now = self.pump.now();
            switch (item) {
                .introduction => |m| {
                    const frame = wire.preflight(m.frame, self.config.max_frame_bytes) catch continue;
                    const action = self.client.onFrame(now, frame);
                    if (action != .none) self.broker_prefix = m.sender;
                    self.act(action);
                },
                .spdp => |m| {
                    if (m.kind != .offer) continue;
                    const action = self.client.onOffer(now, m.sample, m.parameter);
                    if (action != .none) self.broker_prefix = m.sender;
                    self.act(action);
                },
            }
        }
    }

    /// Only the broker's replies, on the path the request took.
    fn fromBroker(self: *const ClientDriver, from: Locator, channel: Channel) bool {
        return std.meta.eql(channel, self.channel) and std.meta.eql(from, self.config.broker);
    }

    fn act(self: *ClientDriver, action: client_admission.Action) void {
        switch (action) {
            .none => {},
            .send_request => |request| {
                var param_buf: [128]u8 = undefined;
                const param = intro.writeParameter(&param_buf, .little, intro.pid_request, request) catch unreachable;
                self.spdp_sn += 1;
                // A new attempt may reach another broker identity.
                if (self.client.phase == .introducing and self.client.challenge_len == 0) self.broker_prefix = GuidPrefix.unknown;
                const msg = bootstrap.writeDirectedSpdp(&self.out, self.local_prefix, self.broker_prefix, self.spdp_sn, param, self.sample) catch return;
                self.send(msg);
            },
            .send_frame => |frame| {
                self.introduction_sn += 1;
                const msg = bootstrap.writeIntroduction(&self.out, self.local_prefix, self.broker_prefix, self.introduction_sn, frame) catch return;
                self.send(msg);
            },
            .established => if (self.config.on_established) |cb| cb.run(cb.ctx, self.client.session()),
        }
        self.pump.arm(self.client.nextDeadline());
    }

    /// A lost send is a lost datagram: the attempt's own resends cover it.
    fn send(self: *ClientDriver, msg: []const u8) void {
        self.transport.sendOnChannel(self.channel, &self.config.broker, msg) catch {};
    }
};

// ── Server ───────────────────────────────────────────────────────────────

pub const ServerDriver = struct {
    pub const Config = struct {
        /// `server_sample` is copied. `reply_overhead_bytes` is set to
        /// what an introduction message adds.
        admission: server_admission.Config,
        /// Where the broker service listens.
        local: Locator,
        transport_kind: server_admission.Transport,
        on_admitted: ?Callback = null,
        seed: ?Seed = null,
    };

    pub const Callback = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, token: server_admission.Token) void,
    };

    alloc: std.mem.Allocator,
    transport: Transport,
    config: Config,
    prng: std.Random.DefaultCsprng,
    server: server_admission.Server = undefined,
    sample: []u8,
    pump: Pump,
    local_prefix: GuidPrefix,
    spdp_sn: i64 = 0,
    introduction_sn: i64 = 0,
    out: [message_capacity]u8 = undefined,
    listening: bool = false,

    pub fn create(alloc: std.mem.Allocator, transport: Transport, rt: *Runtime, config: Config) !*ServerDriver {
        const self = try alloc.create(ServerDriver);
        errdefer alloc.destroy(self);
        const sample = try alloc.dupe(u8, config.admission.server_sample);
        errdefer alloc.free(sample);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .config = config,
            .prng = seeded(config.seed),
            .sample = sample,
            .pump = .{ .runtime = rt },
            .local_prefix = undefined,
        };
        self.config.admission.server_sample = sample;
        self.config.admission.reply_overhead_bytes = bootstrap.introduction_overhead;
        self.server = try .init(alloc, self.config.admission, self.prng.random());
        errdefer self.server.deinit();
        const participant = intro.parseParticipant(sample, config.admission.domain_id, config.admission.domain_tag, wire.schema.ROLE_SERVER) catch unreachable;
        self.local_prefix = .{ .bytes = participant.guid[0..12].* };
        self.pump.init(alloc, .{ .ctx = self, .on_receive = onReceive }, onTimer);
        return self;
    }

    pub fn start(self: *ServerDriver) !void {
        try self.transport.listen(&self.config.local, self.pump.rx.handler());
        self.listening = true;
    }

    /// Stops receiving and running; then `destroy`. Not from the driver's
    /// own context.
    pub fn stop(self: *ServerDriver) void {
        if (self.listening) self.transport.unlisten(&self.config.local, self.pump.rx.handler());
        self.listening = false;
        self.pump.close();
    }

    pub fn destroy(self: *ServerDriver) void {
        self.server.deinit();
        self.alloc.free(self.sample);
        self.alloc.destroy(self);
    }

    fn onTimer(t: *Timer, turn: *runtime_mod.Turn) void {
        const pump: *Pump = @fieldParentPtr("timer", t);
        const self: *ServerDriver = @fieldParentPtr("pump", pump);
        self.server.poll(@intCast(@max(turn.now_ns, 0)));
        self.pump.arm(self.server.nextDeadline());
    }

    /// One path per remote tuple on one local socket or connection.
    fn pathOf(self: *const ServerDriver, from: Locator, channel: Channel) server_admission.Path {
        var path: server_admission.Path = .{ .transport = self.config.transport_kind, .generation = channel.generation };
        const w = from.toRtpsWire();
        std.mem.writeInt(i32, path.remote[0..4], w.kind, .little);
        std.mem.writeInt(u32, path.remote[4..8], w.port, .little);
        path.remote[8..24].* = w.address;
        std.mem.writeInt(u64, path.remote[24..32], channel.token, .little);
        return path;
    }

    fn onReceive(ctx: *anyopaque, data: []const u8, from: Locator, channel: Channel) void {
        const self: *ServerDriver = @ptrCast(@alignCast(ctx));
        const path = self.pathOf(from, channel);
        var reader = bootstrap.Reader.init(data, self.local_prefix) catch return;
        while (reader.next()) |item| {
            const now = self.pump.now();
            switch (item) {
                .spdp => |m| {
                    if (m.kind != .request) continue;
                    const r = self.server.onRequest(now, path, m.sample, m.inline_qos, m.endian, m.credit);
                    self.reply(r, m.sender, from, channel);
                },
                .introduction => |m| {
                    const frame = wire.preflight(m.frame, self.config.admission.max_reply_frame_bytes) catch continue;
                    self.reply(self.server.onFrame(now, path, frame), m.sender, from, channel);
                },
            }
        }
        self.pump.arm(self.server.nextDeadline());
    }

    fn reply(self: *ServerDriver, r: server_admission.Reply, to: GuidPrefix, from: Locator, channel: Channel) void {
        const msg = switch (r) {
            .none => return,
            .send_offer => |params| blk: {
                self.spdp_sn += 1;
                break :blk bootstrap.writeDirectedSpdp(&self.out, self.local_prefix, to, self.spdp_sn, params, self.sample) catch return;
            },
            .send_frame => |frame| blk: {
                self.introduction_sn += 1;
                break :blk bootstrap.writeIntroduction(&self.out, self.local_prefix, to, self.introduction_sn, frame) catch return;
            },
            .admitted => |a| blk: {
                self.introduction_sn += 1;
                if (self.config.on_admitted) |cb| cb.run(cb.ctx, a.token);
                break :blk bootstrap.writeIntroduction(&self.out, self.local_prefix, to, self.introduction_sn, a.frame) catch return;
            },
        };
        // Reply on the socket or connection the request arrived on.
        self.transport.sendOnChannel(channel, &from, msg) catch {};
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const rt_testing = @import("../runtime/testing.zig");
const UdpTransport = @import("../transport/udp.zig").UdpTransport;
const TcpTransport = @import("../transport/tcp.zig").TcpTransport;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(20000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// docs/design/probes/broker_golden/service_{client,server}_spdp_le.hex.
const golden_client = hex("0003000050001000000102030405060708090a0b0c0d0e0f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");
const golden_server = hex("0003000050001000101112131415161718191a1b1c1d1e1f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");

const sec = std.time.ns_per_s;
const ms = std.time.ns_per_ms;

fn serverAdmission() server_admission.Config {
    return .{
        .domain_id = 7,
        .domain_tag = "prod",
        .server_sample = &golden_server,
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
    };
}

fn clientAdmission(transport: client_admission.Transport) client_admission.Config {
    return .{
        .transport = transport,
        .domain_id = 7,
        .domain_tag = "prod",
        .guid_prefix = golden_client[8..20].*,
        .incarnation_id = @splat(0x77),
        .client_sample = &golden_client,
        .receive_limits = .{ .maximum_frame_bytes = 4096 },
        .requested_lease_ns = 10 * sec,
        .retransmit_ns = 50 * ms,
        .attempt_timeout_ns = 2 * sec,
        .retry_min_ns = 100 * ms,
        .retry_max_ns = 1 * sec,
    };
}

const Outcome = struct {
    session: ?client_admission.Session = null,
    token: ?server_admission.Token = null,

    fn established(ctx: *anyopaque, s: *const client_admission.Session) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.session = s.*;
    }
    fn admitted(ctx: *anyopaque, t: server_admission.Token) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.token = t;
    }
};

test "a client driver is admitted by a server driver over UDP loopback" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 185, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    const t = udp.transport();
    try t.attachBackend(mp.backend());

    const server_port: u16 = 7400 + 2 * 185 + 10;
    const client_port: u16 = 7400 + 2 * 186 + 10;
    var outcome: Outcome = .{};
    const server = try ServerDriver.create(alloc, t, &mp.runtime, .{
        .admission = serverAdmission(),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .seed = @splat(1),
    });
    defer server.destroy();
    const client = try ClientDriver.create(alloc, t, &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, client_port),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.established },
        .seed = @splat(2),
    });
    defer client.destroy();
    try server.start();
    defer server.stop();
    try client.start();
    defer client.stop();

    for (0..100) |_| {
        if (outcome.session != null) break;
        try mp.drive(100 * ms);
    }
    const session = outcome.session orelse return error.NotEstablished;
    const token = outcome.token.?;
    try testing.expectEqualSlices(u8, &token.session_id, &session.session_id);
    try testing.expectEqual(token.owner_generation, session.owner_generation);
    try testing.expectEqualSlices(u8, golden_server[8..20], session.broker_endpoints[0].writer_guid[0..12]);
    try testing.expect(server.server.registration(token) != null);
}

test "a client driver is admitted by a server driver over TCP, on a connection of its own" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const server_tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server_tcp.deinit();
    try server_tcp.transport().attachBackend(mp.backend());
    const client_tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer client_tcp.deinit();
    try client_tcp.transport().attachBackend(mp.backend());

    const server_port: u16 = 7400 + 2 * 187 + 10;
    const client_port: u16 = 7400 + 2 * 188 + 10;
    var outcome: Outcome = .{};
    const server = try ServerDriver.create(alloc, server_tcp.transport(), &mp.runtime, .{
        .admission = serverAdmission(),
        .local = Locator.tcp4(.{ 127, 0, 0, 1 }, server_port),
        .transport_kind = .tcp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .seed = @splat(3),
    });
    defer server.destroy();
    const client = try ClientDriver.create(alloc, client_tcp.transport(), &mp.runtime, .{
        .admission = clientAdmission(.tcp),
        .local = Locator.tcp4(.{ 127, 0, 0, 1 }, client_port),
        .broker = Locator.tcp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.established },
        .seed = @splat(4),
    });
    defer client.destroy();
    try server.start();
    defer server.stop();
    try client.start();
    defer client.stop();

    for (0..100) |_| {
        if (outcome.session != null) break;
        try mp.drive(100 * ms);
    }
    const session = outcome.session orelse return error.NotEstablished;
    try testing.expectEqualSlices(u8, &outcome.token.?.session_id, &session.session_id);
    // Ordinary sends never used the client's connection.
    client_tcp.conn_mu.lock();
    defer client_tcp.conn_mu.unlock();
    try testing.expectEqual(@as(usize, 0), client_tcp.connections.count());
}

test "the client takes replies only from the broker, on the path its request took" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const client = try ClientDriver.create(alloc, undefined, &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7000),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, 7001),
        .seed = @splat(5),
    });
    defer {
        client.pump.context.deinit();
        client.destroy();
    }
    client.channel = .{ .token = 3, .generation = 1 };
    try testing.expect(client.fromBroker(Locator.udp4(.{ 127, 0, 0, 1 }, 7001), .{ .token = 3, .generation = 1 }));
    try testing.expect(!client.fromBroker(Locator.udp4(.{ 127, 0, 0, 1 }, 7002), .{ .token = 3, .generation = 1 }));
    try testing.expect(!client.fromBroker(Locator.udp4(.{ 127, 0, 0, 2 }, 7001), .{ .token = 3, .generation = 1 }));
    try testing.expect(!client.fromBroker(Locator.udp4(.{ 127, 0, 0, 1 }, 7001), .{ .token = 4, .generation = 1 }));
    try testing.expect(!client.fromBroker(Locator.udp4(.{ 127, 0, 0, 1 }, 7001), .{ .token = 3, .generation = 2 }));
}
