//! Runs broker bootstrap on a transport and a runtime: `ClientDriver` takes a
//! client from its directed SPDP request to ACCEPT, and `ServerDriver`
//! answers on the broker's side (protocol.md "SPDP-based broker service
//! establishment"). Each owns one runtime context, in which its received
//! messages and its timer run one at a time, so its state machine needs no
//! lock.
//!
//! Past ACCEPT, each side installs the session's CONTROL and STATE streams
//! (`established.zig`) on the admission's channel. The client confirms
//! ACCEPT with a VIEW_REQUEST on CONTROL; the broker confirms the
//! registration when that arrives, and only then starts its own output
//! (protocol.md "Establishment ordering").
//!
//! Each confirmed registration holds an origin lease: the broker challenges
//! it every renewal period on CONTROL, the client proves each challenge,
//! and the broker withdraws a registration left unproved past its deadline
//! (protocol.md "Origin lease renewal"). A client that hears no challenge
//! for a whole lease (the first counted from ACCEPT plus the broker's
//! establishment timeout) takes its session as lost.

const std = @import("std");
const wire = @import("wire.zig");
const intro = @import("introduction.zig");
const client_admission = @import("client_admission.zig");
const server_admission = @import("server_admission.zig");
const bootstrap = @import("bootstrap_rtps.zig");
const established = @import("established.zig");
const origin_store = @import("origin_store.zig");
const view_feed = @import("view_feed.zig");
const freshness = @import("freshness.zig");
const parser = @import("../rtps/message/parser.zig");
const tr = @import("../transport/interface.zig");
const QueuedReceive = @import("../transport/queued_receive.zig").QueuedReceive;
const IngressBudget = @import("../transport/ingress_budget.zig").IngressBudget;
const runtime_mod = @import("../runtime/core.zig");
const CloseLatch = @import("../runtime/close_latch.zig").CloseLatch;
const guid_gen = @import("../util/guid_gen.zig");
const GuidPrefix = @import("../rtps/guid.zig").GuidPrefix;
const Mutex = @import("../util/mutex.zig").Mutex;
const log_mod = @import("../log.zig");

const Transport = tr.Transport;
const Locator = tr.Locator;
const Channel = tr.Channel;
const ReceiveHandler = tr.ReceiveHandler;
const Runtime = runtime_mod.Runtime;
const Context = runtime_mod.Context;
const Timer = runtime_mod.Timer;

pub const Seed = [std.Random.DefaultCsprng.secret_seed_length]u8;

const default_pending_limit: u32 = 64;

/// All broker sessions share one receive context. At startup even one
/// datagram per participant can overflow the client-sized queue, delaying
/// freshness queries behind repairs. Allow a short burst per registration
/// on UDP, capped independently of the 4 MiB payload budget. TCP can apply
/// backpressure and keeps its existing limit.
fn serverPendingLimit(kind: server_admission.Transport, registrations: u32) u32 {
    if (kind == .tcp) return default_pending_limit;
    return std.math.clamp(registrations *| 8, default_pending_limit, 1024);
}

const request_parameter_capacity = 64;
const view_request_capacity = 256;
/// Fits a LEASE_CHALLENGE or LEASE_PROOF Frame.
const lease_frame_capacity = 128;
/// The view generation that a session's confirming VIEW_REQUEST asks for.
pub const first_view_generation = 1;
/// Fits a COMMIT or REJECT Frame.
const origin_reply_capacity = 256;
/// The most origin replies a session holds for a client that has not yet
/// confirmed ACCEPT.
const early_reply_limit = 8;
/// A session's replies queued past its writer's room. A client that leaves
/// more than these unacknowledged loses its session: the replies cannot be
/// kept for it.
const queued_reply_limit = 64;

/// Fragments that keep established messages within the default UDP
/// payload budget.
pub const default_fragment_size: u16 = 1232 - established.message_overhead;

/// The context, timer and receive queue a driver runs on.
const Pump = struct {
    runtime: *Runtime,
    context: Context = undefined,
    latch: CloseLatch = .{},
    budget: IngressBudget = undefined,
    rx: QueuedReceive = undefined,
    timer: Timer = undefined,
    /// Once set, no turn arms the timer again: `close` cancels it last.
    mu: Mutex = .{},
    stopping: bool = false,
    /// Guarded by `mu`: a `wake` the timer's turn has not yet taken, which
    /// its `arm` keeps.
    woken: bool = false,

    fn init(self: *Pump, alloc: std.mem.Allocator, pending_limit: u32, handler: ReceiveHandler, on_timer: *const fn (*Timer, *runtime_mod.Turn) void) void {
        self.context = Context.init(self.runtime, pending_limit);
        self.context.on_closed = self.latch.hook();
        self.budget = QueuedReceive.budgetFor(&self.context);
        self.rx = QueuedReceive.init(alloc, &self.context, &self.budget, handler);
        self.timer = Timer.init(&self.context, on_timer);
    }

    fn now(self: *const Pump) u64 {
        return @intCast(@max(self.runtime.clock.nowNs(), 0));
    }

    /// From the timer's own turn, or before it first fires: the timer
    /// fires at `deadline`, or not at all.
    fn arm(self: *Pump, deadline: ?u64) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.stopping) return;
        if (self.woken) {
            _ = self.runtime.armTimer(&self.timer, clamp(self.now()));
        } else if (deadline) |d| {
            _ = self.runtime.armTimer(&self.timer, clamp(d));
        } else self.runtime.cancelTimer(&self.timer);
    }

    /// From any other turn: the timer fires by `deadline`, perhaps earlier,
    /// when the owner polls and arms it exactly. Re-arming would make a fire
    /// already queued stale, so a deadline already due would never run while
    /// messages kept arriving, each turn re-arming it.
    fn bringForward(self: *Pump, deadline: ?u64) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.stopping) return;
        if (deadline) |d| _ = self.runtime.armTimerNoLater(&self.timer, clamp(d));
    }

    /// From any thread: the timer fires now, and keeps doing so, whatever
    /// the turns arm, until one takes the wake (`takeWake`).
    fn wake(self: *Pump) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.stopping) return;
        self.woken = true;
        _ = self.runtime.armTimerNoLater(&self.timer, clamp(self.now()));
    }

    /// From the timer's turn, before what the wake was for.
    fn takeWake(self: *Pump) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.woken = false;
    }

    fn clamp(deadline: u64) i64 {
        return @intCast(@min(deadline, std.math.maxInt(i64)));
    }

    /// After the transport stops delivering: no turn runs once it returns.
    /// Not from inside one of the context's turns.
    fn close(self: *Pump) void {
        // A turn still running elsewhere may be about to arm: it finds
        // `stopping` set, or arms before the cancel below.
        self.mu.lock();
        self.stopping = true;
        self.mu.unlock();
        self.runtime.cancelTimer(&self.timer);
        std.debug.assert(self.latch.close(&self.context, discardQueued));
        self.context.deinit();
        self.mu.deinit();
    }

    fn discardQueued(req: *runtime_mod.Request) void {
        // A queued timer fire is the timer's own request, with nothing to
        // free; a queued datagram or closure frees itself when done.
        if (req.on_done != null) QueuedReceive.discard(req);
    }
};

fn seeded(seed: ?Seed) std.Random.DefaultCsprng {
    var s: Seed = undefined;
    if (seed) |given| s = given else guid_gen.fillOsRandom(&s);
    return .init(s);
}

fn entityKey(k: origin_store.Key) wire.schema.EntityKey {
    return .{ .participant_guid = k.participant_guid, .incarnation_id = k.incarnation, .record_kind = @backingInt(k.kind), .entity_guid = k.entity_guid };
}

// ── Client ───────────────────────────────────────────────────────────────

pub const ClientDriver = struct {
    pub const Config = struct {
        /// `client_sample` is copied; the attempt binds that copy.
        /// `inline_endian` must be little: the directed SPDP is.
        admission: client_admission.Config,
        /// The listening locator the request leaves from, so the broker's
        /// replies return to it.
        local: Locator,
        broker: Locator,
        /// The largest bootstrap Frame accepted.
        max_frame_bytes: usize = 4096,
        /// The largest message sent, wrapping included, as a UDP payload
        /// budget gives it; null for none. `create` refuses a directed
        /// request past it, and admission a REGISTER.
        max_message_bytes: ?usize = null,
        /// Established frames larger than this go as fragments.
        fragment_size: u16 = default_fragment_size,
        /// Called in the driver's context once ACCEPT is validated and the
        /// session's streams are installed.
        on_established: ?Callback = null,
        /// Each established frame the broker sends, in the driver's context,
        /// except CONTROL LEASE_CHALLENGEs, which the driver proves itself.
        on_frame: ?established.FrameHandler = null,
        /// Called in the driver's context at the end of each timer turn;
        /// `wake` brings one forward.
        on_turn: ?TurnHandler = null,
        /// Called in the driver's context at the end of everything it
        /// runs there: timer turns, receives and channel closes.
        on_settled: ?Notify = null,
        /// Called in the driver's context once an established session is
        /// lost, its streams and channel gone: admission backs off, and a
        /// fresh attempt follows.
        on_lost: ?Notify = null,
        /// Frames each class queues past the writer's room, beyond an
        /// inventory's: the broker's `maximum_records`, its BEGIN and END.
        extra_queued: u32 = 0,
        seed: ?Seed = null,
    };

    pub const Callback = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, session: *const client_admission.Session) void,
    };

    pub const Notify = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque) void,
    };

    pub const TurnHandler = struct {
        ctx: *anyopaque,
        /// Returns when it next needs a turn, on `now`'s clock, if ever.
        run: *const fn (ctx: *anyopaque) ?u64,
    };

    /// Has the driver's context run a turn soon, `on_turn` included. From
    /// any thread; nothing before `start`. One that comes during a turn
    /// brings the next forward.
    pub fn wake(self: *ClientDriver) void {
        if (!self.opened.load(.acquire)) return;
        self.pump.wake();
    }

    /// The driver's clock.
    pub fn nowNs(self: *const ClientDriver) u64 {
        return self.pump.now();
    }

    alloc: std.mem.Allocator,
    transport: Transport,
    config: Config,
    prng: std.Random.DefaultCsprng,
    client: client_admission.Client = undefined,
    sample: []u8,
    pump: Pump,
    /// The path the current attempt uses; none once it closed.
    channel: Channel = Channel.none,
    /// Opened by `start`, for the first attempt.
    channel_fresh: bool = false,
    /// Set once `start` has opened `channel`. The context reads `channel`
    /// only after: until then it drops what the listened port delivers,
    /// which is not yet for it, since no request has left.
    opened: std.atomic.Value(bool) = .init(false),
    local_prefix: GuidPrefix,
    /// Learned from the broker's first correlated message.
    broker_prefix: GuidPrefix = GuidPrefix.unknown,
    spdp_sn: i64 = 0,
    introduction_sn: i64 = 0,
    /// Fits the largest message the client sends.
    out: []u8,
    listening: bool = false,
    /// The established session's streams, on `channel`.
    streams: ?*established.Streams = null,
    /// The request ID of the VIEW_REQUEST that confirmed the session's
    /// ACCEPT, for generation `first_view_generation`.
    first_view_request: wire.schema.Id128 = @splat(0),
    /// While `streams` is up: a lease past the last challenge heard or,
    /// before the first, past ACCEPT and the broker's establishment timeout.
    /// Unchallenged by then, the broker has withdrawn the registration, or
    /// cannot reach the client.
    lease_deadline: ?u64 = null,
    /// Lease challenges heard in the session. The broker sends the first
    /// at confirmation: the second, a renewal period on, proves it lasts.
    challenges: u32 = 0,

    pub const CreateError = bootstrap.WriteError || error{ UnsupportedEndian, MessageTooLarge, OutOfMemory };

    /// Fails when the sample does not fit a directed SPDP message, or the
    /// request past `max_message_bytes`.
    pub fn create(alloc: std.mem.Allocator, transport: Transport, rt: *Runtime, config: Config) CreateError!*ClientDriver {
        if (config.admission.inline_endian != .little) return error.UnsupportedEndian;
        const self = try alloc.create(ClientDriver);
        errdefer alloc.destroy(self);
        const sample = try alloc.dupe(u8, config.admission.client_sample);
        errdefer alloc.free(sample);
        var param_buf: [request_parameter_capacity]u8 = undefined;
        const param = intro.writeParameter(&param_buf, .little, intro.pid_request, wire.schema.ServiceRequestContext{}) catch unreachable;
        // Every request parameter has this length.
        const request_len = try bootstrap.messageLen(param.len, sample.len);
        var admission = config.admission;
        if (config.max_message_bytes) |max| {
            if (request_len > max or max <= bootstrap.introduction_overhead) return error.MessageTooLarge;
            admission.send_frame_limit = @min(admission.send_frame_limit, max - bootstrap.introduction_overhead);
        }
        const out = try alloc.alloc(u8, @max(request_len, try bootstrap.messageLen(0, client_admission.max_send_frame_bytes)));
        errdefer alloc.free(out);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .config = config,
            .prng = seeded(config.seed),
            .sample = sample,
            .pump = .{ .runtime = rt },
            .local_prefix = .{ .bytes = config.admission.guid_prefix },
            .out = out,
        };
        self.config.admission = admission;
        self.config.admission.client_sample = sample;
        self.client = .init(self.config.admission, self.prng.random());
        self.pump.init(alloc, default_pending_limit, .{ .ctx = self, .on_receive = onReceive, .on_channel_closed = onChannelClosed }, onTimer);
        return self;
    }

    /// Listens for the broker's replies, opens the channel the request
    /// leaves from, and starts the first attempt in the driver's context.
    pub fn start(self: *ClientDriver) !void {
        try self.transport.listen(&self.config.local, self.pump.rx.handler());
        self.listening = true;
        errdefer self.unlisten();
        self.channel = try self.transport.openChannel(&self.config.local, &self.config.broker);
        self.channel_fresh = true;
        // A close before this goes unseen: the first send on the channel
        // finds it closed.
        self.opened.store(true, .release);
        // The first attempt starts on the timer, in the context.
        self.pump.arm(self.pump.now());
    }

    /// Stops receiving and running; then `destroy`. Not from the driver's
    /// own context.
    pub fn stop(self: *ClientDriver) void {
        self.unlisten();
        self.pump.close();
        self.dropStreams();
        self.dropChannel();
    }

    pub fn destroy(self: *ClientDriver) void {
        self.alloc.free(self.out);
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
        const fresh = self.client.phase == .idle or self.client.phase == .backoff;
        var action = if (self.client.phase == .idle) self.client.start(now) else self.client.poll(now);
        if (fresh and action == .send_request) {
            // A new attempt may reach another broker identity, on a path of
            // its own.
            self.broker_prefix = GuidPrefix.unknown;
            if (!self.openPath()) action = self.client.pathClosed(now);
        }
        self.act(action);
        if (self.lease_deadline) |at| if (now >= at) self.leaseLapsed();
        // A wake from here on is not covered by this turn's `on_turn`: the
        // arm below keeps it.
        self.pump.takeWake();
        const wanted = if (self.config.on_turn) |h| h.run(h.ctx) else null;
        self.pump.arm(earlier(self.nextDeadline(), wanted));
        self.settled();
    }

    /// When the driver's own state next needs its timer.
    fn nextDeadline(self: *const ClientDriver) ?u64 {
        return earlier(self.client.nextDeadline(), self.lease_deadline);
    }

    /// No challenge came for a whole lease: the session is lost, and its
    /// channel is closed (over TCP, the broker sees its connection go).
    fn leaseLapsed(self: *ClientDriver) void {
        log_mod.dcps.warn("participant: heard no broker lease challenge for a lease; the session is lost, and admission starts afresh", .{});
        self.loseSession(.lease_lapsed);
    }

    /// The established session's streams and channel go, and admission
    /// backs off for a fresh attempt, on a path of its own.
    fn loseSession(self: *ClientDriver, failure: client_admission.Failure) void {
        self.dropStreams();
        self.dropChannel();
        _ = self.client.sessionLost(self.pump.now(), failure);
        if (self.config.on_lost) |h| h.run(h.ctx);
    }

    fn settled(self: *ClientDriver) void {
        if (self.config.on_settled) |h| h.run(h.ctx);
    }

    fn earlier(a: ?u64, b: ?u64) ?u64 {
        const x = a orelse return b;
        const y = b orelse return x;
        return @min(x, y);
    }

    /// The first attempt uses the channel `start` opened; each later one
    /// opens another, so that a TCP connection that closed, or never
    /// completed, is not reused.
    fn openPath(self: *ClientDriver) bool {
        if (self.channel_fresh) {
            self.channel_fresh = false;
            return true;
        }
        self.dropChannel();
        self.channel = self.transport.openChannel(&self.config.local, &self.config.broker) catch Channel.none;
        return !self.channel.isNone();
    }

    fn dropChannel(self: *ClientDriver) void {
        if (!self.channel.isNone()) self.transport.closeChannel(self.channel);
        self.channel = Channel.none;
        self.channel_fresh = false;
    }

    /// The current attempt's or session's path closed: it ends, and the
    /// next attempt opens another after backoff.
    fn pathLost(self: *ClientDriver) void {
        if (self.client.phase == .established) return self.loseSession(.path_closed);
        self.dropChannel();
        _ = self.client.pathClosed(self.pump.now());
    }

    fn onChannelClosed(ctx: *anyopaque, channel: Channel) void {
        const self: *ClientDriver = @ptrCast(@alignCast(ctx));
        if (!self.opened.load(.acquire)) return;
        if (channel.isNone() or !std.meta.eql(channel, self.channel)) return;
        defer self.settled();
        if (self.client.phase == .idle) {
            // Before the first attempt: it opens another channel when its
            // timer, still armed, fires.
            self.dropChannel();
            return;
        }
        self.pathLost();
        self.pump.bringForward(self.nextDeadline());
    }

    fn onReceive(ctx: *anyopaque, data: []const u8, from: Locator, channel: Channel) void {
        const self: *ClientDriver = @ptrCast(@alignCast(ctx));
        if (!self.opened.load(.acquire)) return;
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
        if (self.streams) |s| s.onMessage(data);
        self.pump.bringForward(self.nextDeadline());
        self.settled();
    }

    /// Only the broker's replies, on the path the request took.
    fn fromBroker(self: *const ClientDriver, from: Locator, channel: Channel) bool {
        return std.meta.eql(channel, self.channel) and std.meta.eql(from, self.config.broker);
    }

    fn act(self: *ClientDriver, action: client_admission.Action) void {
        switch (action) {
            .none => {},
            .send_request => |request| {
                var param_buf: [request_parameter_capacity]u8 = undefined;
                const param = intro.writeParameter(&param_buf, .little, intro.pid_request, request) catch unreachable;
                self.spdp_sn += 1;
                // `create` sized `out` for it, and checked the sample.
                self.send(bootstrap.writeDirectedSpdp(self.out, self.local_prefix, self.broker_prefix, self.spdp_sn, param, self.sample) catch unreachable);
            },
            .send_frame => |frame| {
                self.introduction_sn += 1;
                // Frames are padded, and within `max_send_frame_bytes`.
                self.send(bootstrap.writeIntroduction(self.out, self.local_prefix, self.broker_prefix, self.introduction_sn, frame) catch unreachable);
            },
            .established => {
                if (!self.establish(self.client.session())) return;
                if (self.config.on_established) |cb| cb.run(cb.ctx, self.client.session());
            },
        }
    }

    /// Installs the session's streams on the admission's channel and
    /// confirms ACCEPT with a VIEW_REQUEST for the admitted view. Without
    /// the streams, the session is lost at once, and the broker retires the
    /// unconfirmed registration at its establishment deadline.
    fn establish(self: *ClientDriver, session: *const client_admission.Session) bool {
        std.debug.assert(self.streams == null);
        self.challenges = 0;
        const streams = established.Streams.create(self.alloc, self.transport, self.pump.runtime, .{
            .local = session.client_endpoints,
            .remote = session.broker_endpoints,
            .channel = self.channel,
            .peer = self.config.broker,
            .max_receive_frame_bytes = self.config.admission.receive_limits.maximum_frame_bytes,
            .max_send_frame_bytes = session.broker_receive_limits.maximum_frame_bytes,
            .fragment_size = self.config.fragment_size,
            .max_queued = session.broker_receive_limits.maximum_records +| 2 +| self.config.extra_queued,
            .on_frame = .{ .ctx = self, .run = onFrame },
        }) catch return self.notEstablished();
        self.streams = streams;
        // The broker challenges only once this VIEW_REQUEST confirms the
        // registration, which it may, repaired, until its establishment
        // deadline: the first lease runs from there.
        self.lease_deadline = self.pump.now() +| session.establishment_timeout_ns +| session.origin_lease_ns;
        var request_id: wire.schema.Id128 = undefined;
        self.prng.random().bytes(&request_id);
        self.first_view_request = request_id;
        var buf: [view_request_capacity]u8 = undefined;
        const body: wire.schema.ViewRequest = .{ .view_mode = session.view_mode, .view_generation = first_view_generation };
        const frame = wire.writeEnvelope(&buf, .view_request, request_id, &.{}, body) catch unreachable;
        streams.startOutput() catch return self.notEstablished();
        streams.send(.control, frame) catch {};
        return true;
    }

    fn notEstablished(self: *ClientDriver) bool {
        log_mod.dcps.warn("participant: cannot set up its broker session; admission starts afresh", .{});
        self.dropStreams();
        self.dropChannel();
        _ = self.client.sessionLost(self.pump.now(), .local_resource_failure);
        return false;
    }

    /// The broker's established frames: lease challenges are proved here,
    /// the rest go to `on_frame`.
    fn onFrame(ctx: *anyopaque, class: established.Class, frame: wire.Frame) void {
        const self: *ClientDriver = @ptrCast(@alignCast(ctx));
        if (class == .control and frame.operation == .lease_challenge) return self.onLeaseChallenge(frame);
        if (self.config.on_frame) |h| h.run(h.ctx, class, frame);
    }

    /// Proves a challenge at once, from the driver's context. The lease
    /// runs on from hearing it; a lost proof is covered by the next
    /// challenge.
    fn onLeaseChallenge(self: *ClientDriver, frame: wire.Frame) void {
        const streams = self.streams orelse return;
        const env = wire.decodeEnvelope(frame) catch return;
        // A challenge that beats the lapse's timer turn renews the lease, late
        // or not: the broker is evidently still there.
        var challenge: wire.schema.LeaseChallenge.View = .{};
        env.decodeBody(wire.schema.LeaseChallenge, &challenge, std.mem.Allocator.failing) catch return;
        self.lease_deadline = self.pump.now() +| self.client.session().origin_lease_ns;
        self.challenges +|= 1;
        if (self.challenges == 2) self.client.sessionProved();
        var request_id: wire.schema.Id128 = undefined;
        self.prng.random().bytes(&request_id);
        var buf: [lease_frame_capacity]u8 = undefined;
        const proof = wire.writeEnvelope(&buf, .lease_proof, request_id, &.{}, wire.schema.LeaseProof{ .challenge_nonce = challenge.challenge_nonce }) catch unreachable;
        streams.send(.control, proof) catch {};
    }

    fn dropStreams(self: *ClientDriver) void {
        if (self.streams) |s| s.destroy();
        self.streams = null;
        self.lease_deadline = null;
    }

    /// A lost send is a lost datagram: the attempt's own resends cover it.
    /// A closed channel ends the attempt.
    fn send(self: *ClientDriver, msg: []const u8) void {
        if (self.channel.isNone()) return;
        self.transport.sendOnChannel(self.channel, &self.config.broker, msg) catch |err| {
            if (err == error.ChannelClosed) self.pathLost();
        };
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
        /// Established frames larger than this go as fragments.
        fragment_size: u16 = default_fragment_size,
        on_admitted: ?Callback = null,
        /// A registration's client confirmed ACCEPT.
        on_confirmed: ?Callback = null,
        /// Each established frame a client sends, in the driver's context.
        on_frame: ?FrameHandler = null,
        /// Deltas a session's view holds unacknowledged; past them, or the
        /// client's view bytes, it is resynced.
        max_pending_deltas: u32 = 256,
        /// What a freshness marker grants an origin whose records the owner
        /// committed to `store` itself, under no registration (a bridge, or
        /// a test): zero leaves it inactive at every client.
        unregistered_lease_ns: u64 = 0,
        seed: ?Seed = null,
    };

    pub const FrameHandler = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, token: server_admission.Token, class: established.Class, frame: wire.Frame) void,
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
    /// Fits the largest message the broker sends.
    out: []u8,
    listening: bool = false,
    /// One per registration the server can hold: its streams, while the
    /// server holds it.
    sessions: []Session,
    /// Every session's committed origin records.
    store: origin_store.Store,

    const Session = struct {
        driver: *ServerDriver = undefined,
        streams: ?*established.Streams = null,
        token: server_admission.Token = undefined,
        path: server_admission.Path = undefined,
        client_prefix: GuidPrefix = undefined,
        /// The registration's inventory and mutations, with its streams.
        origin: ?origin_store.Session = null,
        /// Origin replies made before the client confirmed ACCEPT, which
        /// starts the broker's output: sent once it has. Each owned.
        early: std.ArrayList([]u8) = .empty,
        /// The client's view of the store, with its streams.
        feed: ?view_feed.Feed = null,
    };

    pub const CreateError = server_admission.InitError || bootstrap.WriteError;

    /// Fails when the sample, with the largest offer, or the largest reply
    /// Frame does not fit one DATA message.
    pub fn create(alloc: std.mem.Allocator, transport: Transport, rt: *Runtime, config: Config) CreateError!*ServerDriver {
        const self = try alloc.create(ServerDriver);
        errdefer alloc.destroy(self);
        const sample = try alloc.dupe(u8, config.admission.server_sample);
        errdefer alloc.free(sample);
        // The largest offer, and the largest Frame: Frames are padded.
        const max_frame = std.mem.alignBackward(usize, config.admission.max_reply_frame_bytes, 4);
        const out = try alloc.alloc(u8, @max(
            try bootstrap.messageLen(server_admission.max_offer_parameter_bytes, sample.len),
            try bootstrap.messageLen(0, max_frame),
        ));
        errdefer alloc.free(out);
        const sessions = try alloc.alloc(Session, config.admission.max_registrations);
        errdefer alloc.free(sessions);
        @memset(sessions, .{ .driver = self });
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .config = config,
            .prng = seeded(config.seed),
            .sample = sample,
            .pump = .{ .runtime = rt },
            .local_prefix = undefined,
            .out = out,
            .sessions = sessions,
            .store = .init(alloc),
        };
        self.store.observer = .{ .ctx = self, .changed = onStoreChange };
        self.config.admission.server_sample = sample;
        self.config.admission.reply_overhead_bytes = bootstrap.introduction_overhead;
        self.server = try .init(alloc, self.config.admission, self.prng.random());
        errdefer self.server.deinit();
        const participant = intro.parseParticipant(sample, config.admission.domain_id, config.admission.domain_tag, wire.schema.ROLE_SERVER) catch unreachable;
        self.local_prefix = .{ .bytes = participant.guid[0..12].* };
        const limit = serverPendingLimit(config.transport_kind, config.admission.max_registrations);
        self.pump.init(alloc, limit, .{ .ctx = self, .on_receive = onReceive, .on_channel_closed = onChannelClosed }, onTimer);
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
        // No view is left to follow the withdrawals.
        self.store.observer = null;
        for (self.sessions) |*session| dropSession(session);
    }

    pub fn destroy(self: *ServerDriver) void {
        self.store.deinit();
        self.alloc.free(self.sessions);
        self.server.deinit();
        self.alloc.free(self.out);
        self.alloc.free(self.sample);
        self.alloc.destroy(self);
    }

    fn onTimer(t: *Timer, turn: *runtime_mod.Turn) void {
        const pump: *Pump = @fieldParentPtr("timer", t);
        const self: *ServerDriver = @fieldParentPtr("pump", pump);
        const now: u64 = @intCast(@max(turn.now_ns, 0));
        self.server.poll(now);
        self.retireSessions();
        self.challenge(now);
        self.pump.arm(self.server.nextDeadline());
    }

    /// Sends each lease challenge due on its registration's CONTROL stream.
    /// One that stream refuses loses the session.
    fn challenge(self: *ServerDriver, now: u64) void {
        while (self.server.nextChallenge(now)) |c| {
            const session = for (self.sessions) |*s| {
                if (s.streams != null and s.token.eql(c.token)) break s;
            } else continue;
            var request_id: wire.schema.Id128 = undefined;
            self.prng.random().bytes(&request_id);
            var buf: [lease_frame_capacity]u8 = undefined;
            const frame = wire.writeEnvelope(&buf, .lease_challenge, request_id, &.{}, wire.schema.LeaseChallenge{ .challenge_nonce = c.nonce }) catch unreachable;
            session.streams.?.send(.control, frame) catch {
                _ = self.server.close(c.token);
            };
        }
        self.retireSessions();
    }

    /// One path per remote tuple on one local socket or connection.
    fn pathOf(self: *const ServerDriver, from: Locator, channel: Channel) server_admission.Path {
        var path: server_admission.Path = .{ .transport = self.config.transport_kind, .generation = pathGeneration(channel) };
        const w = from.toRtpsWire();
        std.mem.writeInt(i32, path.remote[0..4], w.kind, .little);
        std.mem.writeInt(u32, path.remote[4..8], w.port, .little);
        path.remote[8..24].* = w.address;
        return path;
    }

    /// A channel's slot and that slot's generation: a generation alone
    /// repeats across slots.
    fn pathGeneration(channel: Channel) u64 {
        return (channel.token << 32) | channel.generation;
    }

    /// What was bound to the closed socket or connection goes with it, so
    /// a reconnect does not meet its own unconfirmed registration.
    fn onChannelClosed(ctx: *anyopaque, channel: Channel) void {
        const self: *ServerDriver = @ptrCast(@alignCast(ctx));
        self.server.pathClosed(self.config.transport_kind, pathGeneration(channel));
        self.retireSessions();
        self.pump.bringForward(self.server.nextDeadline());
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
                    self.reply(r, m.sender, path, from, channel);
                },
                .introduction => |m| {
                    const frame = wire.preflight(m.frame, self.config.admission.max_reply_frame_bytes) catch continue;
                    self.reply(self.server.onFrame(now, path, frame), m.sender, path, from, channel);
                },
            }
        }
        // A registration past its deadline is gone before its traffic
        // counts, though the timer turn that would retire it is still queued.
        self.server.poll(self.pump.now());
        self.retireSessions();
        if (self.sessionOn(&path, data)) |session| session.streams.?.onMessage(data);
        self.retireSessions();
        self.pump.bringForward(self.server.nextDeadline());
    }

    /// The session whose client sent `data` on `path`.
    fn sessionOn(self: *ServerDriver, path: *const server_admission.Path, data: []const u8) ?*Session {
        const it = parser.MessageIterator.init(data) catch return null;
        for (self.sessions) |*session| {
            if (session.streams == null) continue;
            if (session.client_prefix.eql(it.header.guid_prefix) and session.path.eql(path)) return session;
        }
        return null;
    }

    /// Installs a newly admitted registration's streams, before its ACCEPT
    /// leaves. They send nothing of their own until the client confirms.
    /// Without them the registration is withdrawn: nothing could confirm it.
    fn installSession(self: *ServerDriver, token: server_admission.Token, path: server_admission.Path, from: Locator, channel: Channel) bool {
        const reg = self.server.registration(token).?;
        // The server may have expired a registration within this receive,
        // to make room for this one: its streams go first.
        self.retireSessions();
        const session = for (self.sessions) |*free| {
            if (free.streams == null) break free;
        } else unreachable; // One per registration, and retired ones are dropped.
        session.streams = established.Streams.create(self.alloc, self.transport, self.pump.runtime, .{
            .local = reg.broker_endpoints,
            .remote = reg.client_endpoints,
            .channel = channel,
            .peer = from,
            .max_receive_frame_bytes = self.config.admission.receive_limits.maximum_frame_bytes,
            .max_send_frame_bytes = reg.client_receive_limits.maximum_frame_bytes,
            .fragment_size = self.config.fragment_size,
            // A snapshot of what the client takes, and its view's deltas,
            // at once; at least the replies.
            .max_queued = @max(queued_reply_limit, @min(
                reg.client_receive_limits.maximum_records +| 2 +| self.config.max_pending_deltas,
                std.math.maxInt(u32),
            )),
            .on_frame = .{ .ctx = session, .run = onFrame },
        }) catch {
            _ = self.server.close(token);
            return false;
        };
        session.token = token;
        session.path = path;
        session.client_prefix = .{ .bytes = reg.participant_guid[0..12].* };
        const limits = self.config.admission.receive_limits;
        session.origin = .init(self.alloc, .{ .participant_guid = reg.participant_guid, .incarnation = reg.incarnation_id }, .{
            .domain_id = self.config.admission.domain_id,
            .domain_tag = self.config.admission.domain_tag,
        }, .{
            .max_records = limits.maximum_records,
            .max_record_bytes = limits.maximum_record_bytes,
            .max_inventory_bytes = limits.maximum_inventory_bytes,
        });
        var request_prefix: [8]u8 = undefined;
        self.prng.random().bytes(&request_prefix);
        const theirs = reg.client_receive_limits;
        session.feed = .init(self.alloc, reg.participant_guid, .{
            .max_records = theirs.maximum_records,
            .max_view_bytes = theirs.maximum_view_bytes,
            .max_record_bytes = theirs.maximum_record_bytes,
            .max_frame_bytes = theirs.maximum_frame_bytes,
            .max_pending_deltas = self.config.max_pending_deltas,
            .max_pending_bytes = theirs.maximum_view_bytes,
        }, request_prefix);
        session.feed.?.view_mode = reg.view_mode;
        return true;
    }

    /// A store change goes to every other session's view.
    fn onStoreChange(ctx: *anyopaque, change: origin_store.Change) void {
        const self: *ServerDriver = @ptrCast(@alignCast(ctx));
        for (self.sessions) |*session| {
            // A closed session is dropped later: nothing more for it.
            if (session.streams == null or self.server.registration(session.token) == null) continue;
            const feed = &(session.feed orelse continue);
            var state: view_feed.Frames = .empty;
            var control: view_feed.Frames = .empty;
            feed.onChange(&self.store, change, .{ .state = &state, .control = &control }) catch {
                // The delta cannot be made: the view cannot go on, and
                // without its RESYNC_REQUIRED, neither can the session.
                feed.invalidate(wire.schema.ERROR_BACKEND_FAILURE, view_feed.resync_retry_ns, .{ .state = &state, .control = &control }) catch {
                    _ = self.server.close(session.token);
                };
            };
            self.deliver(session, &state, &control);
        }
    }

    /// Sends a feed's frames, and frees them. A STATE frame the stream
    /// refuses invalidates the view; a CONTROL one, the session.
    fn deliver(self: *ServerDriver, session: *Session, state: *view_feed.Frames, control: *view_feed.Frames) void {
        defer {
            view_feed.freeFrames(self.alloc, state);
            view_feed.freeFrames(self.alloc, control);
        }
        const streams = session.streams orelse return;
        for (state.items) |f| streams.send(.state, f) catch {
            session.feed.?.invalidate(wire.schema.ERROR_LIMIT, view_feed.resync_retry_ns, .{ .state = state, .control = control }) catch {
                _ = self.server.close(session.token);
                return;
            };
            break;
        };
        for (control.items) |f| streams.send(.control, f) catch {
            _ = self.server.close(session.token);
            return;
        };
    }

    /// A confirmed session's VIEW_REQUEST, APPLIED, RESYNC_REQUIRED or
    /// FRESHNESS_QUERY.
    fn onView(self: *ServerDriver, session: *Session, frame: wire.Frame) void {
        const feed = &(session.feed orelse return);
        const env = wire.decodeEnvelope(frame) catch return;
        var state: view_feed.Frames = .empty;
        var control: view_feed.Frames = .empty;
        const out: view_feed.Out = .{ .state = &state, .control = &control };
        const ok = switch (frame.operation) {
            .view_request => blk: {
                var v: wire.schema.ViewRequest.View = .{};
                env.decodeBody(wire.schema.ViewRequest, &v, std.mem.Allocator.failing) catch break :blk true;
                break :blk if (feed.onRequest(&self.store, env.request_id, .{
                    .view_mode = v.view_mode,
                    .request_resume = v.request_resume,
                    .cursor = v.cursor,
                    .view_generation = v.view_generation,
                }, out)) |_| true else |_| false;
            },
            .applied => blk: {
                var v: wire.schema.Applied.View = .{};
                env.decodeBody(wire.schema.Applied, &v, std.mem.Allocator.failing) catch break :blk true;
                break :blk if (feed.onApplied(env.request_id, .{
                    .view_generation = v.view_generation,
                    .snapshot_cut = v.snapshot_cut,
                    .applied_delivery_seq = v.applied_delivery_seq,
                }, out)) |_| true else |_| false;
            },
            .resync_required => blk: {
                var v: wire.schema.ResyncRequired.View = .{};
                env.decodeBody(wire.schema.ResyncRequired, &v, std.mem.Allocator.failing) catch break :blk true;
                feed.onResync(v.view_generation);
                break :blk true;
            },
            .freshness_query => blk: {
                var v: wire.schema.FreshnessQuery.View = .{};
                env.decodeBody(wire.schema.FreshnessQuery, &v, std.mem.Allocator.failing) catch break :blk true;
                break :blk if (self.onFreshnessQuery(session, env.request_id, .{ .view_generation = v.view_generation, .challenge_nonce = v.challenge_nonce }, out)) |_| true else |_| false;
            },
            else => true,
        };
        // Without memory for its view's frames, the session cannot go on.
        if (!ok) _ = self.server.close(session.token);
        self.deliver(session, &state, &control);
    }

    /// Captures the participants `session`'s view shows, each with what
    /// remains of its registration's lease, for the feed's marker. Its
    /// receive has already expired what was due, and withdrawn it ahead. A
    /// query the feed would not answer with a marker captures nothing.
    fn onFreshnessQuery(self: *ServerDriver, session: *Session, request_id: wire.schema.Id128, query: wire.schema.FreshnessQuery, out: view_feed.Out) error{OutOfMemory}!void {
        const feed = &session.feed.?;
        const reg = self.server.registration(session.token) orelse return;
        const now = self.pump.now();
        const limits = reg.client_receive_limits;
        const bounds: freshness.Bounds = .{
            .max_exceptions = limits.maximum_freshness_exceptions,
            .max_marker_bytes = limits.maximum_freshness_marker_bytes,
            .max_frame_bytes = limits.maximum_frame_bytes,
            .target_ns = self.config.admission.max_lease_ns,
        };
        if (!feed.takesQuery(query, now)) return feed.onFreshnessQuery(request_id, query, now, &.{}, bounds, out);
        var deadlines = try self.originDeadlines();
        defer deadlines.deinit(self.alloc);
        var members: std.ArrayList(freshness.Member) = .empty;
        defer members.deinit(self.alloc);
        var it = self.store.entries.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            if (k.kind != .participant or e.value_ptr.change != .upsert or !feed.shows(k)) continue;
            const origin: freshness.Origin = .{ .participant_guid = k.participant_guid, .incarnation = k.incarnation };
            try members.append(self.alloc, .{
                .origin = origin,
                .remaining_ns = if (deadlines.get(origin)) |at| at -| now else self.config.unregistered_lease_ns,
            });
        }
        try feed.onFreshnessQuery(request_id, query, now, members.items, bounds, out);
    }

    /// Each confirmed registration's origin deadline, by its origin.
    fn originDeadlines(self: *const ServerDriver) error{OutOfMemory}!std.AutoHashMapUnmanaged(freshness.Origin, u64) {
        var map: std.AutoHashMapUnmanaged(freshness.Origin, u64) = .empty;
        errdefer map.deinit(self.alloc);
        for (self.sessions) |*s| {
            if (s.streams == null) continue;
            const r = self.server.registration(s.token) orelse continue;
            if (!r.confirmed) continue;
            try map.put(self.alloc, .{ .participant_guid = r.participant_guid, .incarnation = r.incarnation_id }, r.origin_deadline);
        }
        return map;
    }

    /// An established frame from a session's client. The first valid
    /// VIEW_REQUEST on CONTROL confirms its registration; origin operations
    /// on STATE go to its inventory and the store.
    fn onFrame(ctx: *anyopaque, class: established.Class, frame: wire.Frame) void {
        const session: *Session = @ptrCast(@alignCast(ctx));
        const self = session.driver;
        if (self.config.on_frame) |h| h.run(h.ctx, session.token, class, frame);
        if (class == .state) switch (frame.operation) {
            .origin_begin, .origin_record, .origin_end, .mutate => return self.onOrigin(session, frame),
            else => return,
        };
        const reg = self.server.registration(session.token) orelse return;
        if (reg.confirmed) {
            if (frame.operation == .lease_proof) return self.onLeaseProof(session, frame);
            return self.onView(session, frame);
        }
        if (frame.operation != .view_request) return;
        const env = wire.decodeEnvelope(frame) catch return;
        var request: wire.schema.ViewRequest.View = .{};
        env.decodeBody(wire.schema.ViewRequest, &request, std.mem.Allocator.failing) catch return;
        if (!self.server.confirm(self.pump.now(), session.token)) return;
        // Without output the session cannot answer; its owner withdraws it.
        session.streams.?.startOutput() catch {
            _ = self.server.close(session.token);
            return;
        };
        var lost = false;
        for (session.early.items) |f| {
            if (!lost) session.streams.?.send(.control, f) catch {
                lost = true;
            };
            self.alloc.free(f);
        }
        session.early.clearAndFree(self.alloc);
        // A result the client would wait for, never coming.
        if (lost) {
            _ = self.server.close(session.token);
            return;
        }
        if (self.config.on_confirmed) |cb| cb.run(cb.ctx, session.token);
        // The confirming request is the first view's.
        self.onView(session, frame);
    }

    /// A LEASE_PROOF: the registration's origin deadline moves, if it
    /// proves the outstanding challenge.
    fn onLeaseProof(self: *ServerDriver, session: *Session, frame: wire.Frame) void {
        const env = wire.decodeEnvelope(frame) catch return;
        var proof: wire.schema.LeaseProof.View = .{};
        env.decodeBody(wire.schema.LeaseProof, &proof, std.mem.Allocator.failing) catch return;
        _ = self.server.onLeaseProof(self.pump.now(), session.token, &proof.challenge_nonce);
    }

    /// An origin operation from `session`'s client: its result, if it has
    /// one, goes back as COMMIT or REJECT on CONTROL. A body that does not
    /// decode is rejected; an Envelope that does not, ignored.
    fn onOrigin(self: *ServerDriver, session: *Session, frame: wire.Frame) void {
        const o = &(session.origin orelse return);
        const env = wire.decodeEnvelope(frame) catch return;
        const malformed: origin_store.Result = .{ .reject = .{
            .related_request = env.request_id,
            .error_code = wire.schema.ERROR_MALFORMED,
            .recovery = wire.schema.RECOVERY_NEW_INVENTORY,
        } };
        const result: origin_store.Result = switch (frame.operation) {
            .origin_begin => blk: {
                var v: wire.schema.InventoryBegin.View = .{};
                env.decodeBody(wire.schema.InventoryBegin, &v, std.mem.Allocator.failing) catch break :blk malformed;
                break :blk o.onBegin(env.request_id, .{
                    .inventory_generation = v.inventory_generation,
                    .local_cut = v.local_cut,
                    .record_count = v.record_count,
                    .total_record_bytes = v.total_record_bytes,
                });
            },
            .origin_record => blk: {
                var v: wire.schema.InventoryRecord.View = .{};
                env.decodeBody(wire.schema.InventoryRecord, &v, std.mem.Allocator.failing) catch break :blk malformed;
                break :blk o.onRecord(env.request_id, v.inventory_generation, v.item.item_index, v.item.record_bytes.bytes);
            },
            .origin_end => blk: {
                var v: wire.schema.InventoryEnd.View = .{};
                env.decodeBody(wire.schema.InventoryEnd, &v, std.mem.Allocator.failing) catch break :blk malformed;
                break :blk o.onEnd(&self.store, env.request_id, .{ .inventory_generation = v.inventory_generation, .record_count = v.record_count });
            },
            .mutate => blk: {
                var v: wire.schema.Mutation.View = .{};
                env.decodeBody(wire.schema.Mutation, &v, std.mem.Allocator.failing) catch break :blk malformed;
                break :blk o.onMutate(&self.store, env.request_id, v.record_bytes.bytes);
            },
            else => unreachable,
        };
        var buf: [origin_reply_capacity]u8 = undefined;
        const answer = self.writeOriginReply(&buf, result) orelse return;
        const reg = self.server.registration(session.token) orelse return;
        // Committed, and without its result the client would wait for it:
        // the session goes, its records with it, rather than be left so.
        if (reg.confirmed) return session.streams.?.send(.control, answer) catch {
            _ = self.server.close(session.token);
        };
        // Held until the client confirms; a client that sends more than
        // that before confirming is not one to keep.
        if (session.early.items.len >= early_reply_limit) {
            _ = self.server.close(session.token);
            return;
        }
        const copy = self.alloc.dupe(u8, answer) catch {
            _ = self.server.close(session.token);
            return;
        };
        session.early.append(self.alloc, copy) catch {
            self.alloc.free(copy);
            _ = self.server.close(session.token);
        };
    }

    fn writeOriginReply(self: *ServerDriver, buf: []u8, result: origin_store.Result) ?[]u8 {
        var request_id: wire.schema.Id128 = undefined;
        self.prng.random().bytes(&request_id);
        return switch (result) {
            .none => null,
            .commit => |c| wire.writeEnvelope(buf, .commit, request_id, &.{}, wire.schema.CommitReply{
                .related_request = c.related_request,
                .commit_kind = switch (c.kind) {
                    .inventory => wire.schema.COMMIT_INVENTORY,
                    .mutation => wire.schema.COMMIT_MUTATION,
                },
                .store_cut = c.store_cut,
                .inventory_generation = c.inventory_generation,
                .entity = if (c.entity) |k| entityKey(k) else .{},
                .origin_revision = c.revision,
            }) catch unreachable,
            .reject => |r| wire.writeEnvelope(buf, .reject, request_id, &.{}, wire.schema.RejectReply{
                .failure = .{
                    .error_code = r.error_code,
                    .recovery_action = r.recovery,
                    .related_request = r.related_request,
                    .affected_entity = if (r.entity) |k| entityKey(k) else null,
                    .affected_revision = if (r.entity != null) r.revision else null,
                },
                .inventory_generation = r.inventory_generation,
            }) catch unreachable,
        };
    }

    /// Drops the streams of each registration the server no longer holds:
    /// expired, closed, or gone with its path.
    fn retireSessions(self: *ServerDriver) void {
        for (self.sessions) |*session| {
            if (session.streams != null and self.server.registration(session.token) == null) dropSession(session);
        }
    }

    /// Drops a session's streams, and its origin's records with it.
    fn dropSession(session: *Session) void {
        if (session.streams) |s| s.destroy();
        session.streams = null;
        const self = session.driver;
        if (session.origin) |*o| {
            self.store.withdraw(o.identity);
            o.deinit();
            session.origin = null;
        }
        for (session.early.items) |f| self.alloc.free(f);
        session.early.clearAndFree(self.alloc);
        if (session.feed) |*f| f.deinit();
        session.feed = null;
    }

    fn reply(self: *ServerDriver, r: server_admission.Reply, to: GuidPrefix, path: server_admission.Path, from: Locator, channel: Channel) void {
        const msg = switch (r) {
            .none => return,
            // `create` sized `out` for these, and checked the sample; Frames
            // are padded, and within `max_reply_frame_bytes`.
            .send_offer => |params| blk: {
                self.spdp_sn += 1;
                break :blk bootstrap.writeDirectedSpdp(self.out, self.local_prefix, to, self.spdp_sn, params, self.sample) catch unreachable;
            },
            .send_frame => |frame| blk: {
                self.introduction_sn += 1;
                break :blk bootstrap.writeIntroduction(self.out, self.local_prefix, to, self.introduction_sn, frame) catch unreachable;
            },
            .admitted => |a| blk: {
                if (!self.installSession(a.token, path, from, channel)) return;
                self.introduction_sn += 1;
                if (self.config.on_admitted) |cb| cb.run(cb.ctx, a.token);
                break :blk bootstrap.writeIntroduction(self.out, self.local_prefix, to, self.introduction_sn, a.frame) catch unreachable;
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
const LossyTransport = @import("../transport/lossy.zig").LossyTransport;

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
    confirmed: ?server_admission.Token = null,
    confirmations: usize = 0,
    /// Established frames each side received.
    to_server: usize = 0,
    to_client: usize = 0,
    /// Lease challenges the client driver passed on.
    challenges_to_client: usize = 0,
    /// Lease proofs the server driver saw.
    proofs_to_server: usize = 0,
    /// Sessions the client driver lost, and whether each was all gone,
    /// with admission backing off, when it was told.
    lost: usize = 0,
    lost_clean: bool = true,
    lost_failure: client_admission.Failure = .none,
    client: ?*ClientDriver = null,

    fn sessionLost(ctx: *anyopaque) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.lost += 1;
        const c = self.client.?;
        self.lost_failure = c.client.failure;
        self.lost_clean = self.lost_clean and c.streams == null and c.channel.isNone() and
            c.lease_deadline == null and c.client.phase == .backoff;
    }

    fn confirm(ctx: *anyopaque, t: server_admission.Token) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.confirmed = t;
        self.confirmations += 1;
    }
    /// Lease proofs, which answer the broker's challenges whenever they
    /// fall, are counted apart.
    fn serverFrame(ctx: *anyopaque, _: server_admission.Token, _: established.Class, frame: wire.Frame) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        if (frame.operation == .lease_proof) {
            self.proofs_to_server += 1;
        } else self.to_server += 1;
    }
    fn clientFrame(ctx: *anyopaque, _: established.Class, frame: wire.Frame) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.to_client += 1;
        self.challenges_to_client += @intFromBool(frame.operation == .lease_challenge);
    }
    fn accepted(ctx: *anyopaque, s: *const client_admission.Session) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.session = s.*;
    }
    fn admitted(ctx: *anyopaque, t: server_admission.Token) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.token = t;
    }
};

/// `sample` with a PID_PAD of `extra` bytes before its sentinel.
fn padded(alloc: std.mem.Allocator, sample: []const u8, extra: u16) ![]u8 {
    const out = try alloc.alloc(u8, sample.len + 4 + extra);
    @memset(out, 0);
    const body = sample.len - 4;
    @memcpy(out[0..body], sample[0..body]);
    std.mem.writeInt(u16, out[body + 2 ..][0..2], extra, .little);
    @memcpy(out[out.len - 4 ..], sample[body..]);
    return out;
}

/// Admits a client over UDP loopback, with the samples given.
fn admitOverUdp(client_sample: []const u8, server_sample: []const u8, participant_id: u16) !void {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = participant_id, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    const t = udp.transport();
    try t.attachBackend(mp.backend());

    const server_port: u16 = 7400 + 2 * participant_id + 10;
    const client_port: u16 = 7400 + 2 * (participant_id + 1) + 10;
    var outcome: Outcome = .{};
    var server_config = serverAdmission();
    server_config.server_sample = server_sample;
    const server = try ServerDriver.create(alloc, t, &mp.runtime, .{
        .admission = server_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .on_confirmed = .{ .ctx = &outcome, .run = Outcome.confirm },
        .on_frame = .{ .ctx = &outcome, .run = Outcome.serverFrame },
        .seed = @splat(1),
    });
    defer server.destroy();
    var client_config = clientAdmission(.udp);
    client_config.client_sample = client_sample;
    const client = try ClientDriver.create(alloc, t, &mp.runtime, .{
        .admission = client_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, client_port),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.accepted },
        .on_frame = .{ .ctx = &outcome, .run = Outcome.clientFrame },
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
    try testing.expectEqualSlices(u8, server_sample[8..20], session.broker_endpoints[0].writer_guid[0..12]);
    try testing.expect(server.server.registration(token) != null);
    try testing.expect(client.streams != null);

    // The client's VIEW_REQUEST, on its CONTROL stream, confirms ACCEPT;
    // only then does the broker's output start.
    try waitConfirmed(&mp, &outcome);
    try testing.expect(outcome.confirmed.?.eql(token));
    try testing.expect(server.server.registration(token).?.confirmed);
    const broker_streams = for (server.sessions) |sn| {
        if (sn.streams) |st| break st;
    } else return error.NoSession;
    try testing.expectEqual([2]bool{ true, true }, broker_streams.matched);

    // Later frames, on either stream, confirm nothing again.
    var buf: [256]u8 = undefined;
    const again = try wire.writeEnvelope(&buf, .view_request, @splat(9), &.{}, wire.schema.ViewRequest{ .view_mode = session.view_mode, .view_generation = 2 });
    try client.streams.?.send(.control, again);
    try client.streams.?.send(.state, again);
    // And the broker's reach the client.
    try broker_streams.send(.control, again);
    try driveUntilCounted(&mp, &outcome, 3, 1);
    try testing.expectEqual(@as(usize, 1), outcome.confirmations);
}

fn waitConfirmed(mp: *rt_testing.ManualPoll, outcome: *const Outcome) !void {
    const until = mp.runtime.clock.nowNs() + 10 * sec;
    while (outcome.confirmed == null) {
        if (mp.runtime.clock.nowNs() >= until) return error.NotConfirmed;
        try mp.drive(100 * ms);
    }
}

fn driveUntilCounted(mp: *rt_testing.ManualPoll, outcome: *const Outcome, to_server: usize, to_client: usize) !void {
    const until = mp.runtime.clock.nowNs() + 10 * sec;
    while (outcome.to_server < to_server or outcome.to_client < to_client) {
        if (mp.runtime.clock.nowNs() >= until) return error.NotDelivered;
        try mp.drive(100 * ms);
    }
}

/// Drives until the server no longer holds `token`'s registration, for at
/// most `ns` on the runtime's clock: established traffic wakes each drive
/// early, so a count of drives is no measure of time.
fn driveUntilGone(mp: *rt_testing.ManualPoll, server: *const ServerDriver, token: server_admission.Token, ns: i64) !void {
    const until = mp.runtime.clock.nowNs() + ns;
    while (server.server.registration(token) != null) {
        if (mp.runtime.clock.nowNs() >= until) return error.NotRetired;
        try mp.drive(100 * ms);
    }
}

fn sessionCount(server: *const ServerDriver) usize {
    var n: usize = 0;
    for (server.sessions) |s| n += @intFromBool(s.streams != null);
    return n;
}

test "a client driver is admitted by a server driver over UDP loopback" {
    try admitOverUdp(&golden_client, &golden_server, 185);
}

test "only UDP brokers scale their receive queue within fixed bounds" {
    try testing.expectEqual(64, serverPendingLimit(.udp, 4));
    try testing.expectEqual(512, serverPendingLimit(.udp, 64));
    try testing.expectEqual(1024, serverPendingLimit(.udp, std.math.maxInt(u32)));
    try testing.expectEqual(64, serverPendingLimit(.tcp, 128));
}

test "a UDP broker accepts a simultaneous burst from 128 participants before its first turn" {
    const mock = @import("../transport/mock.zig");
    const alloc = testing.allocator;
    const network = try mock.MockNetwork.init(alloc);
    defer network.deinit();
    const local = Locator.udp4(.{ 127, 0, 0, 1 }, 7501);
    const socket = try mock.MockTransport.init(alloc, network, &.{local});
    defer socket.deinit();
    var sb = @import("../runtime/backend.zig").ScriptedBackend.init(0);
    var rt = Runtime.init(sb.clock(), sb.backend(), .{ .mode = .manual });
    defer {
        rt.releaseOwner();
        while (rt.getState() != .backend_stopped) _ = rt.drive(64, 0) catch unreachable;
        rt.deinit();
    }
    var cfg = serverAdmission();
    cfg.max_registrations = 128;
    const server = try ServerDriver.create(alloc, socket.transport(), &rt, .{
        .admission = cfg,
        .local = local,
        .transport_kind = .udp,
    });
    defer server.destroy();
    defer server.stop();

    // Exercise the actual receive budget without relying on packet timing.
    const h = server.pump.rx.handler();
    var packet: [20]u8 = @splat(0);
    packet[0..4].* = "RTPS".*;
    for (0..128) |i| {
        packet[8] = @intCast(i);
        h.on_receive(h.ctx, &packet, Locator.udp4(.{ 127, 0, 0, 1 }, @intCast(8000 + i)), Channel.none);
    }
    try testing.expectEqual(0, server.pump.rx.drops.load(.monotonic));
    try testing.expectEqual(128, server.pump.context.pending);
    try testing.expectEqual(QueuedReceive.byte_limit, server.pump.budget.byte_limit);
}

test "a due timer fires while received messages keep its context busy" {
    var sb = @import("../runtime/backend.zig").ScriptedBackend.init(0);
    var rt = Runtime.init(sb.clock(), sb.backend(), .{ .mode = .manual });
    // Each received message brings the timer forward to a deadline already
    // due, as a driver's receive turn does.
    const Owner = struct {
        pump: Pump,
        fired: bool = false,

        fn onReceive(ctx: *anyopaque, _: []const u8, _: Locator, _: Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.pump.bringForward(0);
        }
        fn onTimer(t: *Timer, _: *runtime_mod.Turn) void {
            const pump: *Pump = @fieldParentPtr("timer", t);
            const self: *@This() = @fieldParentPtr("pump", pump);
            self.fired = true;
        }
    };
    var owner: Owner = .{ .pump = .{ .runtime = &rt } };
    owner.pump.init(testing.allocator, default_pending_limit, .{ .ctx = &owner, .on_receive = Owner.onReceive }, Owner.onTimer);
    owner.pump.arm(0);
    // Messages are queued before each drive, so the fire is queued behind
    // them every time.
    const h = owner.pump.rx.handler();
    for (0..4) |_| {
        if (owner.fired) break;
        for (0..2) |_| h.on_receive(h.ctx, "message", Locator.udp4(.{ 127, 0, 0, 1 }, 7400), Channel.none);
        _ = try rt.drive(64, 0);
    }
    try testing.expect(owner.fired);

    owner.pump.close();
    rt.releaseOwner();
    while (rt.getState() != .backend_stopped) _ = try rt.drive(64, 0);
    rt.deinit();
}

test "a registration whose client never confirms ACCEPT retires at its deadline, its streams with it, and the unchallenged client lapses a lease after it" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 189, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    try udp.transport().attachBackend(mp.backend());
    // Nothing the client sends once it has ACCEPT arrives, its
    // VIEW_REQUEST included.
    const AfterAccept = struct {
        client: ?*ClientDriver = null,
        fn drop(ctx: *anyopaque, _: *const Locator, _: []const u8, _: u64) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.client.?.client.phase == .established;
        }
    };
    var after_accept: AfterAccept = .{};
    const lossy = try LossyTransport.init(alloc, udp.transport(), .{ .ctx = &after_accept, .should_drop = AfterAccept.drop });
    defer lossy.deinit(alloc);

    const server_port: u16 = 7400 + 2 * 189 + 10;
    const client_port: u16 = 7400 + 2 * 190 + 10;
    var outcome: Outcome = .{};
    var server_config = serverAdmission();
    server_config.establishment_timeout_ns = 300 * ms;
    server_config.admission_retry_window_ns = 200 * ms;
    const server = try ServerDriver.create(alloc, udp.transport(), &mp.runtime, .{
        .admission = server_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .on_confirmed = .{ .ctx = &outcome, .run = Outcome.confirm },
        .seed = @splat(5),
    });
    defer server.destroy();
    var admission = clientAdmission(.udp);
    admission.requested_lease_ns = 1 * sec;
    const client = try ClientDriver.create(alloc, lossy.transport(), &mp.runtime, .{
        .admission = admission,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, client_port),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.accepted },
        .on_lost = .{ .ctx = &outcome, .run = Outcome.sessionLost },
        .seed = @splat(6),
    });
    defer client.destroy();
    after_accept.client = client;
    outcome.client = client;
    try server.start();
    defer server.stop();
    try client.start();
    defer client.stop();

    var before: u64 = 0;
    for (0..100) |_| {
        if (outcome.session != null) break;
        before = client.nowNs();
        try mp.drive(100 * ms);
    }
    const token = outcome.token orelse return error.NotEstablished;
    try testing.expect(outcome.session != null);
    // The client's first lease runs from ACCEPT and the broker's
    // establishment timeout, since it cannot be challenged before then.
    const first = 300 * ms + 1 * sec;
    const deadline = client.lease_deadline orelse return error.NoLeaseDeadline;
    try testing.expect(deadline >= before + first and deadline <= client.nowNs() + first);
    try testing.expectEqual(@as(usize, 1), sessionCount(server));
    try driveUntilGone(&mp, server, token, 3 * sec);
    try testing.expect(lossy.dropped.load(.monotonic) > 0);
    try testing.expectEqual(@as(usize, 0), sessionCount(server));
    try testing.expect(outcome.confirmed == null);
    // Never challenged, it lapses at that deadline, not before: each check
    // follows the turns that could have lapsed it, whose clocks were no
    // later.
    while (true) {
        if (outcome.lost != 0) {
            try testing.expect(client.nowNs() >= deadline);
            break;
        }
        if (client.nowNs() >= deadline + 1 * sec) return error.SessionKept;
        try mp.drive(50 * ms);
    }
    try testing.expect(outcome.lost_clean);
    try testing.expectEqual(client_admission.Failure.lease_lapsed, outcome.lost_failure);
}

test "a confirmed session holds its origin lease through the client's proofs; unproved, the broker withdraws it and its records, and the client takes it as lost" {
    const alloc = testing.allocator;
    const inventory = @import("inventory.zig");
    const origin_upload = @import("origin_upload.zig");
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 193, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    try udp.transport().attachBackend(mp.backend());
    // Established, the client's sends are lost for longer than a lease, so
    // the broker confirms, and first challenges, late. Once cut, nothing it
    // sends arrives: its proofs neither.
    const Cut = struct {
        mp: *rt_testing.ManualPoll,
        client: ?*ClientDriver = null,
        held_from: ?i64 = null,
        cut: bool = false,
        fn drop(ctx: *anyopaque, _: *const Locator, _: []const u8, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.cut) return true;
            const c = self.client orelse return false;
            if (c.client.phase != .established) return false;
            const now = self.mp.runtime.clock.nowNs();
            const from = self.held_from orelse blk: {
                self.held_from = now;
                break :blk now;
            };
            return now - from < 2500 * ms;
        }
    };
    var cut: Cut = .{ .mp = &mp };
    const lossy = try LossyTransport.init(alloc, udp.transport(), .{ .ctx = &cut, .should_drop = Cut.drop });
    defer lossy.deinit(alloc);

    const server_port: u16 = 7400 + 2 * 193 + 10;
    const client_port: u16 = 7400 + 2 * 194 + 10;
    var outcome: Outcome = .{};
    var server_config = serverAdmission();
    const establishment = 4 * sec;
    server_config.establishment_timeout_ns = establishment;
    // Room for the participant record it uploads.
    server_config.receive_limits = .{ .maximum_frame_bytes = 8192, .maximum_records = 4, .maximum_record_bytes = 1024, .maximum_inventory_bytes = 4096 };
    const server = try ServerDriver.create(alloc, udp.transport(), &mp.runtime, .{
        .admission = server_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .on_confirmed = .{ .ctx = &outcome, .run = Outcome.confirm },
        .on_frame = .{ .ctx = &outcome, .run = Outcome.serverFrame },
        .seed = @splat(7),
    });
    defer server.destroy();
    var admission = clientAdmission(.udp);
    // Short, but with a period to spare for a slow lane.
    admission.requested_lease_ns = 2 * sec;
    const client = try ClientDriver.create(alloc, lossy.transport(), &mp.runtime, .{
        .admission = admission,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, client_port),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.accepted },
        .on_frame = .{ .ctx = &outcome, .run = Outcome.clientFrame },
        .on_lost = .{ .ctx = &outcome, .run = Outcome.sessionLost },
        .seed = @splat(8),
    });
    defer client.destroy();
    cut.client = client;
    outcome.client = client;
    try server.start();
    defer server.stop();
    try client.start();
    defer client.stop();

    try waitConfirmed(&mp, &outcome);
    const token = outcome.token.?;
    const confirmed_at: u64 = @intCast(mp.runtime.clock.nowNs());
    try testing.expectEqual(2 * sec, server.server.registration(token).?.origin_lease_ns);
    // Confirmed more than a lease after it established, the client still
    // holds its session.
    try testing.expect(confirmed_at - @as(u64, @intCast(cut.held_from.?)) >= 2 * sec);
    try testing.expect(client.streams != null);

    // Past the client's first deadline, a lease after ACCEPT and the
    // establishment timeout, it is still held at both ends: the broker's
    // renewed by the client's proofs, the client's by the broker's
    // challenges.
    const held_until = cut.held_from.? + establishment + 2 * sec + 500 * ms;
    while (mp.runtime.clock.nowNs() < held_until) try mp.drive(100 * ms);
    const reg = server.server.registration(token) orelse return error.LeaseLapsed;
    try testing.expect(reg.origin_deadline > confirmed_at + 2 * sec);
    try testing.expect(outcome.proofs_to_server > 0);
    try testing.expect(client.streams != null);
    try testing.expectEqual(@as(usize, 0), outcome.lost);
    // The challenges were the driver's, not passed on.
    try testing.expectEqual(@as(usize, 0), outcome.challenges_to_client);

    // Its participant record, committed at the broker.
    const identity: origin_store.Identity = .{ .participant_guid = reg.participant_guid, .incarnation = reg.incarnation_id };
    const p_bytes = try TestSample.make(identity, .participant, identity.participant_guid, 1);
    const items = try alloc.alloc(inventory.Item, 1);
    items[0] = .{ .key = (try TestSample.record.decode(p_bytes)).key, .revision = 1, .bytes = p_bytes };
    const inventory_cut: inventory.Cut = .{ .items = items, .total_bytes = p_bytes.len };
    defer inventory_cut.deinit(alloc);
    var upload = origin_upload.Upload.init(alloc, @splat(0x3c), 4, 4);
    defer upload.deinit();
    var frames: origin_upload.Frames = .empty;
    defer origin_upload.freeFrames(alloc, &frames);
    try upload.begin(&inventory_cut, &frames);
    for (frames.items) |f| try client.streams.?.send(.state, f);
    const committed_by = mp.runtime.clock.nowNs() + 1 * sec;
    while (server.store.countOf(identity) == 0) {
        if (mp.runtime.clock.nowNs() >= committed_by) return error.NotCommitted;
        try mp.drive(100 * ms);
    }
    // A marker grants its origin what remains of its registration's lease.
    const now: u64 = @intCast(mp.runtime.clock.nowNs());
    var deadlines = try server.originDeadlines();
    defer deadlines.deinit(alloc);
    try testing.expectEqual(@as(u32, 1), deadlines.count());
    const at = deadlines.get(.{ .participant_guid = identity.participant_guid, .incarnation = identity.incarnation }).?;
    try testing.expectEqual(server.server.registration(token).?.origin_deadline, at);
    try testing.expect(at > now and at - now <= 2 * sec);

    // Unproved, the broker withdraws it, and its streams; the exact deadline
    // is server_admission's to pin, this bound only that it happens.
    const closed_before = lossy.channels_closed.load(.monotonic);
    cut.cut = true;
    try driveUntilGone(&mp, server, token, 4 * sec);
    try testing.expectEqual(@as(usize, 0), sessionCount(server));
    try testing.expectEqual(@as(usize, 0), server.store.countOf(identity));
    // Unchallenged for a lease, the client takes its session as lost: a
    // lease after the last challenge, sent at most a period before the
    // broker withdrew it. It closes its channel, which over TCP is its
    // connection, and backs off to be admitted afresh.
    const until = mp.runtime.clock.nowNs() + 2 * sec + 600 * ms;
    while (outcome.lost == 0) {
        if (mp.runtime.clock.nowNs() >= until) return error.SessionKept;
        try mp.drive(100 * ms);
    }
    try testing.expectEqual(@as(usize, 1), outcome.lost);
    try testing.expect(outcome.lost_clean);
    try testing.expectEqual(client_admission.Failure.lease_lapsed, outcome.lost_failure);
    try testing.expect(lossy.channels_closed.load(.monotonic) > closed_before);

    // Reachable again, it is: a fresh attempt on a new channel, a new
    // session, confirmed and challenged.
    const first_session = outcome.session.?.session_id;
    const proofs_before = outcome.proofs_to_server;
    cut.cut = false;
    const again_by = mp.runtime.clock.nowNs() + 8 * sec;
    while (outcome.confirmations < 2 or client.challenges < 1) {
        if (mp.runtime.clock.nowNs() >= again_by) return error.NotReadmitted;
        try mp.drive(100 * ms);
    }
    // Challenged at confirmation, it has not yet lasted: lost now, it would
    // back off as after the failed attempts.
    if (client.challenges == 1) try testing.expect(client.client.failures_in_row != 0);
    while (client.challenges < 2) {
        if (mp.runtime.clock.nowNs() >= again_by) return error.NotRenewed;
        try mp.drive(100 * ms);
    }
    try testing.expectEqual(client_admission.Phase.established, client.client.phase);
    try testing.expect(client.streams != null and !client.channel.isNone());
    try testing.expectEqual(client_admission.Failure.none, client.client.failure);
    // Renewed a period after confirmation, it proved itself: the backoff
    // after the attempts the cut failed starts over.
    try testing.expect(outcome.proofs_to_server > proofs_before);
    try testing.expectEqual(@as(u32, 0), client.client.failures_in_row);
    try testing.expect(!std.mem.eql(u8, &first_session, &outcome.session.?.session_id));
    try testing.expectEqual(@as(usize, 1), sessionCount(server));
    try testing.expectEqual(@as(usize, 1), outcome.lost);
}

test "an admitted client's inventory commits at the broker, the reply held until ACCEPT is confirmed, and its records go with its session, lost when its replies cannot be kept" {
    const alloc = testing.allocator;
    const record = @import("origin_record.zig");
    const inventory = @import("inventory.zig");
    const origin_upload = @import("origin_upload.zig");
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 194, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    try udp.transport().attachBackend(mp.backend());
    // The client's CONTROL messages, its VIEW_REQUEST among them, are held
    // back while `block` is set.
    // Later, its CONTROL reader's acknowledgements, while `block_acks` is.
    const Policy = struct {
        control_writer: ?[4]u8 = null,
        block: bool = true,
        control_reader: ?[4]u8 = null,
        block_acks: bool = false,
        fn drop(ctx: *anyopaque, _: *const Locator, msg: []const u8, _: u64) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            if (self.block_acks) if (self.control_reader) |id| if (std.mem.indexOf(u8, msg, &id) != null) return true;
            const id = self.control_writer orelse return false;
            return self.block and std.mem.indexOf(u8, msg, &id) != null;
        }
    };
    var policy: Policy = .{};
    const lossy = try LossyTransport.init(alloc, udp.transport(), .{ .ctx = &policy, .should_drop = Policy.drop });
    defer lossy.deinit(alloc);
    // What the broker answers.
    const Answers = struct {
        replies: std.ArrayList(struct { wire.Operation, wire.schema.CommitReply, u64 }) = .empty,
        fn onFrame(ctx: *anyopaque, class: established.Class, frame: wire.Frame) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (class != .control) return;
            const env = wire.decodeEnvelope(frame) catch return;
            switch (frame.operation) {
                .commit => {
                    var v: wire.schema.CommitReply.View = .{};
                    env.decodeBody(wire.schema.CommitReply, &v, std.mem.Allocator.failing) catch return;
                    const c: wire.schema.CommitReply = .{ .related_request = v.related_request, .commit_kind = v.commit_kind, .store_cut = v.store_cut, .inventory_generation = v.inventory_generation, .origin_revision = v.origin_revision };
                    self.replies.append(testing.allocator, .{ .commit, c, 0 }) catch {};
                },
                .reject => {
                    var v: wire.schema.RejectReply.View = .{};
                    env.decodeBody(wire.schema.RejectReply, &v, std.mem.Allocator.failing) catch return;
                    self.replies.append(testing.allocator, .{ .reject, .{ .related_request = v.failure.related_request }, v.failure.error_code }) catch {};
                },
                else => {},
            }
        }
    };
    var answers: Answers = .{};
    defer answers.replies.deinit(alloc);
    // Counts the client's turns; once `wake_inside`, wakes it from one.
    const Turns = struct {
        driver: ?*ClientDriver = null,
        count: usize = 0,
        wake_inside: bool = false,
        fn run(ctx: *anyopaque) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.wake_inside) {
                self.wake_inside = false;
                self.driver.?.wake();
            }
            return null;
        }
    };
    var turns: Turns = .{};

    const server_port: u16 = 7400 + 2 * 194 + 10;
    const client_port: u16 = 7400 + 2 * 195 + 10;
    var outcome: Outcome = .{};
    var server_config = serverAdmission();
    server_config.receive_limits = .{ .maximum_frame_bytes = 8192, .maximum_records = 4, .maximum_record_bytes = 1024, .maximum_inventory_bytes = 4096 };
    const server = try ServerDriver.create(alloc, udp.transport(), &mp.runtime, .{
        .admission = server_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .on_confirmed = .{ .ctx = &outcome, .run = Outcome.confirm },
        .seed = @splat(7),
    });
    defer server.destroy();
    const client = try ClientDriver.create(alloc, lossy.transport(), &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, client_port),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.accepted },
        .on_frame = .{ .ctx = &answers, .run = Answers.onFrame },
        .on_turn = .{ .ctx = &turns, .run = Turns.run },
        .seed = @splat(8),
    });
    defer client.destroy();
    turns.driver = client;
    try server.start();
    defer server.stop();
    try client.start();
    defer client.stop();
    for (0..100) |_| {
        if (outcome.token != null) break;
        try mp.drive(100 * ms);
    }
    const token = outcome.token orelse return error.NotAdmitted;
    const reg = server.server.registration(token).?;
    const identity: origin_store.Identity = .{ .participant_guid = reg.participant_guid, .incarnation = reg.incarnation_id };
    policy.control_writer = reg.client_endpoints[0].writer_guid[12..16].*;
    for (0..100) |_| {
        if (outcome.session != null) break;
        try mp.drive(100 * ms);
    }
    _ = outcome.session orelse return error.NotEstablished;

    // Established, the client has no deadline due soon: a wake from inside
    // a turn still brings another.
    for (0..5) |_| try mp.drive(10 * ms);
    const before = turns.count;
    turns.wake_inside = true;
    client.wake();
    for (0..20) |_| {
        if (turns.count >= before + 2) break;
        try mp.drive(10 * ms);
    }
    try testing.expectEqual(before + 2, turns.count);

    // A participant record, and later a writer's.
    const Sample = TestSample;
    const p_bytes = try Sample.make(identity, .participant, identity.participant_guid, 1);
    const p_key = (try record.decode(p_bytes)).key;
    const items = try alloc.alloc(inventory.Item, 1);
    items[0] = .{ .key = p_key, .revision = 1, .bytes = p_bytes };
    const cut: inventory.Cut = .{ .items = items, .total_bytes = p_bytes.len };
    defer cut.deinit(alloc);
    var upload = origin_upload.Upload.init(alloc, @splat(0x3c), 4, 4);
    defer upload.deinit();
    var frames: origin_upload.Frames = .empty;
    defer origin_upload.freeFrames(alloc, &frames);
    try upload.begin(&cut, &frames);
    for (frames.items) |f| try client.streams.?.send(.state, f);

    // Committed while ACCEPT is unconfirmed; the COMMIT waits for it.
    const until = mp.runtime.clock.nowNs() + 10 * sec;
    while (server.store.countOf(identity) == 0) {
        if (mp.runtime.clock.nowNs() >= until) return error.NotCommitted;
        try mp.drive(100 * ms);
    }
    try testing.expect(outcome.confirmed == null);
    const session = for (server.sessions) |*sn| {
        if (sn.streams != null) break sn;
    } else return error.NoSession;
    try testing.expectEqual(@as(usize, 1), session.early.items.len);
    policy.block = false;
    while (answers.replies.items.len == 0) {
        if (mp.runtime.clock.nowNs() >= until) return error.NoReply;
        try mp.drive(100 * ms);
    }
    try testing.expect(outcome.confirmed != null);
    try testing.expectEqual(@as(usize, 0), session.early.items.len);
    try testing.expectEqual(wire.Operation.commit, answers.replies.items[0][0]);
    freeFramesInPlace(alloc, &frames);
    try upload.onCommit(answers.replies.items[0][1], &frames);
    try testing.expectEqual(origin_upload.State.committed, upload.state);

    // Then a MUTATE, and a malformed one.
    var wguid = identity.participant_guid;
    wguid[12..16].* = .{ 0, 0, 1, 2 };
    const w_bytes = try Sample.make(identity, .writer, wguid, 2);
    defer alloc.free(w_bytes);
    try upload.change(.{ .key = (try record.decode(w_bytes)).key, .revision = 2, .change = .upsert, .bytes = w_bytes }, &frames);
    for (frames.items) |f| try client.streams.?.send(.state, f);
    var junk: [64]u8 = undefined;
    try client.streams.?.send(.state, try wire.writeEnvelope(&junk, .mutate, @splat(1), &.{}, wire.schema.InventoryEnd{}));
    while (answers.replies.items.len < 3) {
        if (mp.runtime.clock.nowNs() >= until) return error.NoReply;
        try mp.drive(100 * ms);
    }
    try testing.expectEqual(wire.Operation.commit, answers.replies.items[1][0]);
    try testing.expectEqual(@as(u64, 2), answers.replies.items[1][1].origin_revision);
    try testing.expectEqual(wire.Operation.reject, answers.replies.items[2][0]);
    try testing.expectEqual(@as(u64, wire.schema.ERROR_MALFORMED), answers.replies.items[2][2]);
    try testing.expectEqual(@as(usize, 2), server.store.countOf(identity));

    // Unacknowledged, the broker's replies fill its writer and its queue;
    // the next it cannot keep closes the session, and its records go.
    policy.control_reader = reg.client_endpoints[0].reader_guid[12..16].*;
    policy.block_acks = true;
    var sent: usize = 0;
    while (server.server.registration(token) != null) {
        if (mp.runtime.clock.nowNs() >= until + 20 * sec) return error.StillRegistered;
        for (0..16) |_| {
            client.streams.?.send(.state, try wire.writeEnvelope(&junk, .mutate, @splat(2), &.{}, wire.schema.InventoryEnd{})) catch break;
            sent += 1;
        }
        try mp.drive(20 * ms);
    }
    try testing.expect(sent > queued_reply_limit);
    server.retireSessions();
    try testing.expectEqual(@as(usize, 0), server.store.countOf(identity));
}

/// A participant or writer origin record of `owner`'s, in the admitted
/// domain, for uploads.
const TestSample = struct {
    const record = @import("origin_record.zig");
    const origin = @import("../discovery/origin.zig");

    fn make(owner: origin_store.Identity, kind: record.RecordKind, entity: [16]u8, revision: u64) ![]u8 {
        var buf: [80]u8 = undefined;
        buf[0..4].* = .{ 0, 0x03, 0, 0 };
        std.mem.writeInt(u16, buf[4..6], if (kind == .participant) 0x0050 else 0x005a, .little);
        std.mem.writeInt(u16, buf[6..8], 16, .little);
        buf[8..24].* = entity;
        buf[24..52].* = (origin.Version{ .incarnation = owner.incarnation, .revision = revision }).encode(.little);
        // The admitted domain: 7, "prod".
        buf[52..60].* = .{ 0x0f, 0, 4, 0, 7, 0, 0, 0 };
        buf[60..76].* = .{ 0x14, 0x40, 12, 0, 5, 0, 0, 0, 'p', 'r', 'o', 'd', 0, 0, 0, 0 };
        buf[76..80].* = .{ 1, 0, 0, 0 };
        return record.encode(testing.allocator, .{
            .key = .{ .participant_guid = owner.participant_guid, .incarnation = owner.incarnation, .kind = kind, .entity_guid = entity },
            .revision = revision,
            .change = .upsert,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = &record.metadata_full_data,
            .payload = &buf,
        });
    }
};

fn freeFramesInPlace(alloc: std.mem.Allocator, frames: *@import("origin_upload.zig").Frames) void {
    for (frames.items) |f| alloc.free(f);
    frames.clearRetainingCapacity();
}

test "a registration that expires in the receive admitting another gives its streams up first" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 200, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    try udp.transport().attachBackend(mp.backend());
    // A never confirms. B's REGISTER arrives only once A's deadline has
    // passed, and nothing else reaches the broker before it.
    const Policy = struct {
        a: ?*ClientDriver = null,
        b: ?*ClientDriver = null,
        runtime: *Runtime,
        a_deadline: u64 = std.math.maxInt(u64),
        fn dropA(ctx: *anyopaque, _: *const Locator, _: []const u8, _: u64) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.a.?.client.phase == .established;
        }
        fn dropB(ctx: *anyopaque, _: *const Locator, _: []const u8, _: u64) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            const now: u64 = @intCast(self.runtime.clock.nowNs());
            return self.b.?.client.phase == .registering and now <= self.a_deadline;
        }
    };
    var policy: Policy = .{ .runtime = &mp.runtime };
    const lossy_a = try LossyTransport.init(alloc, udp.transport(), .{ .ctx = &policy, .should_drop = Policy.dropA });
    defer lossy_a.deinit(alloc);
    const lossy_b = try LossyTransport.init(alloc, udp.transport(), .{ .ctx = &policy, .should_drop = Policy.dropB });
    defer lossy_b.deinit(alloc);

    const server_port: u16 = 7400 + 2 * 200 + 10;
    var server_outcome: Outcome = .{};
    var server_config = serverAdmission();
    server_config.max_registrations = 1;
    server_config.establishment_timeout_ns = 300 * ms;
    server_config.admission_retry_window_ns = 200 * ms;
    const server = try ServerDriver.create(alloc, udp.transport(), &mp.runtime, .{
        .admission = server_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &server_outcome, .run = Outcome.admitted },
        .on_confirmed = .{ .ctx = &server_outcome, .run = Outcome.confirm },
        .seed = @splat(5),
    });
    defer server.destroy();
    var a_outcome: Outcome = .{};
    const a = try ClientDriver.create(alloc, lossy_a.transport(), &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7400 + 2 * 201 + 10),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &a_outcome, .run = Outcome.accepted },
        .seed = @splat(6),
    });
    defer a.destroy();
    // B: another participant.
    var b_sample = golden_client;
    b_sample[19] ^= 0xff;
    var b_admission = clientAdmission(.udp);
    b_admission.client_sample = &b_sample;
    b_admission.guid_prefix = b_sample[8..20].*;
    b_admission.incarnation_id = @splat(0x78);
    var b_outcome: Outcome = .{};
    const b = try ClientDriver.create(alloc, lossy_b.transport(), &mp.runtime, .{
        .admission = b_admission,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7400 + 2 * 202 + 10),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &b_outcome, .run = Outcome.accepted },
        .seed = @splat(7),
    });
    defer b.destroy();
    policy.a = a;
    policy.b = b;
    try server.start();
    defer server.stop();
    try a.start();
    defer a.stop();

    const until = mp.runtime.clock.nowNs() + 10 * sec;
    while (a_outcome.session == null) {
        if (mp.runtime.clock.nowNs() >= until) return error.NotEstablished;
        try mp.drive(100 * ms);
    }
    const a_token = server_outcome.token.?;
    policy.a_deadline = server.server.registration(a_token).?.establishment_deadline;
    // The broker's timer stays quiet, so only a receive retires A.
    {
        server.pump.mu.lock();
        defer server.pump.mu.unlock();
        server.pump.stopping = true;
        mp.runtime.cancelTimer(&server.pump.timer);
    }
    try b.start();
    defer b.stop();
    while (server_outcome.confirmed == null) {
        if (mp.runtime.clock.nowNs() >= until) return error.NotConfirmed;
        try mp.drive(100 * ms);
    }
    try testing.expect(server.server.registration(a_token) == null);
    try testing.expect(b_outcome.session != null);
    try testing.expectEqual(@as(usize, 1), sessionCount(server));
    try testing.expect(lossy_b.dropped.load(.monotonic) > 0);
    server.pump.stopping = false;
}

test "samples larger than a typical datagram are still admitted: the drivers size their buffers from them" {
    const client_sample = try padded(testing.allocator, &golden_client, 3000);
    defer testing.allocator.free(client_sample);
    const server_sample = try padded(testing.allocator, &golden_server, 3000);
    defer testing.allocator.free(server_sample);
    try admitOverUdp(client_sample, server_sample, 191);
}

test "a broker whose largest offer or reply Frame cannot be one DATA message is refused at create" {
    const alloc = testing.allocator;
    // Fits a DATA alone, but not with the largest offer parameter.
    const sample = try padded(alloc, &golden_server, 65000);
    defer alloc.free(sample);
    try testing.expect(try bootstrap.messageLen(0, sample.len) > 0);
    var config = serverAdmission();
    config.server_sample = sample;
    try testing.expectError(error.NoSpaceLeft, ServerDriver.create(alloc, undefined, undefined, .{
        .admission = config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7001),
        .transport_kind = .udp,
    }));
    config = serverAdmission();
    config.max_reply_frame_bytes = 70000;
    try testing.expectError(error.NoSpaceLeft, ServerDriver.create(alloc, undefined, undefined, .{
        .admission = config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7001),
        .transport_kind = .udp,
    }));
}

test "a channel that closes before the first attempt leaves that attempt to start, on a channel of its own" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 197, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    try udp.transport().attachBackend(mp.backend());
    const client = try ClientDriver.create(alloc, udp.transport(), &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7400 + 2 * 197 + 10),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, 7400 + 2 * 198 + 10),
        .seed = @splat(10),
    });
    defer client.destroy();
    try client.start();
    defer client.stop();

    // As the context would run it, ahead of the startup timer's fire.
    ClientDriver.onChannelClosed(client, client.channel);
    try testing.expect(client.channel.isNone());
    try testing.expect(client.pump.timer.armed);
    for (0..10) |_| {
        if (client.client.phase != .idle) break;
        try mp.drive(10 * ms);
    }
    try testing.expectEqual(client_admission.Phase.introducing, client.client.phase);
    try testing.expect(!client.channel.isNone());
}

test "a close reported while start opens the channel is not read against start's store of it" {
    // Under ThreadSanitizer: the context reads `channel` for the close on
    // another thread, with nothing ordering that read and start's store.
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 193, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    try udp.transport().attachBackend(mp.backend());

    // The UDP transport, but its first open_channel also reports that
    // channel closed to the listening driver, and its clock holds `start` once,
    // past its store of the channel, until the context has run the close.
    const Hook = struct {
        var inner: *const Transport.Vtable = undefined;
        var vtable: Transport.Vtable = undefined;
        var handler: ?ReceiveHandler = null;
        var inner_clock: @import("../util/time.zig").Clock = undefined;
        var opened: std.atomic.Value(bool) = .init(false);
        var closed_run: std.atomic.Value(bool) = .init(false);
        threadlocal var hold_next_now: bool = false;

        fn listen(ctx: *anyopaque, loc: *const Locator, h: ReceiveHandler) anyerror!void {
            try inner.listen(ctx, loc, h);
            handler = h;
        }
        fn openChannel(ctx: *anyopaque, local: *const Locator, remote: *const Locator) anyerror!Channel {
            const ch = try inner.open_channel.?(ctx, local, remote);
            // Only start's: later attempts' channels stay open.
            if (opened.load(.acquire)) return ch;
            const h = handler orelse return ch;
            h.on_channel_closed.?(h.ctx, ch);
            hold_next_now = true;
            opened.store(true, .release);
            return ch;
        }
        fn nowNs(_: *anyopaque) i64 {
            if (hold_next_now) {
                hold_next_now = false;
                while (!closed_run.load(.acquire)) std.Thread.yield() catch {};
            }
            return inner_clock.nowNs();
        }
        fn sleepNs(_: *anyopaque, d: i64) void {
            inner_clock.sleepNs(d);
        }
        const clock_vtable: @import("../util/time.zig").Clock.Vtable = .{ .now_ns = nowNs, .sleep_ns = sleepNs };
    };
    const t = udp.transport();
    Hook.inner = t.vtable;
    Hook.vtable = t.vtable.*;
    Hook.vtable.listen = Hook.listen;
    Hook.vtable.open_channel = Hook.openChannel;
    const hooked: Transport = .{ .ctx = t.ctx, .vtable = &Hook.vtable };
    Hook.inner_clock = mp.runtime.clock;
    mp.runtime.clock = .{ .ctx = undefined, .vtable = &Hook.clock_vtable };
    defer mp.runtime.clock = Hook.inner_clock;

    const local = Locator.udp4(.{ 0, 0, 0, 0 }, 7400 + 2 * 193 + 10);
    // The listened port has a socket for the channel before the driver's
    // own listen.
    const Ignore = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: Channel) void {}
    };
    var keep_ctx: u8 = 0;
    const keep: ReceiveHandler = .{ .ctx = &keep_ctx, .on_receive = Ignore.f };
    try t.listen(&local, keep);
    defer t.unlisten(&local, keep);
    const client = try ClientDriver.create(alloc, hooked, &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = local,
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, 7400 + 2 * 194 + 10),
        .seed = @splat(12),
    });
    defer client.destroy();

    const Drive = struct {
        fn run(p: *rt_testing.ManualPoll) void {
            while (!Hook.opened.load(.acquire)) std.Thread.yield() catch {};
            // Runs the close, queued to the driver's context.
            p.drive(0) catch {};
            Hook.closed_run.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Drive.run, .{&mp});
    client.start() catch |err| {
        Hook.closed_run.store(true, .release);
        thread.join();
        return err;
    };
    defer client.stop();
    thread.join();
    // Whether the close was seen or not, the first attempt goes out.
    for (0..10) |_| {
        if (client.client.phase != .idle) break;
        try mp.drive(10 * ms);
    }
    try testing.expectEqual(client_admission.Phase.introducing, client.client.phase);
}

test "a sample that cannot be a DATA payload is refused at create, not on the first send" {
    const alloc = testing.allocator;
    var client_config = clientAdmission(.udp);
    client_config.client_sample = golden_client[0 .. golden_client.len - 1];
    try testing.expectError(error.Unaligned, ClientDriver.create(alloc, undefined, undefined, .{
        .admission = client_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7000),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, 7001),
    }));
    var server_config = serverAdmission();
    server_config.server_sample = golden_server[0 .. golden_server.len - 2];
    try testing.expectError(error.Unaligned, ServerDriver.create(alloc, undefined, undefined, .{
        .admission = server_config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7001),
        .transport_kind = .udp,
    }));
}

test "a client driver refuses a directed request past its message budget, and gives admission the rest for frames" {
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(testing.allocator);
    defer mp.deinit();
    var param_buf: [request_parameter_capacity]u8 = undefined;
    const param = try intro.writeParameter(&param_buf, .little, intro.pid_request, wire.schema.ServiceRequestContext{});
    const exact = try bootstrap.messageLen(param.len, golden_client.len);
    const config: ClientDriver.Config = .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7000),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, 7001),
    };
    var over = config;
    over.max_message_bytes = exact - 1;
    try testing.expectError(error.MessageTooLarge, ClientDriver.create(testing.allocator, undefined, &mp.runtime, over));
    var fits = config;
    fits.max_message_bytes = exact;
    const client = try ClientDriver.create(testing.allocator, undefined, &mp.runtime, fits);
    defer client.destroy();
    try testing.expectEqual(exact - bootstrap.introduction_overhead, client.config.admission.send_frame_limit);
}

test "a client driver refuses big-endian requests, which its little-endian directed SPDP cannot carry" {
    var config = clientAdmission(.udp);
    config.inline_endian = .big;
    try testing.expectError(error.UnsupportedEndian, ClientDriver.create(testing.allocator, undefined, undefined, .{
        .admission = config,
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, 7000),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, 7001),
    }));
}

test "a client driver is admitted by a server driver over TCP, on a connection of its own, which the broker forgets once it closes" {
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
        .on_confirmed = .{ .ctx = &outcome, .run = Outcome.confirm },
        .seed = @splat(3),
    });
    defer server.destroy();
    const client = try ClientDriver.create(alloc, client_tcp.transport(), &mp.runtime, .{
        .admission = clientAdmission(.tcp),
        .local = Locator.tcp4(.{ 127, 0, 0, 1 }, client_port),
        .broker = Locator.tcp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.accepted },
        .seed = @splat(4),
    });
    defer client.destroy();
    try server.start();
    defer server.stop();
    try client.start();
    var client_running = true;
    defer if (client_running) client.stop();

    for (0..100) |_| {
        if (outcome.session != null) break;
        try mp.drive(100 * ms);
    }
    const session = outcome.session orelse return error.NotEstablished;
    const token = outcome.token.?;
    try testing.expectEqualSlices(u8, &token.session_id, &session.session_id);
    {
        // Ordinary sends never used the client's connection.
        client_tcp.conn_mu.lock();
        defer client_tcp.conn_mu.unlock();
        try testing.expectEqual(@as(usize, 0), client_tcp.connections.count());
    }

    // Confirmed over the same connection.
    try waitConfirmed(&mp, &outcome);
    try testing.expect(server.server.registration(token).?.confirmed);
    try testing.expectEqual(@as(usize, 1), sessionCount(server));

    // The registration and its streams go with the connection.
    client.stop();
    client_running = false;
    try driveUntilGone(&mp, server, token, 2 * sec);
    try testing.expectEqual(@as(usize, 0), sessionCount(server));
}

test "a TCP client opens a connection for each attempt, so it reaches a broker that starts late" {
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

    const server_port: u16 = 7400 + 2 * 193 + 10;
    const client_port: u16 = 7400 + 2 * 194 + 10;
    var outcome: Outcome = .{};
    const server = try ServerDriver.create(alloc, server_tcp.transport(), &mp.runtime, .{
        .admission = serverAdmission(),
        .local = Locator.tcp4(.{ 127, 0, 0, 1 }, server_port),
        .transport_kind = .tcp,
        .on_admitted = .{ .ctx = &outcome, .run = Outcome.admitted },
        .seed = @splat(6),
    });
    defer server.destroy();
    const client = try ClientDriver.create(alloc, client_tcp.transport(), &mp.runtime, .{
        .admission = clientAdmission(.tcp),
        .local = Locator.tcp4(.{ 127, 0, 0, 1 }, client_port),
        .broker = Locator.tcp4(.{ 127, 0, 0, 1 }, server_port),
        .on_established = .{ .ctx = &outcome, .run = Outcome.accepted },
        .seed = @splat(7),
    });
    defer client.destroy();
    // Nothing listens yet: the first connection is refused.
    try client.start();
    defer client.stop();
    for (0..100) |_| {
        if (client.client.failures_in_row != 0) break;
        try mp.drive(100 * ms);
    }
    try testing.expect(client.client.failures_in_row != 0);

    try server.start();
    defer server.stop();
    for (0..100) |_| {
        if (outcome.session != null) break;
        try mp.drive(100 * ms);
    }
    try testing.expect(outcome.session != null);
}

test "stopping a driver while one of its turns runs elsewhere leaves its timer unarmed" {
    const alloc = testing.allocator;
    var mp: rt_testing.ManualPoll = undefined;
    try mp.init(alloc);
    defer mp.deinit();
    const udp = try UdpTransport.init(alloc, .{ .participant_id = 195, .ipv6_enabled = false }, 0, null);
    defer udp.deinit();
    const t = udp.transport();
    try t.attachBackend(mp.backend());

    // The broker's admission turn waits in `on_admitted` until `stop` has
    // cancelled the timer; the turn then arms it for the registration's
    // establishment deadline, unless stopping.
    const Blocking = struct {
        server: *ServerDriver = undefined,
        in_turn: std.atomic.Value(bool) = .init(false),
        fn admitted(ctx: *anyopaque, _: server_admission.Token) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.in_turn.store(true, .release);
            while (self.server.pump.context.getLifecycle() == .open) std.Thread.yield() catch {};
        }
    };
    var blocking: Blocking = .{};
    const server_port: u16 = 7400 + 2 * 195 + 10;
    const client_port: u16 = 7400 + 2 * 196 + 10;
    const server = try ServerDriver.create(alloc, t, &mp.runtime, .{
        .admission = serverAdmission(),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, server_port),
        .transport_kind = .udp,
        .on_admitted = .{ .ctx = &blocking, .run = Blocking.admitted },
        .seed = @splat(8),
    });
    defer server.destroy();
    blocking.server = server;
    const client = try ClientDriver.create(alloc, t, &mp.runtime, .{
        .admission = clientAdmission(.udp),
        .local = Locator.udp4(.{ 0, 0, 0, 0 }, client_port),
        .broker = Locator.udp4(.{ 127, 0, 0, 1 }, server_port),
        .seed = @splat(9),
    });
    defer client.destroy();
    try server.start();
    var server_running = true;
    defer if (server_running) server.stop();
    try client.start();
    defer client.stop();

    const Drive = struct {
        stop: std.atomic.Value(bool) = .init(false),
        gave_up: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This(), p: *rt_testing.ManualPoll) void {
            for (0..500) |_| {
                if (self.stop.load(.acquire)) return;
                p.drive(10 * ms) catch break;
            }
            self.gave_up.store(true, .release);
        }
    };
    var drive: Drive = .{};
    const thread = try std.Thread.spawn(.{}, Drive.run, .{ &drive, &mp });
    while (!blocking.in_turn.load(.acquire) and !drive.gave_up.load(.acquire)) std.Thread.yield() catch {};
    const admitted = blocking.in_turn.load(.acquire);
    if (admitted) {
        server.stop();
        server_running = false;
    }
    drive.stop.store(true, .release);
    thread.join();
    try testing.expect(admitted);
    try testing.expect(!server.pump.timer.armed);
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

test "the broker keys a path by its channel's slot as well as the slot's generation" {
    const a = ServerDriver.pathGeneration(.{ .token = 1, .generation = 1 });
    try testing.expect(a != ServerDriver.pathGeneration(.{ .token = 2, .generation = 1 }));
    try testing.expect(a != ServerDriver.pathGeneration(.{ .token = 1, .generation = 2 }));
}
