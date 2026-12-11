//! Broker server admission: the broker side of service introduction, path
//! validation and REGISTER for one scope (docs/design/broker/protocol.md
//! "Bounded validated introduction record", "Broker path validation and
//! protection provider contract", "Deadline relationships" and "Broker
//! admission, identity and reconnect").
//!
//! The state machine does no I/O and reads no clock. Its owner feeds it the
//! monotonic time, directed SPDP requests and bootstrap Frames with the
//! `Path` each arrived on, and sends each `Reply` back on that path. It
//! keeps bounded tables, sized at `init`:
//!
//! * pending challenges (UDP): the validated request, a random 32-byte
//!   cookie and an absolute expiry. After the response the record stays as
//!   the consumed-cookie guard until that expiry;
//! * introductions: the offer and, once REGISTER consumed it, the retained
//!   outcome, replayed to an identical retry until the result deadline;
//! * registrations: one per participant GUID, unconfirmed until the owner
//!   sees its first established control message. A confirmed one holds an
//!   origin lease (protocol.md "Origin lease renewal"): at confirmation and
//!   then each renewal period the owner sends the nonce `nextChallenge`
//!   issues, and a timely proof of it sets the deadline to its send time
//!   plus the lease. Past the deadline the registration expires.
//!
//! Lookup never creates state: an unknown cookie or introduction ID gets
//! silence. Duplicates never extend a deadline.

const std = @import("std");
const wire = @import("wire.zig");
const intro = @import("introduction.zig");
const schema = wire.schema;

pub const Transport = intro.Transport;

/// Where a message arrived, and so where its reply goes.
pub const Path = struct {
    transport: Transport,
    /// The local socket (UDP) or accepted connection (TCP) lifetime. Closing
    /// it (`pathClosed`) drops everything bound to it.
    generation: u64,
    /// The observed remote address, normalized by the owner (family, port,
    /// address, IPv6 scope). Never an advertised locator.
    remote: [32]u8 = @splat(0),

    pub fn eql(a: *const Path, b: *const Path) bool {
        return a.transport == b.transport and a.generation == b.generation and std.mem.eql(u8, &a.remote, &b.remote);
    }
};

pub const Config = struct {
    domain_id: u32,
    domain_tag: []const u8,
    /// The broker service participant's canonical SPDP payload, encapsulation
    /// included. Its broker discovery descriptor (server role) is what this
    /// broker offers. Borrowed for the broker's lifetime.
    server_sample: []const u8,
    /// View modes this broker serves.
    view_modes: []const u16 = &.{ schema.VIEW_ALL, schema.VIEW_TOPIC_CANDIDATES, schema.VIEW_TOPIC_PARTITION_CANDIDATES },
    /// What this broker receives on established endpoints, sent in ACCEPT.
    receive_limits: schema.ReceiveLimits,
    /// Requested leases are clamped into this range, then capped by the
    /// participant lease the client's SPDP advertises (one below
    /// `min_lease_ns` is refused UNSUPPORTED); renewal is a third.
    min_lease_ns: u64,
    max_lease_ns: u64,
    establishment_timeout_ns: u64,
    /// At most `establishment_timeout_ns`.
    admission_retry_window_ns: u64,
    cookie_lifetime_ns: u64,
    introduction_lifetime_ns: u64,
    /// The largest bootstrap Frame this broker sends, after the owner's RTPS
    /// and transport overhead. ACCEPT must fit it.
    max_reply_frame_bytes: usize,
    /// What the owner adds around each bootstrap Frame it sends (RTPS
    /// header, submessages, encapsulation). A challenge's charge against
    /// its credit includes it, so the 1:1 limit holds for whole messages.
    reply_overhead_bytes: usize,
    /// Larger client SPDP payloads are dropped before parsing.
    max_client_sample_bytes: usize = 4096,
    max_pending: u32,
    max_introductions: u32,
    max_registrations: u32,
};

/// Identifies one admission; callbacks carry it so a stale one cannot touch
/// a newer registration of the same participant.
pub const Token = struct {
    session_id: schema.Id128,
    owner_generation: u64,

    pub fn eql(a: Token, b: Token) bool {
        return a.owner_generation == b.owner_generation and std.mem.eql(u8, &a.session_id, &b.session_id);
    }
};

pub const Registration = struct {
    token: Token,
    participant_guid: [16]u8,
    incarnation_id: schema.Id128,
    path: Path,
    confirmed: bool,
    /// Unconfirmed registrations retire here.
    establishment_deadline: u64,
    /// Confirmed ones, here: set at confirmation, then by each timely
    /// proof of a lease challenge.
    origin_deadline: u64 = 0,
    version: intro.Version,
    features: schema.FeatureIds,
    view_mode: u16,
    origin_lease_ns: u64,
    renewal_period_ns: u64,
    /// CONTROL then STATE, each pair owned by its side.
    client_endpoints: [2]schema.ControlEndpointPair,
    broker_endpoints: [2]schema.ControlEndpointPair,
    client_receive_limits: schema.ReceiveLimits,
};

/// What the owner sends on the request's path. Slices are valid until the
/// next call.
pub const Reply = union(enum) {
    none,
    /// A directed SPDP reply: `config.server_sample`, with this offer
    /// parameter (then the sentinel) in little-endian inline QoS.
    send_offer: []const u8,
    /// A bootstrap Frame: PATH_CHALLENGE, a replayed ACCEPT, or
    /// ADMISSION_REJECT.
    send_frame: []const u8,
    /// ACCEPT for a newly committed registration.
    admitted: struct { frame: []const u8, token: Token },
};

/// A LEASE_CHALLENGE the owner sends on the registration's CONTROL stream.
pub const Challenge = struct {
    token: Token,
    nonce: schema.Id128,
};

pub const InitError = error{ InvalidServerSample, InvalidConfig, AcceptTooLarge, OutOfMemory };

const cookie_len = 32;
const reply_capacity = 1024;
const scratch_capacity = 512;
/// The largest offer parameter a server sends (`Reply.send_offer`).
pub const max_offer_parameter_bytes = scratch_capacity;

/// The client as its validated SPDP introduced it.
const Introduced = struct {
    guid: [16]u8,
    incarnation_id: ?schema.Id128,
    /// The participant lease its SPDP advertises; null for infinite.
    lease_ns: ?u64,
    sample_digest: intro.Digest,
    descriptor: schema.ServiceDescriptor,
};

const Pending = struct {
    state: enum { free, pending, consumed } = .free,
    path: Path = undefined,
    request: schema.ServiceRequestContext = .{},
    path_digest: intro.Digest = undefined,
    cookie: [cookie_len]u8 = undefined,
    /// From the first issue; never extended.
    expiry: u64 = 0,
    /// Response bytes the received requests still allow (1:1).
    credit: u64 = 0,
    client: Introduced = undefined,
    /// Once consumed: the introduction the response created.
    introduction_id: schema.Id128 = undefined,
};

const Introduction = struct {
    state: enum { free, offered, consumed } = .free,
    id: schema.Id128 = undefined,
    path: Path = undefined,
    request: schema.ServiceRequestContext = .{},
    path_digest: intro.Digest = undefined,
    client: Introduced = undefined,
    /// Offered: the admission cutoff.
    expiry: u64 = 0,
    /// Consumed: the REGISTER that consumed it and its retained outcome.
    binding: intro.Digest = undefined,
    result_deadline: u64 = 0,
    token: ?Token = null,
    reply: [reply_capacity]u8 = undefined,
    /// 0 for a silent outcome.
    reply_len: usize = 0,
};

const Slot = struct {
    used: bool = false,
    registration: Registration = undefined,
    /// Confirmed: when the next challenge is due, and the one outstanding,
    /// which a new one supersedes.
    next_challenge: u64 = 0,
    challenge: ?struct { nonce: schema.Id128, sent_at: u64 } = null,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    random: std.Random,
    epoch: schema.Id128,
    prefix: [12]u8,
    descriptor: schema.ServiceDescriptor,
    /// What this broker offers and implements.
    features: schema.FeatureIds,
    pending: []Pending,
    introductions: []Introduction,
    slots: []Slot,
    next_generation: u64 = 1,
    next_entity_key: u32 = intro.first_entity_key,
    scratch: [scratch_capacity]u8 = undefined,

    /// Validates the configuration and the broker's own sample, preflights
    /// the largest ACCEPT this broker can send, and allocates the tables. The
    /// epoch is fresh: nothing from an earlier instance is valid.
    pub fn init(allocator: std.mem.Allocator, config: Config, random: std.Random) InitError!Server {
        if (config.min_lease_ns < 3 or config.min_lease_ns > config.max_lease_ns or config.establishment_timeout_ns == 0 or
            config.admission_retry_window_ns > config.establishment_timeout_ns or config.cookie_lifetime_ns == 0 or
            config.introduction_lifetime_ns == 0 or config.view_modes.len == 0 or
            config.receive_limits.maximum_frame_bytes <= wire.header_len) return error.InvalidConfig;
        for (config.view_modes) |m| if (m < schema.VIEW_ALL or m > schema.VIEW_TOPIC_PARTITION_CANDIDATES) return error.InvalidConfig;
        const server = intro.parseParticipant(config.server_sample, config.domain_id, config.domain_tag, schema.ROLE_SERVER) catch
            return error.InvalidServerSample;
        const descriptor = server.service().*;
        if (std.mem.findScalar(u16, descriptor.encodings.slice(), wire.body_encoding) == null or
            intro.selectVersion(descriptor.versions.slice(), &.{.{ .major_version = wire.major_version, .minimum_minor = 0, .maximum_minor = wire.baseline_minor }}) == null)
            return error.InvalidServerSample;

        var self: Server = .{
            .allocator = allocator,
            .config = config,
            .random = random,
            .epoch = undefined,
            .prefix = server.guid[0..12].*,
            .descriptor = descriptor,
            .features = .{},
            .pending = &.{},
            .introductions = &.{},
            .slots = &.{},
        };
        fillNonzero(random, &self.epoch);
        for (intro.implemented_features) |f| {
            if (std.mem.findScalar(u32, descriptor.supported_features.slice(), f) != null) self.features.appendAssumeCapacity(f);
        }
        // Every selectable feature, the configured tag and both pairs: no
        // admissible REGISTER yields a larger ACCEPT.
        var largest: Introduction = .{};
        const accept = self.encodeAccept(&largest, .{ .session_id = @splat(1), .owner_generation = 1 }, &.{
            .version = .{ .major = wire.major_version, .minor = 0 },
            .features = self.features,
            .view_mode = schema.VIEW_ALL,
            .lease = config.max_lease_ns,
            .endpoints = .{ self.pair(schema.CHANNEL_CONTROL, intro.max_entity_key - 1), self.pair(schema.CHANNEL_STATE, intro.max_entity_key) },
        }) catch return error.AcceptTooLarge;
        if (accept.len > config.max_reply_frame_bytes) return error.AcceptTooLarge;

        self.pending = try allocator.alloc(Pending, config.max_pending);
        errdefer allocator.free(self.pending);
        self.introductions = try allocator.alloc(Introduction, config.max_introductions);
        errdefer allocator.free(self.introductions);
        self.slots = try allocator.alloc(Slot, config.max_registrations);
        @memset(self.pending, .{});
        @memset(self.introductions, .{});
        @memset(self.slots, .{});
        return self;
    }

    pub fn deinit(self: *Server) void {
        self.allocator.free(self.pending);
        self.allocator.free(self.introductions);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn registration(self: *const Server, token: Token) ?*const Registration {
        for (self.slots) |*s| if (s.used and s.registration.token.eql(token)) return &s.registration;
        return null;
    }

    /// The owner saw the registration's first valid established control
    /// message: it no longer retires at its establishment deadline, but
    /// holds a lease's grace from now, which only a proof extends. Its first
    /// challenge is due at once, so the client's first renewal does not wait
    /// out a period its own lease clock is already counting.
    pub fn confirm(self: *Server, now: u64, token: Token) bool {
        self.expire(now);
        const s = self.slotFor(token) orelse return false;
        if (s.registration.confirmed) return true;
        s.registration.confirmed = true;
        s.registration.origin_deadline = now +| s.registration.origin_lease_ns;
        s.next_challenge = now;
        s.challenge = null;
        return true;
    }

    /// The next lease challenge due by `now`, if any, which the owner sends
    /// on the registration's CONTROL stream; call until null. Its nonce
    /// supersedes any outstanding one.
    pub fn nextChallenge(self: *Server, now: u64) ?Challenge {
        self.expire(now);
        for (self.slots) |*s| {
            if (!s.used or !s.registration.confirmed or now < s.next_challenge) continue;
            var nonce: schema.Id128 = undefined;
            fillNonzero(self.random, &nonce);
            s.challenge = .{ .nonce = nonce, .sent_at = now };
            s.next_challenge = now +| s.registration.renewal_period_ns;
            return .{ .token = s.registration.token, .nonce = nonce };
        }
        return null;
    }

    /// A LEASE_PROOF on the registration's CONTROL stream. Only the
    /// outstanding nonce counts, once: the origin deadline moves to its
    /// challenge's send time plus the lease, and never back. Returns
    /// whether it counted.
    pub fn onLeaseProof(self: *Server, now: u64, token: Token, nonce: *const schema.Id128) bool {
        self.expire(now);
        const s = self.slotFor(token) orelse return false;
        const c = s.challenge orelse return false;
        if (!std.mem.eql(u8, &c.nonce, nonce)) return false;
        s.challenge = null;
        const reg = &s.registration;
        reg.origin_deadline = @max(reg.origin_deadline, c.sent_at +| reg.origin_lease_ns);
        return true;
    }

    /// Withdraws the registration, unless `token` is stale.
    pub fn close(self: *Server, token: Token) bool {
        const s = self.slotFor(token) orelse return false;
        s.used = false;
        return true;
    }

    /// The socket or connection behind `transport` and `generation` closed:
    /// its pending challenges, introductions and registrations go with it.
    pub fn pathClosed(self: *Server, transport: Transport, generation: u64) void {
        for (self.pending) |*p| if (p.state != .free and bound(&p.path, transport, generation)) {
            p.state = .free;
        };
        for (self.introductions) |*i| if (i.state != .free and bound(&i.path, transport, generation)) {
            i.state = .free;
        };
        for (self.slots) |*s| if (s.used and bound(&s.registration.path, transport, generation)) {
            s.used = false;
        };
    }

    /// Retires what has reached its deadline.
    pub fn poll(self: *Server, now: u64) void {
        self.expire(now);
    }

    /// When `poll` or `nextChallenge` next has work; an owner calls both
    /// then, since only `nextChallenge` moves a challenge that is due.
    pub fn nextDeadline(self: *const Server) ?u64 {
        var next: ?u64 = null;
        for (self.pending) |*p| if (p.state != .free) earliest(&next, p.expiry);
        for (self.introductions) |*i| switch (i.state) {
            .free => {},
            .offered => earliest(&next, i.expiry),
            .consumed => earliest(&next, i.result_deadline),
        };
        for (self.slots) |*s| if (s.used) {
            if (!s.registration.confirmed) {
                earliest(&next, s.registration.establishment_deadline);
            } else {
                earliest(&next, s.registration.origin_deadline);
                earliest(&next, s.next_challenge);
            }
        };
        return next;
    }

    /// A directed SPDP request: the client's canonical payload and the
    /// inline QoS it arrived with. `received_bytes` is this request's share
    /// of its datagram, the credit for a UDP challenge.
    pub fn onRequest(
        self: *Server,
        now: u64,
        path: Path,
        client_sample: []const u8,
        inline_qos: []const u8,
        inline_endian: std.builtin.Endian,
        received_bytes: usize,
    ) Reply {
        self.expire(now);
        if (client_sample.len > self.config.max_client_sample_bytes) return .none;
        const param = (intro.findParameter(inline_qos, inline_endian, intro.pid_request) catch return .none) orelse return .none;
        var request: schema.ServiceRequestContext = .{};
        param.decode(schema.ServiceRequestContext, &request) catch return .none;
        intro.validateRequest(&request) catch return .none;
        if (request.service_kind != intro.broker_discovery) return .none;
        const digest = intro.servicePathDigest(client_sample, param);

        switch (path.transport) {
            .udp => {
                // A duplicate gets the same challenge; changed content under
                // a live attempt does not replace it.
                for (self.pending) |*p| if (p.state != .free and p.path.eql(&path) and sameAttempt(&p.request, &request)) {
                    if (p.state != .pending or !std.mem.eql(u8, &p.path_digest, &digest)) return .none;
                    p.credit +|= received_bytes;
                    return self.sendChallenge(p);
                };
                const client = self.introduce(client_sample) orelse return .none;
                const p = for (self.pending) |*p| {
                    if (p.state == .free) break p;
                } else return .none;
                p.* = .{
                    .state = .pending,
                    .path = path,
                    .request = request,
                    .path_digest = digest,
                    .expiry = now +| self.config.cookie_lifetime_ns,
                    .credit = received_bytes,
                    .client = client,
                };
                self.newCookie(p);
                return self.sendChallenge(p);
            },
            .tcp => {
                for (self.introductions) |*i| if (i.state != .free and i.path.eql(&path) and sameAttempt(&i.request, &request)) {
                    if (i.state != .offered or !std.mem.eql(u8, &i.path_digest, &digest)) return .none;
                    return self.sendOffer(i);
                };
                const client = self.introduce(client_sample) orelse return .none;
                const i = self.newIntroduction(now, path, request, digest, client) orelse return .none;
                return self.sendOffer(i);
            },
        }
    }

    /// A bootstrap Frame from a client, already through `wire.preflight`.
    pub fn onFrame(self: *Server, now: u64, path: Path, frame: wire.Frame) Reply {
        self.expire(now);
        return switch (frame.operation) {
            .path_response => self.onPathResponse(now, path, frame),
            .register => self.onRegister(now, path, frame),
            else => .none,
        };
    }

    fn onPathResponse(self: *Server, now: u64, path: Path, frame: wire.Frame) Reply {
        var view: schema.PathChallenge.View = .{};
        wire.decodeBootstrap(schema.PathChallenge, frame, &view, std.mem.Allocator.failing) catch return .none;
        if (view.cookie.count() != cookie_len) return .none;
        const p = for (self.pending) |*p| {
            if (p.state != .free and std.mem.eql(u8, &p.cookie, view.cookie.bytes)) break p;
        } else return .none;
        // The exact challenge, echoed on the path it was sent to.
        if (!p.path.eql(&path)) return .none;
        const challenge = encodeChallenge(&self.scratch, p) catch return .none;
        if (!std.mem.eql(u8, frame.body(), (wire.preflight(challenge, challenge.len) catch unreachable).body())) return .none;

        if (p.state == .consumed) {
            // Replays the same offer while it is usable; never a new one.
            const i = self.findIntroduction(&p.introduction_id) orelse return .none;
            return if (i.state == .offered) self.sendOffer(i) else .none;
        }
        const i = self.newIntroduction(now, path, p.request, p.path_digest, p.client) orelse return .none;
        p.state = .consumed;
        p.introduction_id = i.id;
        return self.sendOffer(i);
    }

    fn onRegister(self: *Server, now: u64, path: Path, frame: wire.Frame) Reply {
        var view: schema.RegisterRequest.View = .{};
        wire.decodeBootstrap(schema.RegisterRequest, frame, &view, std.mem.Allocator.failing) catch return .none;
        const i = self.findIntroduction(&view.introduction_id) orelse return .none;
        if (!i.path.eql(&path) or !std.mem.eql(u8, &view.admission_attempt, &i.request.admission_attempt) or
            !std.mem.eql(u8, &view.client_nonce, &i.request.client_nonce)) return .none;
        const binding = intro.registrationBinding(&i.id, frame.body());

        if (i.state == .consumed) {
            // An identical retry replays the outcome; anything else is
            // conflicting reuse.
            if (!std.mem.eql(u8, &binding, &i.binding)) return .none;
            if (i.token) |t| if (self.slotFor(t) == null)
                return self.reject(&i.request, frame.body(), schema.ERROR_TRANSACTION_EXPIRED, &self.scratch, self.replyLimit(&view));
            return if (i.reply_len == 0) .none else .{ .send_frame = i.reply[0..i.reply_len] };
        }

        // REGISTER consumes the introduction whatever the outcome.
        i.state = .consumed;
        i.binding = binding;
        i.result_deadline = now +| self.config.admission_retry_window_ns;
        i.token = null;
        i.reply_len = 0;
        const body = frame.body();
        const max = self.replyLimit(&view);

        const selection = self.checkRegister(i, &view) catch |e| return switch (e) {
            error.Invalid => .none,
            error.Unsupported => self.retainReject(i, body, schema.ERROR_UNSUPPORTED, max),
        };
        // Serialized by participant GUID within this scope: a live or
        // unconfirmed registration holds it, whatever the incarnation.
        for (self.slots) |*s| if (s.used and std.mem.eql(u8, &s.registration.participant_guid, &i.client.guid))
            return self.retainReject(i, body, schema.ERROR_OWNER_CONFLICT, max);
        const slot = for (self.slots) |*s| {
            if (!s.used) break s;
        } else return self.retainReject(i, body, schema.ERROR_LIMIT, max);
        var next_key = self.next_entity_key;
        const key = intro.allocateEntityKeys(&next_key) orelse return self.retainReject(i, body, schema.ERROR_LIMIT, max);

        var token: Token = .{ .session_id = undefined, .owner_generation = self.next_generation };
        self.newSessionId(&token.session_id);
        var s = selection;
        s.endpoints = .{ self.pair(schema.CHANNEL_CONTROL, key), self.pair(schema.CHANNEL_STATE, key + 1) };
        const accept = self.encodeAccept(i, token, &s) catch return self.retainReject(i, body, schema.ERROR_LIMIT, max);
        // Never commit a session whose ACCEPT cannot be sent.
        if (accept.len > max) return self.retainReject(i, body, schema.ERROR_LIMIT, max);

        self.next_generation += 1;
        self.next_entity_key = next_key;
        i.token = token;
        i.reply_len = accept.len;
        slot.* = .{ .used = true, .registration = .{
            .token = token,
            .participant_guid = i.client.guid,
            .incarnation_id = view.incarnation_id,
            .path = path,
            .confirmed = false,
            .establishment_deadline = now +| self.config.establishment_timeout_ns,
            .version = s.version,
            .features = s.features,
            .view_mode = s.view_mode,
            .origin_lease_ns = s.lease,
            .renewal_period_ns = s.lease / 3,
            .client_endpoints = .{ view.control_endpoints.slice()[0], view.control_endpoints.slice()[1] },
            .broker_endpoints = s.endpoints,
            .client_receive_limits = limitsFromView(view.receive_limits),
        } };
        return .{ .admitted = .{ .frame = accept, .token = token } };
    }

    const Selection = struct {
        version: intro.Version,
        features: schema.FeatureIds,
        view_mode: u16,
        lease: u64,
        endpoints: [2]schema.ControlEndpointPair,
    };

    /// Checks REGISTER against the introduction and this broker's policy.
    /// `Unsupported` is a selection this broker or the introduced client
    /// does not support; `Invalid` breaks the protocol and gets silence.
    fn checkRegister(self: *const Server, i: *const Introduction, view: *const schema.RegisterRequest.View) error{ Invalid, Unsupported }!Selection {
        const c = self.config;
        if (view.scope.domain_id != c.domain_id or !std.mem.eql(u8, view.scope.domain_tag, c.domain_tag)) return error.Invalid;
        if (i.client.incarnation_id) |inc| if (!std.mem.eql(u8, &inc, &view.incarnation_id)) return error.Invalid;
        if (view.service_kind != intro.broker_discovery or view.requested_lease_ns == 0) return error.Invalid;
        try checkClientEndpoints(view.control_endpoints.slice(), i.client.guid[0..12]);

        const version: intro.Version = .{ .major = view.selected_major, .minor = view.selected_minor };
        if (!inRanges(self.descriptor.versions.slice(), version) or !inRanges(i.client.descriptor.versions.slice(), version) or
            version.major != wire.major_version or version.minor > wire.baseline_minor) return error.Unsupported;
        if (view.selected_encoding != wire.body_encoding or
            std.mem.findScalar(u16, i.client.descriptor.encodings.slice(), wire.body_encoding) == null) return error.Unsupported;
        if (view.discovery_profile != schema.PROFILE_CACHED) return error.Unsupported;
        if (std.mem.findScalar(u16, c.view_modes, view.requested_view_mode) == null) return error.Unsupported;

        var features: schema.FeatureIds = .{};
        for (0..view.selected_features.count()) |k| {
            const f = std.mem.readInt(u32, view.selected_features.bytes[4 * k ..][0..4], .little);
            if (std.mem.findScalar(u32, i.client.descriptor.supported_features.slice(), f) == null) return error.Unsupported;
            features.appendAssumeCapacity(f);
        }
        intro.checkSelection(features.slice(), self.features.slice(), intro.viewModeFeatures(view.requested_view_mode)) catch
            return error.Unsupported;
        // Never past the participant lease its SPDP advertises: one shorter
        // than this broker's shortest it cannot serve.
        var lease = std.math.clamp(view.requested_lease_ns, c.min_lease_ns, c.max_lease_ns);
        if (i.client.lease_ns) |advertised| {
            if (advertised < c.min_lease_ns) return error.Unsupported;
            lease = @min(lease, advertised);
        }
        return .{
            .version = version,
            .features = features,
            .view_mode = view.requested_view_mode,
            .lease = lease,
            .endpoints = undefined,
        };
    }

    fn encodeAccept(self: *const Server, i: *Introduction, token: Token, s: *const Selection) ![]u8 {
        var value: schema.AcceptReply = .{
            .admission_attempt = i.request.admission_attempt,
            .transcript_binding = i.binding,
            .broker_epoch = self.epoch,
            .session_id = token.session_id,
            .owner_generation = token.owner_generation,
            .selected_major = s.version.major,
            .selected_minor = s.version.minor,
            .selected_encoding = wire.body_encoding,
            .selected_features = s.features,
            .receive_limits = self.config.receive_limits,
            .origin_lease_ns = s.lease,
            .renewal_period_ns = s.lease / 3,
            .establishment_timeout_ns = self.config.establishment_timeout_ns,
            .admission_retry_window_ns = self.config.admission_retry_window_ns,
            .origin_inventory_required = true,
            .downstream_outcome = schema.DOWNSTREAM_SNAPSHOT_REQUIRED,
            .selected_profile = schema.PROFILE_CACHED,
            .selected_view_mode = s.view_mode,
            .introduction_id = i.id,
        };
        value.scope.domain_id = self.config.domain_id;
        value.scope.domain_tag = try @FieldType(schema.ScopeValue, "domain_tag").fromSlice(self.config.domain_tag);
        for (s.endpoints) |p| value.control_endpoints.appendAssumeCapacity(p);
        return wire.writeFrame(&i.reply, .accept, value);
    }

    /// Retains a rejection as the introduction's outcome; one that does not
    /// fit `max` is retained as silence.
    fn retainReject(self: *Server, i: *Introduction, body: []const u8, reason: u16, max: usize) Reply {
        const reply = self.reject(&i.request, body, reason, &i.reply, max);
        i.reply_len = if (reply == .send_frame) reply.send_frame.len else 0;
        return reply;
    }

    fn reject(_: *const Server, request: *const schema.ServiceRequestContext, body: []const u8, reason: u16, out: []u8, max: usize) Reply {
        const value: schema.AdmissionReject = .{
            .admission_attempt = request.admission_attempt,
            .client_nonce = request.client_nonce,
            .rejected_operation = schema.OP_REGISTER,
            .reason = reason,
            .retry_after_ns = 0,
            .request_digest = intro.rejectedRequestDigest(.register, body),
        };
        const frame = wire.writeFrame(out, .admission_reject, value) catch return .none;
        return if (frame.len > max) .none else .{ .send_frame = frame };
    }

    /// The largest reply Frame: what the client receives, within this
    /// broker's own bound.
    fn replyLimit(self: *const Server, view: *const schema.RegisterRequest.View) usize {
        return @min(view.receive_limits.maximum_frame_bytes, self.config.max_reply_frame_bytes);
    }

    fn sendChallenge(self: *Server, p: *Pending) Reply {
        const frame = encodeChallenge(&self.scratch, p) catch return .none;
        // Before validation, no more bytes out than the requests brought in.
        const charge = frame.len +| self.config.reply_overhead_bytes;
        if (charge > p.credit or frame.len > self.config.max_reply_frame_bytes) return .none;
        p.credit -= charge;
        return .{ .send_frame = frame };
    }

    fn sendOffer(self: *Server, i: *const Introduction) Reply {
        const value: schema.ServiceOfferContext = .{
            .descriptor_version = intro.descriptor_version,
            .service_kind = intro.broker_discovery,
            .admission_attempt = i.request.admission_attempt,
            .client_nonce = i.request.client_nonce,
            .introduction_id = i.id,
            .broker_epoch = self.epoch,
            .client_sample_digest = i.client.sample_digest,
            .server_sample_digest = intro.serverSampleDigest(self.config.server_sample),
        };
        return .{ .send_offer = intro.writeParameter(&self.scratch, .little, intro.pid_offer, value) catch unreachable };
    }

    /// The validated client introduction, or null for a sample this scope
    /// does not admit.
    fn introduce(self: *const Server, sample: []const u8) ?Introduced {
        const client = intro.parseParticipant(sample, self.config.domain_id, self.config.domain_tag, schema.ROLE_CLIENT) catch return null;
        return .{
            .guid = client.guid,
            .incarnation_id = client.incarnation_id,
            .lease_ns = client.lease_ns,
            .sample_digest = intro.clientSampleDigest(sample),
            .descriptor = client.service().*,
        };
    }

    fn newIntroduction(self: *Server, now: u64, path: Path, request: schema.ServiceRequestContext, digest: intro.Digest, client: Introduced) ?*Introduction {
        const i = for (self.introductions) |*i| {
            if (i.state == .free) break i;
        } else return null;
        i.* = .{
            .state = .offered,
            .path = path,
            .request = request,
            .path_digest = digest,
            .client = client,
            .expiry = now +| self.config.introduction_lifetime_ns,
        };
        // Unpredictable and unique among retained introductions; never a
        // slot index a stale message could name.
        while (true) {
            fillNonzero(self.random, &i.id);
            const clash = for (self.introductions) |*other| {
                if (other != i and other.state != .free and std.mem.eql(u8, &other.id, &i.id)) break true;
            } else false;
            if (!clash) break;
        }
        return i;
    }

    fn newCookie(self: *Server, owner: *Pending) void {
        while (true) {
            self.random.bytes(&owner.cookie);
            const clash = for (self.pending) |*p| {
                if (p != owner and p.state != .free and std.mem.eql(u8, &p.cookie, &owner.cookie)) break true;
            } else false;
            if (!clash) return;
        }
    }

    fn newSessionId(self: *Server, id: *schema.Id128) void {
        while (true) {
            fillNonzero(self.random, id);
            const clash = for (self.slots) |*s| {
                if (s.used and std.mem.eql(u8, &s.registration.token.session_id, id)) break true;
            } else false;
            if (!clash) return;
        }
    }

    fn findIntroduction(self: *Server, id: *const schema.Id128) ?*Introduction {
        for (self.introductions) |*i| if (i.state != .free and std.mem.eql(u8, &i.id, id)) return i;
        return null;
    }

    fn slotFor(self: *Server, token: Token) ?*Slot {
        for (self.slots) |*s| if (s.used and s.registration.token.eql(token)) return s;
        return null;
    }

    fn pair(self: *const Server, class: u16, key: u32) schema.ControlEndpointPair {
        var p: schema.ControlEndpointPair = .{ .channel_class = class };
        inline for (.{ &p.writer_guid, &p.reader_guid }, .{ schema.BROKER_WRITER_KIND, schema.BROKER_READER_KIND }) |guid, kind| {
            guid[0..12].* = self.prefix;
            guid[12..16].* = .{ @truncate(key >> 16), @truncate(key >> 8), @truncate(key), kind };
        }
        return p;
    }

    fn expire(self: *Server, now: u64) void {
        for (self.pending) |*p| if (p.state != .free and now >= p.expiry) {
            p.state = .free;
        };
        for (self.introductions) |*i| switch (i.state) {
            .free => {},
            .offered => if (now >= i.expiry) {
                i.state = .free;
            },
            .consumed => if (now >= i.result_deadline) {
                i.state = .free;
            },
        };
        for (self.slots) |*s| if (s.used) {
            const r = &s.registration;
            if (now >= (if (r.confirmed) r.origin_deadline else r.establishment_deadline)) s.used = false;
        };
    }
};

fn encodeChallenge(out: []u8, p: *const Pending) ![]u8 {
    const value: schema.PathChallenge = .{
        .admission_attempt = p.request.admission_attempt,
        .client_nonce = p.request.client_nonce,
        .request_digest = p.path_digest,
        .cookie = schema.PathCookie.fromSlice(&p.cookie) catch unreachable,
    };
    return wire.writeFrame(out, .path_challenge, value);
}

/// The client's pairs: CONTROL then STATE, owned by the introduced
/// participant, vendor writer and reader kinds, four distinct GUIDs.
fn checkClientEndpoints(pairs: []const schema.ControlEndpointPair, prefix: *const [12]u8) error{Invalid}!void {
    if (pairs.len != 2 or pairs[0].channel_class != schema.CHANNEL_CONTROL or pairs[1].channel_class != schema.CHANNEL_STATE)
        return error.Invalid;
    const guids = [_]*const [16]u8{ &pairs[0].writer_guid, &pairs[0].reader_guid, &pairs[1].writer_guid, &pairs[1].reader_guid };
    for (guids, 0..) |g, k| {
        if (!std.mem.eql(u8, g[0..12], prefix) or g[15] != (if (k % 2 == 0) schema.BROKER_WRITER_KIND else schema.BROKER_READER_KIND) or
            intro.entityKey(g) == schema.BOOTSTRAP_ENTITY_KEY) return error.Invalid;
        for (guids[0..k]) |h| if (std.mem.eql(u8, g, h)) return error.Invalid;
    }
}

fn inRanges(ranges: []const schema.VersionRange, v: intro.Version) bool {
    for (ranges) |r| if (r.major_version == v.major and r.minimum_minor <= v.minor and v.minor <= r.maximum_minor) return true;
    return false;
}

fn sameAttempt(a: *const schema.ServiceRequestContext, b: *const schema.ServiceRequestContext) bool {
    return std.mem.eql(u8, &a.admission_attempt, &b.admission_attempt) and std.mem.eql(u8, &a.client_nonce, &b.client_nonce);
}

fn bound(path: *const Path, transport: Transport, generation: u64) bool {
    return path.transport == transport and path.generation == generation;
}

fn earliest(next: *?u64, t: u64) void {
    if (next.* == null or t < next.*.?) next.* = t;
}

fn limitsFromView(v: schema.ReceiveLimits.View) schema.ReceiveLimits {
    var out: schema.ReceiveLimits = .{};
    inline for (@typeInfo(schema.ReceiveLimits).@"struct".field_names) |name| @field(out, name) = @field(v, name);
    return out;
}

fn fillNonzero(random: std.Random, bytes: []u8) void {
    while (true) {
        random.bytes(bytes);
        for (bytes) |b| if (b != 0) return;
    }
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const client_admission = @import("client_admission.zig");
const Client = client_admission.Client;
const Action = client_admission.Action;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(20000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// docs/design/probes/broker_golden/service_{client,server}_spdp_le.hex:
// domain 7, tag "prod"; both advertise broker discovery as client and
// server, version 1.0, encoding 1 and unknown features 7 and 9.
const golden_client = hex("0003000050001000000102030405060708090a0b0c0d0e0f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");
const golden_server = hex("0003000050001000101112131415161718191a1b1c1d1e1f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");

const sec: u64 = std.time.ns_per_s;
const ms: u64 = std.time.ns_per_ms;
const received: usize = 300;

fn serverConfig() Config {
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
        .reply_overhead_bytes = 64,
        .max_pending = 4,
        .max_introductions = 4,
        .max_registrations = 4,
    };
}

fn clientConfig(transport: Transport, sample: []const u8) client_admission.Config {
    return .{
        .transport = transport,
        .domain_id = 7,
        .domain_tag = "prod",
        .guid_prefix = sample[8..20].*,
        .incarnation_id = @splat(0x77),
        .client_sample = sample,
        .receive_limits = .{ .maximum_frame_bytes = 4096 },
        .requested_lease_ns = 10 * sec,
        .retransmit_ns = 200 * ms,
        .attempt_timeout_ns = 2 * sec,
        .retry_min_ns = 100 * ms,
        .retry_max_ns = 1 * sec,
    };
}

fn udp(remote: u8) Path {
    var p: Path = .{ .transport = .udp, .generation = 1 };
    p.remote[0] = remote;
    return p;
}

fn tcp(generation: u64) Path {
    return .{ .transport = .tcp, .generation = generation };
}

/// The client's sample with byte `at` changed: another participant.
fn otherGuid(at: usize) [golden_client.len]u8 {
    var s = golden_client;
    s[at] ^= 0xff;
    return s;
}

/// `sample` with `from` replaced by `to` once.
fn patched(comptime sample: []const u8, from: []const u8, to: []const u8) [sample.len]u8 {
    var s = sample[0..sample.len].*;
    const at = std.mem.find(u8, &s, from).?;
    @memcpy(s[at..][0..to.len], to);
    return s;
}

/// Owner-side buffers between the two state machines.
const Wire = struct {
    qos: [128]u8 = undefined,
    list: [256]u8 = undefined,

    fn request(self: *Wire, server: *Server, now: u64, path: Path, sample: []const u8, action: Action) !Reply {
        try testing.expect(action == .send_request);
        const p = try intro.writeParameter(&self.qos, .little, intro.pid_request, action.send_request);
        self.qos[p.len..][0..4].* = .{ 1, 0, 0, 0 };
        return server.onRequest(now, path, sample, self.qos[0 .. p.len + 4], .little, received);
    }

    fn offer(self: *Wire, reply: Reply) !intro.Parameter {
        try testing.expect(reply == .send_offer);
        @memcpy(self.list[0..reply.send_offer.len], reply.send_offer);
        self.list[reply.send_offer.len..][0..4].* = .{ 1, 0, 0, 0 };
        return (try intro.findParameter(self.list[0 .. reply.send_offer.len + 4], .little, intro.pid_offer)).?;
    }
};

fn frameOf(reply: anytype) !wire.Frame {
    const bytes: []const u8 = switch (@TypeOf(reply)) {
        Reply => switch (reply) {
            .send_frame => |f| f,
            .admitted => |a| a.frame,
            else => return error.TestUnexpectedResult,
        },
        Action => switch (reply) {
            .send_frame => |f| f,
            else => return error.TestUnexpectedResult,
        },
        else => @compileError("not a reply"),
    };
    return wire.preflight(bytes, bytes.len);
}

/// Drives `client` (already started or retrying: `first`) to a REGISTER
/// the server has not seen yet; returns a copy of it.
fn toRegister(server: *Server, client: *Client, w: *Wire, now: u64, path: Path, first: Action, out: []u8) ![]u8 {
    var r = try w.request(server, now, path, client.config.client_sample, first);
    if (path.transport == .udp) {
        const response = client.onFrame(now, try frameOf(r));
        r = server.onFrame(now, path, try frameOf(response));
    }
    const register = client.onOffer(now, server.config.server_sample, try w.offer(r));
    const frame = try frameOf(register);
    const copy = out[0..frame.bytes.len];
    @memcpy(copy, frame.bytes);
    return copy;
}

/// Drives a fresh `client` through admission; returns the token.
fn admit(server: *Server, client: *Client, now: u64, path: Path) !Token {
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(server, client, &w, now, path, client.start(now), &buf);
    const r = server.onFrame(now, path, try wire.preflight(register, register.len));
    try testing.expect(r == .admitted);
    try testing.expectEqual(Action.established, client.onFrame(now, try frameOf(r)));
    return r.admitted.token;
}

fn rejectReason(reply: Reply) !u16 {
    var view: schema.AdmissionReject.View = .{};
    try wire.decodeBootstrap(schema.AdmissionReject, try frameOf(reply), &view, std.mem.Allocator.failing);
    try testing.expect(reply == .send_frame);
    return view.reason;
}

/// REGISTER `bytes` re-encoded after `edit`.
fn editRegister(bytes: []const u8, out: []u8, edit: *const fn (*schema.RegisterRequest) void) ![]u8 {
    var v: schema.RegisterRequest.View = .{};
    try wire.decodeBootstrap(schema.RegisterRequest, try wire.preflight(bytes, bytes.len), &v, std.mem.Allocator.failing);
    var req: schema.RegisterRequest = .{
        .introduction_id = v.introduction_id,
        .admission_attempt = v.admission_attempt,
        .client_nonce = v.client_nonce,
        .incarnation_id = v.incarnation_id,
        .service_kind = v.service_kind,
        .selected_major = v.selected_major,
        .selected_minor = v.selected_minor,
        .selected_encoding = v.selected_encoding,
        .discovery_profile = v.discovery_profile,
        .receive_limits = limitsFromView(v.receive_limits),
        .requested_lease_ns = v.requested_lease_ns,
        .requested_view_mode = v.requested_view_mode,
        .control_endpoints = v.control_endpoints,
    };
    req.scope.domain_id = v.scope.domain_id;
    req.scope.domain_tag = try @FieldType(schema.ScopeValue, "domain_tag").fromSlice(v.scope.domain_tag);
    for (0..v.selected_features.count()) |k|
        req.selected_features.appendAssumeCapacity(std.mem.readInt(u32, v.selected_features.bytes[4 * k ..][0..4], .little));
    edit(&req);
    return wire.writeFrame(out, .register, req);
}

test "UDP and TCP admission: both sides agree on the session" {
    for ([_]Path{ udp(1), tcp(1) }) |path| {
        var prng: std.Random.DefaultPrng = .init(1);
        var server: Server = try .init(testing.allocator, serverConfig(), prng.random());
        defer server.deinit();
        var client_prng: std.Random.DefaultPrng = .init(2);
        var client: Client = .init(clientConfig(path.transport, &golden_client), client_prng.random());

        const token = try admit(&server, &client, 0, path);
        const session = client.session();
        const reg = server.registration(token).?;
        try testing.expectEqualSlices(u8, &session.session_id, &token.session_id);
        try testing.expectEqualSlices(u8, &session.broker_epoch, &server.epoch);
        try testing.expectEqual(session.owner_generation, token.owner_generation);
        try testing.expectEqual(session.broker_endpoints, reg.broker_endpoints);
        try testing.expectEqual(session.client_endpoints, reg.client_endpoints);
        try testing.expectEqual(10 * sec, reg.origin_lease_ns);
        try testing.expectEqual(session.renewal_period_ns, reg.renewal_period_ns);
        try testing.expectEqualSlices(u8, golden_client[8..24], &reg.participant_guid);
        try testing.expect(!reg.confirmed);
        // The consumed-cookie guard (UDP), else the retained ACCEPT.
        try testing.expectEqual(if (path.transport == .udp) 1 * sec else 2 * sec, server.nextDeadline().?);
        try testing.expect(server.confirm(0, token));
        try testing.expect(server.registration(token).?.confirmed);
        // Confirmed, it holds its origin lease, unrenewed here.
        server.poll(10 * sec - 1);
        try testing.expect(server.registration(token) != null);
        server.poll(10 * sec);
        try testing.expectEqual(null, server.registration(token));
    }
}

test "the selected features and view mode reach both sides" {
    // Both samples offer features 1 and 6 instead of 7 and 9.
    const client_sample = patched(&golden_client, &hex("0700000009000000"), &hex("0100000006000000"));
    const server_sample = patched(&golden_server, &hex("0700000009000000"), &hex("0100000006000000"));
    var config = serverConfig();
    config.server_sample = &server_sample;
    config.view_modes = &.{ schema.VIEW_ALL, schema.VIEW_TOPIC_CANDIDATES, schema.VIEW_TOPIC_PARTITION_CANDIDATES };
    var prng: std.Random.DefaultPrng = .init(1);
    var server: Server = try .init(testing.allocator, config, prng.random());
    defer server.deinit();
    var client_config = clientConfig(.tcp, &client_sample);
    client_config.view_mode = schema.VIEW_TOPIC_PARTITION_CANDIDATES;
    var w: Wire = .{};
    var c2: Client = .init(client_config, prng.random());
    var r = try w.request(&server, 0, tcp(2), &client_sample, c2.start(0));
    const reg_action = c2.onOffer(0, &server_sample, try w.offer(r));
    r = server.onFrame(0, tcp(2), try frameOf(reg_action));
    try testing.expect(r == .admitted);
    try testing.expectEqual(Action.established, c2.onFrame(0, try frameOf(r)));
    try testing.expectEqualSlices(u32, &.{ 1, 6 }, c2.session().features.slice());
    const reg = server.registration(r.admitted.token).?;
    try testing.expectEqualSlices(u32, &.{ 1, 6 }, reg.features.slice());
    try testing.expectEqual(schema.VIEW_TOPIC_PARTITION_CANDIDATES, reg.view_mode);
}

/// A server with the test configuration (adjusted by `edit`) and its PRNG.
const Fixture = struct {
    prng: std.Random.DefaultPrng = .init(1),
    client_prng: std.Random.DefaultPrng = .init(2),
    server: Server = undefined,

    fn init(self: *Fixture, config: Config) !void {
        self.server = try .init(testing.allocator, config, self.prng.random());
    }

    fn client(self: *Fixture, transport: Transport, sample: []const u8) Client {
        return .init(clientConfig(transport, sample), self.client_prng.random());
    }
};

test "duplicates replay the same reply and extend nothing" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    var client = f.client(.udp, &golden_client);
    var w: Wire = .{};
    const path = udp(1);

    const start = client.start(0);
    var r = try w.request(server, 0, path, &golden_client, start);
    var challenge: [256]u8 = undefined;
    const c1 = challenge[0..(try frameOf(r)).bytes.len];
    @memcpy(c1, (try frameOf(r)).bytes);
    // Same cookie and expiry for a retransmitted request.
    r = try w.request(server, 500 * ms, path, &golden_client, start);
    try testing.expectEqualSlices(u8, c1, (try frameOf(r)).bytes);
    try testing.expectEqual(1 * sec, server.nextDeadline().?);
    // Changed content under the same attempt does not replace it.
    const other = otherGuid(19);
    try testing.expectEqual(Reply.none, try w.request(server, 500 * ms, path, &other, start));

    const response = client.onFrame(500 * ms, try wire.preflight(c1, c1.len));
    var offer: [256]u8 = undefined;
    r = server.onFrame(600 * ms, path, try frameOf(response));
    try testing.expect(r == .send_offer);
    const o1 = offer[0..r.send_offer.len];
    @memcpy(o1, r.send_offer);
    // A repeated response replays the offer; no second introduction.
    r = server.onFrame(700 * ms, path, try frameOf(response));
    try testing.expectEqualSlices(u8, o1, r.send_offer);
    var live: usize = 0;
    for (server.introductions) |*i| live += @intFromBool(i.state != .free);
    try testing.expectEqual(1, live);
    // The request is no longer pending: a retransmission gets silence.
    try testing.expectEqual(Reply.none, try w.request(server, 700 * ms, path, &golden_client, start));

    const register = client.onOffer(700 * ms, &golden_server, try w.offer(.{ .send_offer = o1 }));
    r = server.onFrame(800 * ms, path, try frameOf(register));
    try testing.expect(r == .admitted);
    var accept: [1024]u8 = undefined;
    const a1 = accept[0..r.admitted.frame.len];
    @memcpy(a1, r.admitted.frame);
    const token = r.admitted.token;
    // The introduction is consumed: the live cookie no longer replays its
    // offer.
    try testing.expectEqual(Reply.none, server.onFrame(900 * ms, path, try frameOf(response)));
    // The cookie's expiry ends the guard; responses get silence.
    try testing.expectEqual(Reply.none, server.onFrame(1 * sec, path, try frameOf(response)));
    for (server.pending) |*p| try testing.expectEqual(.free, p.state);
    // An identical REGISTER replays ACCEPT: same session and generation,
    // same establishment deadline.
    r = server.onFrame(1500 * ms, path, try frameOf(register));
    try testing.expect(r == .send_frame);
    try testing.expectEqualSlices(u8, a1, r.send_frame);
    try testing.expectEqual(800 * ms + 5 * sec, server.registration(token).?.establishment_deadline);
    try testing.expectEqual(2, server.next_generation);
    // The retry window ends the replay.
    try testing.expectEqual(Reply.none, server.onFrame(2800 * ms, path, try frameOf(register)));
}

test "a challenge never sends more than the requests brought in" {
    const length = blk: {
        var f: Fixture = .{};
        try f.init(serverConfig());
        defer f.server.deinit();
        var client = f.client(.udp, &golden_client);
        var w: Wire = .{};
        const r = try w.request(&f.server, 0, udp(1), &golden_client, client.start(0));
        break :blk r.send_frame.len;
    };
    // The charge is the whole message: the Frame and the owner's wrapping.
    const charge = length + serverConfig().reply_overhead_bytes;
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    var client = f.client(.udp, &golden_client);
    const start = client.start(0);
    var qos: [128]u8 = undefined;
    const p = try intro.writeParameter(&qos, .little, intro.pid_request, start.send_request);
    qos[p.len..][0..4].* = .{ 1, 0, 0, 0 };
    const list = qos[0 .. p.len + 4];
    try testing.expectEqual(Reply.none, f.server.onRequest(0, udp(1), &golden_client, list, .little, charge - 1));
    // The retransmission adds its bytes; together they cover the challenge.
    const r = f.server.onRequest(1, udp(1), &golden_client, list, .little, 1);
    try testing.expect(r == .send_frame);
    try testing.expectEqual(length, r.send_frame.len);
    // Nothing is left over for another.
    try testing.expectEqual(Reply.none, f.server.onRequest(2, udp(1), &golden_client, list, .little, charge - 1));
}

test "path responses that do not match a live challenge get silence" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    var client = f.client(.udp, &golden_client);
    var w: Wire = .{};
    const r = try w.request(server, 0, udp(1), &golden_client, client.start(0));
    const response = try frameOf(client.onFrame(0, try frameOf(r)));
    var buf: [256]u8 = undefined;
    const bytes = buf[0..response.bytes.len];

    // Another path, or the right one over TCP.
    try testing.expectEqual(Reply.none, server.onFrame(0, udp(2), response));
    try testing.expectEqual(Reply.none, server.onFrame(0, tcp(1), response));
    // The cookie with an altered attempt.
    @memcpy(bytes, response.bytes);
    bytes[std.mem.find(u8, bytes, &client.request.admission_attempt).?] ^= 1;
    try testing.expectEqual(Reply.none, server.onFrame(0, udp(1), try wire.preflight(bytes, bytes.len)));
    // An unknown cookie (its last byte).
    @memcpy(bytes, response.bytes);
    bytes[bytes.len - 1] ^= 1;
    try testing.expectEqual(Reply.none, server.onFrame(0, udp(1), try wire.preflight(bytes, bytes.len)));
    // Expired: the record is gone and the response cannot recreate it.
    try testing.expectEqual(Reply.none, server.onFrame(1 * sec, udp(1), response));
    try testing.expectEqual(null, server.nextDeadline());
    for (server.introductions) |*i| try testing.expectEqual(.free, i.state);
}

test "requests the scope does not admit get silence and no state" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    var client = f.client(.udp, &golden_client);
    var w: Wire = .{};
    const start = client.start(0);
    // Another domain, a client without the client role, an oversized sample.
    const other_domain = patched(&golden_client, &hex("0f00040007000000"), &hex("0f00040008000000"));
    const server_only = patched(&golden_client, &hex("0100030001000000"), &hex("0100020001000000"));
    try testing.expectEqual(Reply.none, try w.request(&f.server, 0, udp(1), &other_domain, start));
    try testing.expectEqual(Reply.none, try w.request(&f.server, 0, udp(1), &server_only, start));
    var config = serverConfig();
    config.max_client_sample_bytes = golden_client.len - 1;
    var small: Fixture = .{};
    try small.init(config);
    defer small.server.deinit();
    try testing.expectEqual(Reply.none, try w.request(&small.server, 0, udp(1), &golden_client, start));
    // No request parameter, or one for another service.
    try testing.expectEqual(Reply.none, f.server.onRequest(0, udp(1), &golden_client, &.{ 1, 0, 0, 0 }, .little, received));
    var other = start;
    other.send_request.service_kind = 2;
    try testing.expectEqual(Reply.none, try w.request(&f.server, 0, udp(1), &golden_client, other));
    try testing.expectEqual(null, f.server.nextDeadline());
}

test "REGISTER for an unknown, other-path or expired introduction gets silence" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    var client = f.client(.tcp, &golden_client);
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(server, &client, &w, 0, tcp(1), client.start(0), &buf);
    var altered: [1024]u8 = undefined;
    @memcpy(altered[0..register.len], register);
    // The introduction ID's first byte.
    altered[wire.header_len + 8] ^= 1;
    try testing.expectEqual(Reply.none, server.onFrame(0, tcp(1), try wire.preflight(altered[0..register.len], register.len)));
    try testing.expectEqual(Reply.none, server.onFrame(0, tcp(2), try wire.preflight(register, register.len)));
    // Still offered: neither consumed it.
    try testing.expectEqual(3 * sec, server.nextDeadline().?);
    try testing.expectEqual(Reply.none, server.onFrame(3 * sec, tcp(1), try wire.preflight(register, register.len)));
    try testing.expectEqual(null, server.nextDeadline());
}

fn setLease(r: *schema.RegisterRequest) void {
    r.requested_lease_ns = 20 * sec;
}

test "a different REGISTER for a consumed introduction is conflicting reuse" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    var client = f.client(.tcp, &golden_client);
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    var other: [1024]u8 = undefined;
    const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
    const changed = try editRegister(register, &other, setLease);
    try testing.expect(f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len)) == .admitted);
    try testing.expectEqual(Reply.none, f.server.onFrame(0, tcp(1), try wire.preflight(changed, changed.len)));
    try testing.expect(f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len)) == .send_frame);
}

const Edit = *const fn (*schema.RegisterRequest) void;

const invalid_edits = [_]Edit{
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.scope.domain_id = 8;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.scope.domain_tag = @FieldType(schema.ScopeValue, "domain_tag").fromSlice("test") catch unreachable;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.service_kind = 2;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.requested_lease_ns = 0;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            std.mem.swap(schema.ControlEndpointPair, &r.control_endpoints.sliceMut()[0], &r.control_endpoints.sliceMut()[1]);
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.control_endpoints.sliceMut()[1].reader_guid[0] ^= 1;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.control_endpoints.sliceMut()[0].writer_guid[15] = schema.BROKER_READER_KIND;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.control_endpoints.sliceMut()[1].writer_guid = r.control_endpoints.slice()[0].writer_guid;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.control_endpoints.len = 1;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            const key = schema.BOOTSTRAP_ENTITY_KEY;
            r.control_endpoints.sliceMut()[0].writer_guid[12..15].* = .{ @truncate(key >> 16), @truncate(key >> 8), @truncate(key) };
        }
    }.f,
};

test "an invalid REGISTER consumes its introduction in silence" {
    for (invalid_edits) |edit| {
        var f: Fixture = .{};
        try f.init(serverConfig());
        defer f.server.deinit();
        var client = f.client(.tcp, &golden_client);
        var w: Wire = .{};
        var buf: [1024]u8 = undefined;
        var other: [1024]u8 = undefined;
        const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
        const changed = try editRegister(register, &other, edit);
        try testing.expectEqual(Reply.none, f.server.onFrame(0, tcp(1), try wire.preflight(changed, changed.len)));
        // The genuine one now conflicts with what consumed it.
        try testing.expectEqual(Reply.none, f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len)));
        for (f.server.slots) |*s| try testing.expect(!s.used);
    }
}

const unsupported_edits = [_]Edit{
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.selected_major = 2;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.selected_minor = 1;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.selected_encoding = 2;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.discovery_profile = schema.PROFILE_OPAQUE_PEER;
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.requested_view_mode = 4;
        }
    }.f,
    // Implemented, but neither side offers it.
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.selected_features.appendAssumeCapacity(intro.feature_topic_candidates);
        }
    }.f,
    // Offered by both, but not a feature this build implements.
    struct {
        fn f(r: *schema.RegisterRequest) void {
            r.selected_features.appendAssumeCapacity(7);
        }
    }.f,
    struct {
        fn f(r: *schema.RegisterRequest) void {
            for (0..4) |k| r.selected_features.appendAssumeCapacity(@intCast(k + 1));
        }
    }.f,
};

test "a REGISTER selection the broker or client does not support is rejected UNSUPPORTED" {
    for (unsupported_edits) |edit| {
        var f: Fixture = .{};
        try f.init(serverConfig());
        defer f.server.deinit();
        var client = f.client(.tcp, &golden_client);
        var w: Wire = .{};
        var buf: [1024]u8 = undefined;
        var other: [1024]u8 = undefined;
        const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
        const changed = try editRegister(register, &other, edit);
        const r = f.server.onFrame(0, tcp(1), try wire.preflight(changed, changed.len));
        try testing.expectEqual(schema.ERROR_UNSUPPORTED, try rejectReason(r));
        for (f.server.slots) |*s| try testing.expect(!s.used);
    }

    // A view mode this broker does not serve stops the client.
    var config = serverConfig();
    config.view_modes = &.{schema.VIEW_TOPIC_CANDIDATES};
    var f: Fixture = .{};
    try f.init(config);
    defer f.server.deinit();
    var client = f.client(.tcp, &golden_client);
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
    const r = f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len));
    try testing.expectEqual(Action.none, client.onFrame(0, try frameOf(r)));
    try testing.expectEqual(client_admission.Phase.failed, client.phase);
    try testing.expectEqual(client_admission.Failure.incompatible, client.failure);
}

// Both advertise 1.0-1.1, but this build speaks only 1.0.
const minor_1_server = patched(&golden_server, &hex("0100000001000000000000000100"), &hex("0100000001000000010000000100"));
const minor_1_client = patched(&golden_client, &hex("0100000001000000000000000100"), &hex("0100000001000000010000000100"));

test "a version both sides advertise but this build cannot speak is UNSUPPORTED" {
    var config = serverConfig();
    config.server_sample = &minor_1_server;
    var f: Fixture = .{};
    try f.init(config);
    defer f.server.deinit();
    var client_config = clientConfig(.tcp, &minor_1_client);
    client_config.versions = &.{.{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 1 }};
    var client: Client = .init(client_config, f.client_prng.random());
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
    var view: schema.RegisterRequest.View = .{};
    try wire.decodeBootstrap(schema.RegisterRequest, try wire.preflight(register, register.len), &view, std.mem.Allocator.failing);
    try testing.expectEqual(@as(u16, 1), view.selected_minor);
    const r = f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len));
    try testing.expectEqual(schema.ERROR_UNSUPPORTED, try rejectReason(r));
    for (f.server.slots) |*sl| try testing.expect(!sl.used);
}

test "the incarnation must match the sample's origin version" {
    // The client sample with an origin version before its sentinel.
    const base = golden_client[0 .. golden_client.len - 4];
    for ([_]u8{ 0x77, 0x66 }) |b| {
        var sample: [golden_client.len + 28]u8 = undefined;
        @memcpy(sample[0..base.len], base);
        sample[base.len..][0..4].* = .{ 0x03, 0x80, 24, 0 };
        sample[base.len + 4 ..][0..16].* = @splat(b);
        sample[base.len + 20 ..][0..8].* = .{ 5, 0, 0, 0, 0, 0, 0, 0 };
        sample[base.len + 28 ..][0..4].* = .{ 1, 0, 0, 0 };
        var f: Fixture = .{};
        try f.init(serverConfig());
        defer f.server.deinit();
        var client = f.client(.tcp, &sample);
        var w: Wire = .{};
        var buf: [1024]u8 = undefined;
        const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
        const r = f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len));
        if (b == 0x77) try testing.expect(r == .admitted) else try testing.expectEqual(Reply.none, r);
    }
}

test "a live registration holds its GUID until it retires" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    var a = f.client(.udp, &golden_client);
    const token_a = try admit(server, &a, 0, udp(1));
    const deadline_a = server.registration(token_a).?.establishment_deadline;

    // B: same GUID, another path, A still unconfirmed.
    var b = f.client(.udp, &golden_client);
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(server, &b, &w, 1 * sec, udp(2), b.start(1 * sec), &buf);
    const r = server.onFrame(1 * sec, udp(2), try wire.preflight(register, register.len));
    try testing.expectEqual(schema.ERROR_OWNER_CONFLICT, try rejectReason(r));
    var first: [256]u8 = undefined;
    @memcpy(first[0..r.send_frame.len], r.send_frame);
    // Its retry gets the same rejection; A's deadline is unchanged.
    const again = server.onFrame(1500 * ms, udp(2), try wire.preflight(register, register.len));
    try testing.expectEqualSlices(u8, first[0..r.send_frame.len], again.send_frame);
    try testing.expectEqual(deadline_a, server.registration(token_a).?.establishment_deadline);
    try testing.expectEqual(Action.none, b.onFrame(1500 * ms, try frameOf(again)));
    try testing.expectEqual(client_admission.Failure.owner_conflict, b.failure);

    // A never confirms and retires; B's fresh attempt is admitted.
    server.poll(deadline_a);
    try testing.expectEqual(null, server.registration(token_a));
    const retry = b.poll(b.retry_at);
    const register2 = try toRegister(server, &b, &w, b.retry_at, udp(2), retry, &buf);
    const r2 = server.onFrame(b.retry_at, udp(2), try wire.preflight(register2, register2.len));
    try testing.expect(r2 == .admitted);
    try testing.expectEqual(2, r2.admitted.token.owner_generation);
    // A's late cleanup cannot remove B.
    try testing.expect(!server.close(token_a));
    try testing.expect(!server.confirm(b.retry_at, token_a));
    try testing.expect(server.registration(r2.admitted.token) != null);
}

test "a different incarnation does not bypass the GUID's registration" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    var a = f.client(.tcp, &golden_client);
    _ = try admit(&f.server, &a, 0, tcp(1));
    var config = clientConfig(.tcp, &golden_client);
    config.incarnation_id = @splat(0x78);
    var b: Client = .init(config, f.client_prng.random());
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(&f.server, &b, &w, 0, tcp(2), b.start(0), &buf);
    try testing.expectEqual(schema.ERROR_OWNER_CONFLICT, try rejectReason(f.server.onFrame(0, tcp(2), try wire.preflight(register, register.len))));
}

test "tables are bounded: full ones refuse new work" {
    var config = serverConfig();
    config.max_pending = 1;
    config.max_introductions = 2;
    config.max_registrations = 1;
    var f: Fixture = .{};
    try f.init(config);
    defer f.server.deinit();
    const server = &f.server;
    var w: Wire = .{};

    // One pending challenge: a second path's request gets silence.
    var first_udp = f.client(.udp, &golden_client);
    try testing.expect(try w.request(server, 0, udp(1), &golden_client, first_udp.start(0)) == .send_frame);
    const other = otherGuid(19);
    var second_udp = f.client(.udp, &other);
    try testing.expectEqual(Reply.none, try w.request(server, 0, udp(2), &other, second_udp.start(0)));

    // One registration: a second participant is refused LIMIT.
    var a = f.client(.tcp, &golden_client);
    _ = try admit(server, &a, 0, tcp(1));
    var b = f.client(.tcp, &other);
    var buf: [1024]u8 = undefined;
    const register = try toRegister(server, &b, &w, 0, tcp(2), b.start(0), &buf);
    const r = server.onFrame(0, tcp(2), try wire.preflight(register, register.len));
    try testing.expectEqual(schema.ERROR_LIMIT, try rejectReason(r));
    try testing.expectEqual(Action.none, b.onFrame(0, try frameOf(r)));
    try testing.expectEqual(client_admission.Failure.limit, b.failure);

    // Both introductions are retained (results): a third gets silence.
    var c = f.client(.tcp, &otherGuid(18));
    try testing.expectEqual(Reply.none, try w.request(server, 0, tcp(3), c.config.client_sample, c.start(0)));
}

test "broker endpoint keys skip the bootstrap key, and running out refuses LIMIT" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    server.next_entity_key = schema.BOOTSTRAP_ENTITY_KEY - 1;
    var a = f.client(.tcp, &golden_client);
    const token = try admit(server, &a, 0, tcp(1));
    const endpoints = server.registration(token).?.broker_endpoints;
    try testing.expectEqual(schema.BOOTSTRAP_ENTITY_KEY + 1, intro.entityKey(&endpoints[0].writer_guid));
    try testing.expectEqual(schema.BOOTSTRAP_ENTITY_KEY + 2, intro.entityKey(&endpoints[1].reader_guid));

    server.next_entity_key = intro.max_entity_key;
    const other = otherGuid(17);
    var b = f.client(.tcp, &other);
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(server, &b, &w, 0, tcp(2), b.start(0), &buf);
    try testing.expectEqual(schema.ERROR_LIMIT, try rejectReason(server.onFrame(0, tcp(2), try wire.preflight(register, register.len))));
}

test "a session whose ACCEPT cannot reach the client is never committed" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    // Room for the rejection, not for ACCEPT: LIMIT.
    var config = clientConfig(.tcp, &golden_client);
    config.receive_limits.maximum_frame_bytes = 200;
    var a: Client = .init(config, f.client_prng.random());
    var register = try toRegister(&f.server, &a, &w, 0, tcp(1), a.start(0), &buf);
    var r = f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len));
    try testing.expectEqual(schema.ERROR_LIMIT, try rejectReason(r));
    try testing.expect(r.send_frame.len <= 200);
    // Room for neither: silence.
    config.receive_limits.maximum_frame_bytes = 100;
    var b: Client = .init(config, f.client_prng.random());
    register = try toRegister(&f.server, &b, &w, 0, tcp(2), b.start(0), &buf);
    r = f.server.onFrame(0, tcp(2), try wire.preflight(register, register.len));
    try testing.expectEqual(Reply.none, r);
    try testing.expectEqual(Reply.none, f.server.onFrame(0, tcp(2), try wire.preflight(register, register.len)));
    for (f.server.slots) |*s| try testing.expect(!s.used);
}

test "a withdrawn session's ACCEPT is not replayed" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    var client = f.client(.tcp, &golden_client);
    var w: Wire = .{};
    var buf: [1024]u8 = undefined;
    const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
    const r = f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len));
    try testing.expect(f.server.close(r.admitted.token));
    try testing.expect(!f.server.close(r.admitted.token));
    try testing.expectEqual(schema.ERROR_TRANSACTION_EXPIRED, try rejectReason(f.server.onFrame(1, tcp(1), try wire.preflight(register, register.len))));
}

test "closing a path drops what was bound to it" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    var a = f.client(.tcp, &golden_client);
    const token_a = try admit(server, &a, 0, tcp(5));
    const other = otherGuid(19);
    var b = f.client(.udp, &other);
    var w: Wire = .{};
    try testing.expect(try w.request(server, 0, udp(1), &other, b.start(0)) == .send_frame);
    const c_sample = otherGuid(18);
    var c = f.client(.tcp, &c_sample);
    try testing.expect(try w.request(server, 0, tcp(6), &c_sample, c.start(0)) == .send_offer);

    server.pathClosed(.tcp, 5);
    try testing.expectEqual(null, server.registration(token_a));
    try testing.expect(server.pending[0].state == .pending);
    server.pathClosed(.udp, 1);
    try testing.expect(server.pending[0].state == .free);
    server.pathClosed(.tcp, 6);
    for (server.introductions) |*i| try testing.expectEqual(.free, i.state);
}

const client_role_server = patched(&golden_server, &hex("0100030001000000"), &hex("0100010001000000"));
/// Version 2.0 only.
const version_2_server = patched(&golden_server, &hex("0100000001000000000000000100"), &hex("0100000002000000000000000100"));

test "init refuses an inconsistent configuration or sample" {
    const cases = [_]struct { err: InitError, edit: *const fn (*Config) void }{
        .{ .err = error.InvalidConfig, .edit = struct {
            fn f(c: *Config) void {
                c.admission_retry_window_ns = c.establishment_timeout_ns + 1;
            }
        }.f },
        .{ .err = error.InvalidConfig, .edit = struct {
            fn f(c: *Config) void {
                c.min_lease_ns = c.max_lease_ns + 1;
            }
        }.f },
        .{ .err = error.InvalidConfig, .edit = struct {
            fn f(c: *Config) void {
                c.view_modes = &.{4};
            }
        }.f },
        .{ .err = error.InvalidServerSample, .edit = struct {
            fn f(c: *Config) void {
                c.domain_id = 8;
            }
        }.f },
        .{ .err = error.InvalidServerSample, .edit = struct {
            fn f(c: *Config) void {
                c.server_sample = &client_role_server;
            }
        }.f },
        .{ .err = error.InvalidServerSample, .edit = struct {
            fn f(c: *Config) void {
                c.server_sample = &version_2_server;
            }
        }.f },
        .{ .err = error.InvalidConfig, .edit = struct {
            fn f(c: *Config) void {
                c.receive_limits.maximum_frame_bytes = wire.header_len;
            }
        }.f },
        .{ .err = error.AcceptTooLarge, .edit = struct {
            fn f(c: *Config) void {
                c.max_reply_frame_bytes = 200;
            }
        }.f },
    };
    for (cases) |case| {
        var config = serverConfig();
        case.edit(&config);
        var prng: std.Random.DefaultPrng = .init(1);
        try testing.expectError(case.err, Server.init(testing.allocator, config, prng.random()));
    }
    var prng: std.Random.DefaultPrng = .init(1);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(allocator: std.mem.Allocator, random: std.Random) !void {
            var s = try Server.init(allocator, serverConfig(), random);
            s.deinit();
        }
    }.f, .{prng.random()});
}

test "versions and features must also be in the client's introduction" {
    // The broker supports 1.0-1.1 and features 1 and 6; the client
    // advertised 1.0 and features 7 and 9.
    const server_sample = patched(&patched(&golden_server, &hex("0700000009000000"), &hex("0100000006000000")), &hex("01000000010000000000000001000000"), &hex("01000000010000000100000001000000"));
    var config = serverConfig();
    config.server_sample = &server_sample;
    for ([_]Edit{
        struct {
            fn f(r: *schema.RegisterRequest) void {
                r.selected_minor = 1;
            }
        }.f,
        struct {
            fn f(r: *schema.RegisterRequest) void {
                r.selected_features.appendAssumeCapacity(intro.feature_topic_candidates);
            }
        }.f,
    }) |edit| {
        var f: Fixture = .{};
        try f.init(config);
        defer f.server.deinit();
        var client = f.client(.tcp, &golden_client);
        var w: Wire = .{};
        const r0 = try w.request(&f.server, 0, tcp(1), &golden_client, client.start(0));
        const register = try frameOf(client.onOffer(0, &server_sample, try w.offer(r0)));
        var other: [1024]u8 = undefined;
        const changed = try editRegister(register.bytes, &other, edit);
        try testing.expectEqual(schema.ERROR_UNSUPPORTED, try rejectReason(f.server.onFrame(0, tcp(1), try wire.preflight(changed, changed.len))));
    }
}

test "a confirmed registration holds its origin lease only through timely proofs of the outstanding challenge" {
    var f: Fixture = .{};
    try f.init(serverConfig());
    defer f.server.deinit();
    const server = &f.server;
    var client = f.client(.tcp, &golden_client);
    const token = try admit(server, &client, 0, tcp(1));
    const reg = server.registration(token).?;
    const lease = reg.origin_lease_ns;
    const period = reg.renewal_period_ns;
    try testing.expectEqual(10 * sec, lease);
    try testing.expectEqual(lease / 3, period);
    // Unconfirmed, its introduction's replay window over: no challenge, only
    // the establishment deadline.
    try testing.expectEqual(null, server.nextChallenge(4 * sec));
    try testing.expectEqual(@as(?u64, 5 * sec), server.nextDeadline());

    // Confirmed, it holds a lease's grace, and its first challenge is due
    // at once.
    const confirmed = 4 * sec;
    try testing.expect(server.confirm(confirmed, token));
    try testing.expectEqual(confirmed + lease, reg.origin_deadline);
    try testing.expectEqual(@as(?u64, confirmed), server.nextDeadline());
    const t1 = confirmed;
    const c1 = server.nextChallenge(t1).?;
    try testing.expectEqual(@as(?u64, t1 + period), server.nextDeadline());
    // A repeated confirmation moves nothing, nor re-challenges.
    try testing.expect(server.confirm(confirmed + 1, token));
    try testing.expectEqual(confirmed + lease, reg.origin_deadline);
    try testing.expectEqual(null, server.nextChallenge(confirmed + 1));
    try testing.expect(c1.token.eql(token));

    var wrong = c1.nonce;
    wrong[0] ^= 1;
    try testing.expect(!server.onLeaseProof(t1 + 1, token, &wrong));
    try testing.expectEqual(confirmed + lease, reg.origin_deadline);
    // A stale token's proof counts for nothing.
    var stale = token;
    stale.owner_generation += 1;
    try testing.expect(!server.onLeaseProof(t1 + 1, stale, &c1.nonce));
    // The deadline is the challenge's send time plus the lease, however
    // late the proof; a duplicate extends nothing.
    try testing.expect(server.onLeaseProof(t1 + 2 * sec, token, &c1.nonce));
    try testing.expectEqual(t1 + lease, reg.origin_deadline);
    try testing.expect(!server.onLeaseProof(t1 + 2 * sec + 1, token, &c1.nonce));
    try testing.expectEqual(t1 + lease, reg.origin_deadline);

    // An unanswered challenge is superseded: its late proof counts for
    // nothing, the newer one's does.
    const t2 = t1 + period;
    const c2 = server.nextChallenge(t2).?;
    const t3 = t2 + period;
    const c3 = server.nextChallenge(t3).?;
    try testing.expect(!std.mem.eql(u8, &c2.nonce, &c3.nonce));
    try testing.expect(!server.onLeaseProof(t3, token, &c2.nonce));
    try testing.expectEqual(t1 + lease, reg.origin_deadline);
    try testing.expect(server.onLeaseProof(t3, token, &c3.nonce));
    try testing.expectEqual(t3 + lease, reg.origin_deadline);

    // Unproved from here, the registration expires at its deadline.
    var t = t3;
    var last: ?Challenge = null;
    while (t + period < t3 + lease) {
        t += period;
        last = server.nextChallenge(t).?;
    }
    server.poll(t3 + lease - 1);
    try testing.expect(server.registration(token) != null);
    try testing.expectEqual(@as(?u64, t3 + lease), server.nextDeadline());
    // A proof of the outstanding challenge at the deadline is too late.
    try testing.expect(!server.onLeaseProof(t3 + lease, token, &last.?.nonce));
    try testing.expectEqual(null, server.registration(token));
    server.poll(t3 + lease);
    try testing.expectEqual(null, server.registration(token));
    try testing.expectEqual(null, server.nextChallenge(t3 + lease + period));
    try testing.expectEqual(null, server.nextDeadline());
}

/// The golden client sample advertising participant lease `param`, last
/// before its sentinel.
fn withLease(comptime param: []const u8) [golden_client.len + param.len]u8 {
    const end = golden_client.len - 4;
    var s: [golden_client.len + param.len]u8 = undefined;
    @memcpy(s[0..end], golden_client[0..end]);
    @memcpy(s[end..][0..param.len], param);
    @memcpy(s[end + param.len ..], golden_client[end..]);
    return s;
}

test "the origin lease never exceeds the participant lease the client's SPDP advertises" {
    const Case = struct { sample: []const u8, want: ?u64 };
    const five_s = withLease(&hex("020008000500000000000000"));
    const half_s = withLease(&hex("020008000000000000000080"));
    const one_s = withLease(&hex("020008000100000000000000"));
    const infinite = withLease(&hex("02000800ffffff7fffffffff"));
    const cases = [_]Case{
        // Shorter than requested: capped.
        .{ .sample = &five_s, .want = 5 * sec },
        // Infinite, or the default 100 s when absent: the request stands.
        .{ .sample = &infinite, .want = 10 * sec },
        .{ .sample = &golden_client, .want = 10 * sec },
        // The broker's shortest is enough; shorter is refused.
        .{ .sample = &one_s, .want = 1 * sec },
        .{ .sample = &half_s, .want = null },
    };
    for (cases) |c| {
        var f: Fixture = .{};
        try f.init(serverConfig());
        defer f.server.deinit();
        var client = f.client(.tcp, c.sample);
        var w: Wire = .{};
        var buf: [1024]u8 = undefined;
        const register = try toRegister(&f.server, &client, &w, 0, tcp(1), client.start(0), &buf);
        const r = f.server.onFrame(0, tcp(1), try wire.preflight(register, register.len));
        const want = c.want orelse {
            try testing.expectEqual(schema.ERROR_UNSUPPORTED, try rejectReason(r));
            continue;
        };
        try testing.expect(r == .admitted);
        try testing.expectEqual(want, f.server.registration(r.admitted.token).?.origin_lease_ns);
        try testing.expectEqual(Action.established, client.onFrame(0, try frameOf(r)));
        try testing.expectEqual(want, client.session().origin_lease_ns);
        try testing.expectEqual(want / 3, client.session().renewal_period_ns);
    }
}
