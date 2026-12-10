//! Broker client admission: one participant's way from a configured broker
//! service address to an admitted session (docs/design/broker/protocol.md
//! "SPDP-based broker service establishment", "Bootstrap rejection reply"
//! and "Broker admission, identity and reconnect").
//!
//! The state machine does no I/O and reads no clock. Its owner feeds it the
//! monotonic time, the broker's bootstrap Frames and directed SPDP replies,
//! and sends what each call returns: a directed SPDP request (with the
//! returned request parameter in its inline QoS), a PATH_RESPONSE or a
//! REGISTER. ACCEPT ends admission with a `Session`; synchronization
//! (inventory, view, freshness) is the owner's next step.
//!
//! Every attempt is fresh: a new attempt ID, nonce and endpoint identities.
//! Bootstrap messages are best effort, so the current one is resent each
//! `retransmit_ns` until the attempt's absolute deadline. A late or
//! uncorrelated reply is dropped without effect. A session lost once
//! established is followed, after backoff, by a fresh attempt, as a failed
//! one is: reconnecting is admission afresh.

const std = @import("std");
const wire = @import("wire.zig");
const intro = @import("introduction.zig");
const schema = wire.schema;

pub const Transport = intro.Transport;

pub const Config = struct {
    transport: Transport,
    domain_id: u32,
    domain_tag: []const u8,
    /// The participant's GUID prefix; it owns the proposed endpoints.
    guid_prefix: [12]u8,
    /// Fixed for the participant's lifetime.
    incarnation_id: schema.Id128,
    /// The client's own canonical SPDP payload, encapsulation included, as
    /// sent in the directed request. Borrowed for the client's lifetime.
    client_sample: []const u8,
    /// Byte order of the directed request's inline QoS.
    inline_endian: std.builtin.Endian = .little,
    versions: []const schema.VersionRange = &.{.{ .major_version = wire.major_version, .minimum_minor = 0, .maximum_minor = wire.baseline_minor }},
    view_mode: u16 = schema.VIEW_ALL,
    /// Optional features to select when offered, besides what `view_mode`
    /// requires.
    wanted_features: []const u32 = &.{},
    receive_limits: schema.ReceiveLimits,
    requested_lease_ns: u64,
    /// Resend interval for the current bootstrap message.
    retransmit_ns: u64,
    /// One attempt's bound, from its start to ACCEPT.
    attempt_timeout_ns: u64,
    /// Backoff between failed attempts, before jitter.
    retry_min_ns: u64,
    retry_max_ns: u64,
    /// The largest Frame the path carries out, at most
    /// `max_send_frame_bytes`: a REGISTER past it fails admission as
    /// `message_too_large` rather than being sent.
    send_frame_limit: usize = max_send_frame_bytes,
};

pub const Phase = enum { idle, introducing, registering, established, backoff, failed };

pub const Failure = enum {
    none,
    timeout,
    /// No usable version, encoding, profile or required feature, or the
    /// broker refused this client's version or features (UNSUPPORTED).
    incompatible,
    unauthorized,
    owner_conflict,
    limit,
    backend_failure,
    /// The broker expired this attempt's introduction.
    transaction_expired,
    /// The socket or connection the attempt used closed.
    path_closed,
    /// A correlated reply broke the protocol.
    protocol_failure,
    /// A bootstrap message would not fit its buffer.
    message_too_large,
    /// Fresh endpoint identities ran out, or an established session's
    /// resources could not be had.
    local_resource_failure,
    /// The established session's lease lapsed unrenewed.
    lease_lapsed,
};

/// The admitted session, from a validated ACCEPT.
pub const Session = struct {
    broker_epoch: schema.Id128,
    session_id: schema.Id128,
    owner_generation: u64,
    version: intro.Version,
    features: schema.FeatureIds,
    profile: u16,
    view_mode: u16,
    origin_lease_ns: u64,
    renewal_period_ns: u64,
    establishment_timeout_ns: u64,
    admission_retry_window_ns: u64,
    /// CONTROL then STATE, each pair owned by its side.
    client_endpoints: [2]schema.ControlEndpointPair,
    broker_endpoints: [2]schema.ControlEndpointPair,
    broker_receive_limits: schema.ReceiveLimits,
};

/// What the owner sends next.
pub const Action = union(enum) {
    none,
    /// A directed SPDP to the service address, carrying this request in its
    /// inline QoS (`intro.pid_request`).
    send_request: schema.ServiceRequestContext,
    /// A bootstrap Frame (PATH_RESPONSE or REGISTER), valid until the next
    /// call.
    send_frame: []const u8,
    /// Admission succeeded; the session is `session()`.
    established,
};

const register_capacity = 1024;
const challenge_capacity = 256;
/// The largest Frame a client sends (`Action.send_frame`).
pub const max_send_frame_bytes = @max(register_capacity, challenge_capacity);

pub const Client = struct {
    config: Config,
    random: std.Random,
    phase: Phase = .idle,
    failure: Failure = .none,

    /// The current attempt.
    request: schema.ServiceRequestContext = .{},
    client_digest: intro.Digest = undefined,
    path_digest: intro.Digest = undefined,
    attempt_deadline: u64 = 0,
    next_send: u64 = 0,
    retry_at: u64 = 0,
    /// Attempts failed, and sessions lost before they proved themselves,
    /// in a row: the backoff grows with them.
    failures_in_row: u32 = 0,
    next_entity_key: u32 = intro.first_entity_key,
    endpoints: [2]schema.ControlEndpointPair = undefined,

    /// PATH_RESPONSE Frame, once challenged (UDP).
    challenge_frame: [challenge_capacity]u8 = undefined,
    challenge_len: usize = 0,
    /// From the offer.
    introduction_id: schema.Id128 = undefined,
    broker_prefix: [12]u8 = undefined,
    version: intro.Version = undefined,
    features: schema.FeatureIds = .{},
    /// REGISTER Frame: retained exactly for retries, the transcript binding
    /// and rejection correlation.
    register_frame: [register_capacity]u8 = undefined,
    register_len: usize = 0,

    established_session: Session = undefined,

    pub fn init(config: Config, random: std.Random) Client {
        return .{ .config = config, .random = random };
    }

    /// Starts the first attempt.
    pub fn start(self: *Client, now: u64) Action {
        std.debug.assert(self.phase == .idle);
        return self.newAttempt(now);
    }

    pub fn session(self: *const Client) *const Session {
        std.debug.assert(self.phase == .established);
        return &self.established_session;
    }

    /// Advances timers: resends the current bootstrap message when due,
    /// abandons an attempt at its deadline, and starts the next attempt when
    /// backoff ends.
    pub fn poll(self: *Client, now: u64) Action {
        switch (self.phase) {
            .introducing, .registering => {
                if (self.expired(now)) return self.backOff(now, .timeout, 0);
                if (now < self.next_send) return .none;
                self.next_send = now +| self.config.retransmit_ns;
                return self.currentMessage();
            },
            .backoff => return if (now >= self.retry_at) self.newAttempt(now) else .none,
            .idle, .established, .failed => return .none,
        }
    }

    /// The socket or connection the current attempt used closed: the
    /// attempt ends, and the next follows backoff. An established
    /// session's path closing is `sessionLost`.
    pub fn pathClosed(self: *Client, now: u64) Action {
        return switch (self.phase) {
            .introducing, .registering => self.backOff(now, .path_closed, 0),
            .idle, .backoff, .established, .failed => .none,
        };
    }

    /// The established session is lost for `failure`: a fresh attempt
    /// follows backoff, which grows unless the session proved itself.
    pub fn sessionLost(self: *Client, now: u64, failure: Failure) Action {
        if (self.phase != .established) return .none;
        return self.backOff(now, failure, 0);
    }

    /// The established session has lasted (the broker went on renewing
    /// it): the backoff after its loss starts over.
    pub fn sessionProved(self: *Client) void {
        if (self.phase == .established) self.failures_in_row = 0;
    }

    /// The current attempt has reached its deadline: no reply may complete
    /// it, whether or not `poll` has run.
    fn expired(self: *const Client, now: u64) bool {
        return (self.phase == .introducing or self.phase == .registering) and now >= self.attempt_deadline;
    }

    /// When `poll` next has work.
    pub fn nextDeadline(self: *const Client) ?u64 {
        return switch (self.phase) {
            .introducing, .registering => @min(self.attempt_deadline, self.next_send),
            .backoff => self.retry_at,
            .idle, .established, .failed => null,
        };
    }

    /// A bootstrap Frame from the broker's introduction endpoint, already
    /// through `wire.preflight`.
    pub fn onFrame(self: *Client, now: u64, frame: wire.Frame) Action {
        if (self.expired(now)) return self.backOff(now, .timeout, 0);
        return switch (frame.operation) {
            .path_challenge => self.onChallenge(now, frame),
            .accept => self.onAccept(now, frame),
            .admission_reject => self.onReject(now, frame),
            else => .none,
        };
    }

    /// A directed SPDP reply: the broker's canonical payload and the offer
    /// parameter from its inline QoS.
    pub fn onOffer(self: *Client, now: u64, server_sample: []const u8, offer_param: intro.Parameter) Action {
        if (self.expired(now)) return self.backOff(now, .timeout, 0);
        if (self.phase != .introducing) return .none;
        if (self.config.transport == .udp and self.challenge_len == 0) return .none;
        var offer: schema.ServiceOfferContext = .{};
        offer_param.decode(schema.ServiceOfferContext, &offer) catch return .none;
        intro.validateOffer(&offer) catch return .none;
        const server_digest = intro.serverSampleDigest(server_sample);
        if (!intro.offerAnswers(&offer, &self.request, &self.client_digest, &server_digest)) return .none;

        // Correlated: from here a bad offer fails the attempt.
        const server = intro.parseParticipant(server_sample, self.config.domain_id, self.config.domain_tag, schema.ROLE_SERVER) catch |e| return switch (e) {
            error.Incompatible => self.fail(.incompatible),
            else => self.backOff(now, .protocol_failure, 0),
        };
        const descriptor = server.service();
        self.version = intro.selectVersion(self.config.versions, descriptor.versions.slice()) orelse return self.fail(.incompatible);
        if (std.mem.findScalar(u16, descriptor.encodings.slice(), wire.body_encoding) == null) return self.fail(.incompatible);
        intro.selectFeatures(&self.features, descriptor.supported_features.slice(), intro.viewModeFeatures(self.config.view_mode), self.config.wanted_features) catch
            return self.fail(.incompatible);

        self.introduction_id = offer.introduction_id;
        self.broker_prefix = server.guid[0..12].*;
        self.register_len = (self.encodeRegister() catch return self.fail(.message_too_large)).len;
        self.phase = .registering;
        self.next_send = now +| self.config.retransmit_ns;
        return .{ .send_frame = self.register_frame[0..self.register_len] };
    }

    fn onChallenge(self: *Client, now: u64, frame: wire.Frame) Action {
        if (self.phase != .introducing or self.config.transport != .udp) return .none;
        var view: schema.PathChallenge.View = .{};
        wire.decodeBootstrap(schema.PathChallenge, frame, &view, std.mem.Allocator.failing) catch return .none;
        if (!std.mem.eql(u8, &view.admission_attempt, &self.request.admission_attempt) or
            !std.mem.eql(u8, &view.client_nonce, &self.request.client_nonce) or
            !std.mem.eql(u8, &view.request_digest, &self.path_digest)) return .none;
        if (view.cookie.count() == 0) return .none;
        // A repeated challenge gets the same response; a different one for
        // the same attempt is ignored rather than replacing it.
        if (self.challenge_len != 0) {
            if (!std.mem.eql(u8, frame.body(), self.challengeBody())) return .none;
        } else {
            const out = wire.encodeFrame(&self.challenge_frame, .path_response, frame.body()) catch return .none;
            self.challenge_len = out.len;
        }
        self.next_send = now +| self.config.retransmit_ns;
        return .{ .send_frame = self.challenge_frame[0..self.challenge_len] };
    }

    fn onAccept(self: *Client, now: u64, frame: wire.Frame) Action {
        if (self.phase != .registering) return .none;
        var view: schema.AcceptReply.View = .{};
        wire.decodeBootstrap(schema.AcceptReply, frame, &view, std.mem.Allocator.failing) catch return .none;
        const binding = intro.registrationBinding(&self.introduction_id, self.registerBody());
        if (!std.mem.eql(u8, &view.admission_attempt, &self.request.admission_attempt) or
            !std.mem.eql(u8, &view.introduction_id, &self.introduction_id) or
            !std.mem.eql(u8, &view.transcript_binding, &binding)) return .none;

        // Correlated with this REGISTER: anything else wrong fails it.
        self.checkAccept(&view) catch return self.backOff(now, .protocol_failure, 0);
        const pairs = view.control_endpoints.slice();
        self.established_session = .{
            .broker_epoch = view.broker_epoch,
            .session_id = view.session_id,
            .owner_generation = view.owner_generation,
            .version = self.version,
            .features = self.features,
            .profile = view.selected_profile,
            .view_mode = view.selected_view_mode,
            .origin_lease_ns = view.origin_lease_ns,
            .renewal_period_ns = view.renewal_period_ns,
            .establishment_timeout_ns = view.establishment_timeout_ns,
            .admission_retry_window_ns = view.admission_retry_window_ns,
            .client_endpoints = self.endpoints,
            .broker_endpoints = .{ pairs[0], pairs[1] },
            .broker_receive_limits = limitsFromView(view.receive_limits),
        };
        self.phase = .established;
        self.failure = .none;
        return .established;
    }

    fn checkAccept(self: *const Client, view: *const schema.AcceptReply.View) error{Invalid}!void {
        const c = self.config;
        if (view.scope.domain_id != c.domain_id or !std.mem.eql(u8, view.scope.domain_tag, c.domain_tag)) return error.Invalid;
        if (isZero(&view.broker_epoch) or isZero(&view.session_id) or view.owner_generation == 0) return error.Invalid;
        if (view.selected_major != self.version.major or view.selected_minor != self.version.minor or
            view.selected_encoding != wire.body_encoding or view.selected_profile != schema.PROFILE_CACHED or
            view.selected_view_mode != c.view_mode) return error.Invalid;
        if (view.selected_features.count() != self.features.len) return error.Invalid;
        for (self.features.slice(), 0..) |f, i| {
            if (std.mem.readInt(u32, view.selected_features.bytes[4 * i ..][0..4], .little) != f) return error.Invalid;
        }
        if (view.origin_lease_ns == 0 or view.renewal_period_ns == 0 or view.renewal_period_ns >= view.origin_lease_ns or
            view.establishment_timeout_ns == 0 or view.admission_retry_window_ns > view.establishment_timeout_ns) return error.Invalid;
        // Nor a lease longer than the participant lease this client's SPDP
        // advertises, which the broker must not exceed: the client would
        // hold its session past it. A nanosecond is allowed for a broker
        // that converts Duration_t's quarter-nanoseconds the other way. A
        // sample the broker admitted parses here too.
        const own = intro.parseParticipant(c.client_sample, c.domain_id, c.domain_tag, schema.ROLE_CLIENT) catch return error.Invalid;
        if (own.lease_ns) |cap| if (view.origin_lease_ns > cap +| 1) return error.Invalid;
        // v1 sessions start from fresh inventory and a full snapshot; no
        // resume was requested and no continuity credential exists.
        if (!view.origin_inventory_required or view.downstream_outcome != schema.DOWNSTREAM_SNAPSHOT_REQUIRED or
            view.resumed_cursor != null) return error.Invalid;
        if (view.continuity_credential) |cred| if (cred.count() != 0) return error.Invalid;
        // The broker must be able to receive at least a header and a body.
        if (view.receive_limits.maximum_frame_bytes <= wire.header_len) return error.Invalid;
        try checkEndpoints(view.control_endpoints.slice(), self.broker_prefix, &self.endpoints);
    }

    fn onReject(self: *Client, now: u64, frame: wire.Frame) Action {
        if (self.phase != .registering) return .none;
        var view: schema.AdmissionReject.View = .{};
        wire.decodeBootstrap(schema.AdmissionReject, frame, &view, std.mem.Allocator.failing) catch return .none;
        const digest = intro.rejectedRequestDigest(.register, self.registerBody());
        if (!std.mem.eql(u8, &view.admission_attempt, &self.request.admission_attempt) or
            !std.mem.eql(u8, &view.client_nonce, &self.request.client_nonce) or
            view.rejected_operation != schema.OP_REGISTER or
            !std.mem.eql(u8, &view.request_digest, &digest)) return .none;
        const failure: Failure = switch (view.reason) {
            schema.ERROR_UNSUPPORTED => .incompatible,
            schema.ERROR_UNAUTHORIZED => .unauthorized,
            schema.ERROR_OWNER_CONFLICT => .owner_conflict,
            schema.ERROR_LIMIT => .limit,
            schema.ERROR_BACKEND_FAILURE => .backend_failure,
            schema.ERROR_TRANSACTION_EXPIRED => .transaction_expired,
            // Not a reason this phase permits: invalid, so dropped.
            else => return .none,
        };
        return switch (failure) {
            .incompatible, .unauthorized => if (view.retry_after_ns != 0) .none else self.fail(failure),
            else => self.backOff(now, failure, view.retry_after_ns),
        };
    }

    fn newAttempt(self: *Client, now: u64) Action {
        const control_key = intro.allocateEntityKeys(&self.next_entity_key) orelse return self.fail(.local_resource_failure);
        self.endpoints = .{
            self.pair(schema.CHANNEL_CONTROL, control_key),
            self.pair(schema.CHANNEL_STATE, control_key + 1),
        };
        self.request = .{ .descriptor_version = intro.descriptor_version, .service_kind = intro.broker_discovery };
        fillNonzero(self.random, &self.request.admission_attempt);
        fillNonzero(self.random, &self.request.client_nonce);
        self.client_digest = intro.clientSampleDigest(self.config.client_sample);
        var param_buf: [64]u8 = undefined;
        const param = intro.writeParameter(&param_buf, self.config.inline_endian, intro.pid_request, self.request) catch unreachable;
        self.path_digest = intro.servicePathDigest(self.config.client_sample, .{ .list = param, .value = param[4..], .endian = self.config.inline_endian });
        self.challenge_len = 0;
        self.register_len = 0;
        self.phase = .introducing;
        self.attempt_deadline = now +| self.config.attempt_timeout_ns;
        self.next_send = now +| self.config.retransmit_ns;
        return .{ .send_request = self.request };
    }

    fn pair(self: *const Client, class: u16, key: u32) schema.ControlEndpointPair {
        var p: schema.ControlEndpointPair = .{ .channel_class = class };
        inline for (.{ &p.writer_guid, &p.reader_guid }, .{ schema.BROKER_WRITER_KIND, schema.BROKER_READER_KIND }) |guid, kind| {
            guid[0..12].* = self.config.guid_prefix;
            guid[12..16].* = .{ @truncate(key >> 16), @truncate(key >> 8), @truncate(key), kind };
        }
        return p;
    }

    fn currentMessage(self: *Client) Action {
        if (self.phase == .registering) return .{ .send_frame = self.register_frame[0..self.register_len] };
        if (self.challenge_len != 0) return .{ .send_frame = self.challenge_frame[0..self.challenge_len] };
        return .{ .send_request = self.request };
    }

    fn challengeBody(self: *const Client) []const u8 {
        return self.challenge_frame[wire.header_len..][0..std.mem.readInt(u32, self.challenge_frame[20..24], .little)];
    }

    fn registerBody(self: *const Client) []const u8 {
        return self.register_frame[wire.header_len..][0..std.mem.readInt(u32, self.register_frame[20..24], .little)];
    }

    fn encodeRegister(self: *Client) ![]u8 {
        const c = self.config;
        var req: schema.RegisterRequest = .{
            .introduction_id = self.introduction_id,
            .admission_attempt = self.request.admission_attempt,
            .client_nonce = self.request.client_nonce,
            .incarnation_id = c.incarnation_id,
            .service_kind = intro.broker_discovery,
            .selected_major = self.version.major,
            .selected_minor = self.version.minor,
            .selected_encoding = wire.body_encoding,
            .discovery_profile = schema.PROFILE_CACHED,
            .selected_features = self.features,
            .receive_limits = c.receive_limits,
            .requested_lease_ns = c.requested_lease_ns,
            .requested_view_mode = c.view_mode,
        };
        req.scope.domain_id = c.domain_id;
        req.scope.domain_tag = try @FieldType(schema.ScopeValue, "domain_tag").fromSlice(c.domain_tag);
        for (self.endpoints) |p| req.control_endpoints.appendAssumeCapacity(p);
        return wire.writeFrame(self.register_frame[0..@min(register_capacity, self.config.send_frame_limit)], .register, req);
    }

    fn backOff(self: *Client, now: u64, failure: Failure, hint_ns: u64) Action {
        self.failure = failure;
        self.phase = .backoff;
        self.failures_in_row +|= 1;
        const shift: u6 = @intCast(@min(self.failures_in_row - 1, 63));
        const grown = std.math.shlExact(u64, self.config.retry_min_ns, shift) catch self.config.retry_max_ns;
        const base = @min(@max(grown, self.config.retry_min_ns), self.config.retry_max_ns);
        // Jitter in [base/2, base]; a broker hint raises it, within the bounds.
        const delay = @max(base / 2 + self.random.uintAtMost(u64, base - base / 2), @min(hint_ns, self.config.retry_max_ns));
        self.retry_at = now +| delay;
        return .none;
    }

    fn fail(self: *Client, failure: Failure) Action {
        self.failure = failure;
        self.phase = .failed;
        return .none;
    }
};

/// The broker's pairs: CONTROL then STATE, owned by the broker participant,
/// vendor writer and reader kinds, not the bootstrap key, and no GUID
/// repeated across both sides.
fn checkEndpoints(pairs: []const schema.ControlEndpointPair, prefix: [12]u8, ours: *const [2]schema.ControlEndpointPair) error{Invalid}!void {
    if (pairs.len != 2 or pairs[0].channel_class != schema.CHANNEL_CONTROL or pairs[1].channel_class != schema.CHANNEL_STATE)
        return error.Invalid;
    var guids: [8]*const [16]u8 = undefined;
    for (pairs, 0..) |*p, i| {
        inline for (.{ &p.writer_guid, &p.reader_guid }, .{ schema.BROKER_WRITER_KIND, schema.BROKER_READER_KIND }) |guid, kind| {
            if (!std.mem.eql(u8, guid[0..12], &prefix) or guid[15] != kind or
                intro.entityKey(guid) == schema.BOOTSTRAP_ENTITY_KEY) return error.Invalid;
        }
        guids[2 * i] = &p.writer_guid;
        guids[2 * i + 1] = &p.reader_guid;
        guids[4 + 2 * i] = &ours[i].writer_guid;
        guids[5 + 2 * i] = &ours[i].reader_guid;
    }
    for (guids, 0..) |g, i| for (guids[0..i]) |h| if (std.mem.eql(u8, g, h)) return error.Invalid;
}

fn limitsFromView(v: schema.ReceiveLimits.View) schema.ReceiveLimits {
    var out: schema.ReceiveLimits = .{};
    inline for (@typeInfo(schema.ReceiveLimits).@"struct".field_names) |name| @field(out, name) = @field(v, name);
    return out;
}

fn fillNonzero(random: std.Random, bytes: []u8) void {
    while (true) {
        random.bytes(bytes);
        if (!isZero(bytes)) return;
    }
}

fn isZero(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return false;
    return true;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(20000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// docs/design/probes/broker_golden/service_{client,server}_spdp_le.hex:
// domain 7, tag "prod"; the server advertises broker discovery as client
// and server, version 1.0, encoding 1 and unknown features 7 and 9.
const golden_client = hex("0003000050001000000102030405060708090a0b0c0d0e0f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");
const golden_server = hex("0003000050001000101112131415161718191a1b1c1d1e1f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000");
const broker_prefix: [12]u8 = .{ 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b };

const sec: u64 = std.time.ns_per_s;
const ms: u64 = std.time.ns_per_ms;

fn testConfig(transport: Transport) Config {
    return .{
        .transport = transport,
        .domain_id = 7,
        .domain_tag = "prod",
        .guid_prefix = golden_client[8..20].*,
        .incarnation_id = @splat(0x77),
        .client_sample = &golden_client,
        .receive_limits = .{ .maximum_frame_bytes = 4096 },
        .requested_lease_ns = 10 * sec,
        .retransmit_ns = 200 * ms,
        .attempt_timeout_ns = 2 * sec,
        .retry_min_ns = 100 * ms,
        .retry_max_ns = 1 * sec,
    };
}

/// The broker side of the exchange, built independently of `Client`.
const FakeBroker = struct {
    buf: [1024]u8 = undefined,
    list: [256]u8 = undefined,
    request: schema.ServiceRequestContext = .{},
    introduction_id: schema.Id128 = @splat(0x31),

    fn takeRequest(self: *FakeBroker, action: Action) !void {
        try testing.expect(action == .send_request);
        self.request = action.send_request;
        try intro.validateRequest(&self.request);
    }

    fn challenge(self: *FakeBroker) !wire.Frame {
        var param: [64]u8 = undefined;
        const p = try intro.writeParameter(&param, .little, intro.pid_request, self.request);
        const value: schema.PathChallenge = .{
            .admission_attempt = self.request.admission_attempt,
            .client_nonce = self.request.client_nonce,
            .request_digest = intro.servicePathDigest(&golden_client, .{ .list = p, .value = p[4..], .endian = .little }),
            .cookie = try schema.PathCookie.fromSlice(&@as([32]u8, @splat(0xc0))),
        };
        return wire.preflight(try wire.writeFrame(&self.buf, .path_challenge, value), self.buf.len);
    }

    fn offer(self: *FakeBroker) !intro.Parameter {
        return self.offerFor(&golden_server);
    }

    fn offerFor(self: *FakeBroker, server_sample: []const u8) !intro.Parameter {
        const value: schema.ServiceOfferContext = .{
            .descriptor_version = 1,
            .service_kind = intro.broker_discovery,
            .admission_attempt = self.request.admission_attempt,
            .client_nonce = self.request.client_nonce,
            .introduction_id = self.introduction_id,
            .broker_epoch = @splat(0x41),
            .client_sample_digest = intro.clientSampleDigest(&golden_client),
            .server_sample_digest = intro.serverSampleDigest(server_sample),
        };
        const p = try intro.writeParameter(&self.list, .little, intro.pid_offer, value);
        self.list[p.len..][0..4].* = .{ 1, 0, 0, 0 };
        return (try intro.findParameter(self.list[0 .. p.len + 4], .little, intro.pid_offer)).?;
    }

    fn accept(self: *FakeBroker, register: []const u8, edit: ?*const fn (*schema.AcceptReply) void) !wire.Frame {
        const frame = try wire.preflight(register, register.len);
        var req: schema.RegisterRequest.View = .{};
        try wire.decodeBootstrap(schema.RegisterRequest, frame, &req, std.mem.Allocator.failing);
        var value: schema.AcceptReply = .{
            .admission_attempt = req.admission_attempt,
            .transcript_binding = intro.registrationBinding(&req.introduction_id, frame.body()),
            .broker_epoch = @splat(0x41),
            .session_id = @splat(0x51),
            .owner_generation = 1,
            .selected_major = req.selected_major,
            .selected_minor = req.selected_minor,
            .selected_encoding = req.selected_encoding,
            .origin_lease_ns = 10 * sec,
            .renewal_period_ns = 3 * sec,
            .establishment_timeout_ns = 5 * sec,
            .admission_retry_window_ns = 2 * sec,
            .origin_inventory_required = true,
            .downstream_outcome = schema.DOWNSTREAM_SNAPSHOT_REQUIRED,
            .selected_profile = req.discovery_profile,
            .selected_view_mode = req.requested_view_mode,
            .introduction_id = req.introduction_id,
            .receive_limits = .{ .maximum_frame_bytes = 8192 },
        };
        value.scope.domain_id = req.scope.domain_id;
        value.scope.domain_tag = try @FieldType(schema.ScopeValue, "domain_tag").fromSlice(req.scope.domain_tag);
        for (0..req.selected_features.count()) |i|
            value.selected_features.appendAssumeCapacity(std.mem.readInt(u32, req.selected_features.bytes[4 * i ..][0..4], .little));
        for ([_]u16{ schema.CHANNEL_CONTROL, schema.CHANNEL_STATE }, 0..) |class, i| {
            var p: schema.ControlEndpointPair = .{ .channel_class = class };
            p.writer_guid[0..12].* = broker_prefix;
            p.writer_guid[12..].* = .{ 0, 0, @intCast(i + 1), schema.BROKER_WRITER_KIND };
            p.reader_guid[0..12].* = broker_prefix;
            p.reader_guid[12..].* = .{ 0, 0, @intCast(i + 1), schema.BROKER_READER_KIND };
            value.control_endpoints.appendAssumeCapacity(p);
        }
        if (edit) |e| e(&value);
        return wire.preflight(try wire.writeFrame(&self.buf, .accept, value), self.buf.len);
    }

    fn reject(self: *FakeBroker, register: []const u8, reason: u16, retry_after_ns: u64) !wire.Frame {
        const frame = try wire.preflight(register, register.len);
        const value: schema.AdmissionReject = .{
            .admission_attempt = self.request.admission_attempt,
            .client_nonce = self.request.client_nonce,
            .rejected_operation = schema.OP_REGISTER,
            .reason = reason,
            .retry_after_ns = retry_after_ns,
            .request_digest = intro.rejectedRequestDigest(.register, frame.body()),
        };
        return wire.preflight(try wire.writeFrame(&self.buf, .admission_reject, value), self.buf.len);
    }
};

/// Drives `client` from start to a sent REGISTER; returns a copy of it.
fn toRegister(client: *Client, broker: *FakeBroker, out: []u8) ![]u8 {
    try broker.takeRequest(client.start(0));
    if (client.config.transport == .udp) {
        const response = client.onFrame(1, try broker.challenge());
        try testing.expect(response == .send_frame);
    }
    const sent = client.onOffer(2, &golden_server, try broker.offer());
    try testing.expectEqual(Phase.registering, client.phase);
    @memcpy(out[0..sent.send_frame.len], sent.send_frame);
    return out[0..sent.send_frame.len];
}

test "UDP admission: request, path challenge, offer, REGISTER and ACCEPT" {
    var prng = std.Random.DefaultPrng.init(1);
    var client = Client.init(testConfig(.udp), prng.random());
    var broker: FakeBroker = .{};
    try broker.takeRequest(client.start(0));
    try testing.expectEqual(Phase.introducing, client.phase);

    // An offer before path validation is ignored on UDP.
    try testing.expectEqual(Action.none, client.onOffer(1, &golden_server, try broker.offer()));

    const challenge = try broker.challenge();
    const response = client.onFrame(1, challenge);
    const echoed = try wire.preflight(response.send_frame, response.send_frame.len);
    try testing.expectEqual(wire.Operation.path_response, echoed.operation);
    try testing.expectEqualSlices(u8, challenge.body(), echoed.body());

    const sent = client.onOffer(2, &golden_server, try broker.offer());
    var register: [1024]u8 = undefined;
    @memcpy(register[0..sent.send_frame.len], sent.send_frame);
    const reg_frame = try wire.preflight(register[0..sent.send_frame.len], sent.send_frame.len);
    var req: schema.RegisterRequest.View = .{};
    try wire.decodeBootstrap(schema.RegisterRequest, reg_frame, &req, std.mem.Allocator.failing);
    try testing.expectEqualSlices(u8, &broker.introduction_id, &req.introduction_id);
    try testing.expectEqualSlices(u8, &broker.request.admission_attempt, &req.admission_attempt);
    try testing.expectEqual(@as(u32, 7), req.scope.domain_id);
    try testing.expectEqualStrings("prod", req.scope.domain_tag);
    try testing.expectEqual(@as(u16, 1), req.selected_major);
    try testing.expectEqual(@as(usize, 0), req.selected_features.count());
    try testing.expect(req.resume_hint == null);
    const pairs = req.control_endpoints.slice();
    try testing.expectEqual(@as(usize, 2), pairs.len);
    try testing.expectEqualSlices(u8, golden_client[8..20], pairs[0].writer_guid[0..12]);
    try testing.expectEqual(schema.BROKER_WRITER_KIND, pairs[1].writer_guid[15]);
    try testing.expectEqual(schema.BROKER_READER_KIND, pairs[1].reader_guid[15]);

    try testing.expectEqual(Action.established, client.onFrame(3, try broker.accept(register[0..sent.send_frame.len], null)));
    const s = client.session();
    try testing.expectEqual(@as(u64, 1), s.owner_generation);
    try testing.expectEqual(@as(u64, 10 * sec), s.origin_lease_ns);
    try testing.expectEqual(@as(u32, 8192), s.broker_receive_limits.maximum_frame_bytes);
    try testing.expectEqualSlices(u8, &broker_prefix, s.broker_endpoints[1].reader_guid[0..12]);
    try testing.expectEqual(Phase.established, client.phase);
    try testing.expectEqual(@as(?u64, null), client.nextDeadline());
    // Late duplicates change nothing.
    try testing.expectEqual(Action.none, client.onFrame(4, try broker.accept(register[0..sent.send_frame.len], null)));
}

test "a reply at or after the attempt deadline cannot complete it, even before poll" {
    var buf: [1024]u8 = undefined;
    {
        var prng = std.Random.DefaultPrng.init(60);
        var client = Client.init(testConfig(.tcp), prng.random());
        var broker: FakeBroker = .{};
        const reg = try toRegister(&client, &broker, &buf);
        const accept = try broker.accept(reg, null);
        try testing.expectEqual(Action.none, client.onFrame(client.attempt_deadline, accept));
        try testing.expectEqual(Phase.backoff, client.phase);
        try testing.expectEqual(Failure.timeout, client.failure);
    }
    {
        var prng = std.Random.DefaultPrng.init(61);
        var client = Client.init(testConfig(.tcp), prng.random());
        var broker: FakeBroker = .{};
        try broker.takeRequest(client.start(0));
        try testing.expectEqual(Action.none, client.onOffer(client.attempt_deadline, &golden_server, try broker.offer()));
        try testing.expectEqual(Phase.backoff, client.phase);
        try testing.expectEqual(Failure.timeout, client.failure);
    }
}

test "local endpoint identities skip the bootstrap key" {
    var prng = std.Random.DefaultPrng.init(62);
    var client = Client.init(testConfig(.tcp), prng.random());
    client.next_entity_key = schema.BOOTSTRAP_ENTITY_KEY - 1;
    _ = client.start(0);
    for (client.endpoints) |p| for ([_]*const [16]u8{ &p.writer_guid, &p.reader_guid }) |g|
        try testing.expect(intro.entityKey(g) != schema.BOOTSTRAP_ENTITY_KEY);
    try testing.expectEqual(schema.BOOTSTRAP_ENTITY_KEY + 1, intro.entityKey(&client.endpoints[0].writer_guid));
}

test "TCP admission needs no path challenge, and refuses one" {
    var prng = std.Random.DefaultPrng.init(2);
    var client = Client.init(testConfig(.tcp), prng.random());
    var broker: FakeBroker = .{};
    try broker.takeRequest(client.start(0));
    try testing.expectEqual(Action.none, client.onFrame(1, try broker.challenge()));
    const sent = client.onOffer(1, &golden_server, try broker.offer());
    var register: [1024]u8 = undefined;
    @memcpy(register[0..sent.send_frame.len], sent.send_frame);
    try testing.expectEqual(Action.established, client.onFrame(2, try broker.accept(register[0..sent.send_frame.len], null)));
}

test "a closed path ends the attempt in progress, and the next follows backoff" {
    var prng = std.Random.DefaultPrng.init(9);
    var client = Client.init(testConfig(.tcp), prng.random());
    var broker: FakeBroker = .{};
    try testing.expectEqual(Action.none, client.pathClosed(0));
    try testing.expectEqual(Phase.idle, client.phase);
    try broker.takeRequest(client.start(0));
    // Registering: the REGISTER went out on the path that closed.
    try testing.expect(client.onOffer(1, &golden_server, try broker.offer()) == .send_frame);
    try testing.expectEqual(Action.none, client.pathClosed(2));
    try testing.expectEqual(Phase.backoff, client.phase);
    try testing.expectEqual(Failure.path_closed, client.failure);
    const retry_at = client.nextDeadline().?;
    try testing.expect(retry_at >= 2 + 50 * ms and retry_at <= 2 + 100 * ms);
    // Already backing off: nothing more to end.
    try testing.expectEqual(Action.none, client.pathClosed(3));
    try testing.expectEqual(retry_at, client.nextDeadline().?);
    try testing.expect(client.poll(retry_at) == .send_request);
}

test "a lost session is followed, after backoff, by a fresh attempt with fresh identities" {
    var buf: [1024]u8 = undefined;
    var again: [1024]u8 = undefined;
    inline for (.{ Failure.lease_lapsed, Failure.path_closed }) |why| {
        var prng = std.Random.DefaultPrng.init(10);
        var client = Client.init(testConfig(.tcp), prng.random());
        var broker: FakeBroker = .{};
        const reg = try toRegister(&client, &broker, &buf);
        try testing.expectEqual(Action.established, client.onFrame(3, try broker.accept(reg, null)));
        client.sessionProved();
        const first = client.request;
        const endpoints = client.endpoints;
        // Its path closing is the driver's to report as the session's loss.
        try testing.expectEqual(Action.none, client.pathClosed(4));
        try testing.expectEqual(Phase.established, client.phase);
        try testing.expectEqual(Action.none, client.sessionLost(4, why));
        try testing.expectEqual(Phase.backoff, client.phase);
        try testing.expectEqual(why, client.failure);
        // Proved: the shortest backoff.
        const retry_at = client.nextDeadline().?;
        try testing.expect(retry_at >= 4 + 50 * ms and retry_at <= 4 + 100 * ms);
        // Only an established session is lost.
        try testing.expectEqual(Action.none, client.sessionLost(5, why));
        try testing.expectEqual(retry_at, client.nextDeadline().?);
        try testing.expectEqual(Action.none, client.poll(retry_at - 1));
        const next = client.poll(retry_at);
        try testing.expect(next == .send_request);
        try testing.expectEqual(Phase.introducing, client.phase);
        try testing.expect(!std.mem.eql(u8, &first.admission_attempt, &next.send_request.admission_attempt));
        try testing.expect(!std.mem.eql(u8, &first.client_nonce, &next.send_request.client_nonce));
        try testing.expect(intro.entityKey(&client.endpoints[0].writer_guid) > intro.entityKey(&endpoints[1].writer_guid));
        // Registering afresh, an ACCEPT for the lost session completes
        // nothing.
        var broker2: FakeBroker = .{};
        try broker2.takeRequest(next);
        const sent = client.onOffer(retry_at, &golden_server, try broker2.offer());
        @memcpy(again[0..sent.send_frame.len], sent.send_frame);
        try testing.expectEqual(Phase.registering, client.phase);
        try testing.expectEqual(Action.none, client.onFrame(retry_at, try broker.accept(reg, null)));
        try testing.expectEqual(Phase.registering, client.phase);
        // Lost again before it proved itself, the backoff grows.
        try testing.expectEqual(Action.established, client.onFrame(retry_at, try broker2.accept(again[0..sent.send_frame.len], null)));
        try testing.expectEqual(Action.none, client.sessionLost(retry_at, why));
        const later = client.nextDeadline().?;
        try testing.expect(later >= retry_at + 100 * ms and later <= retry_at + 200 * ms);
    }
}

test "uncorrelated replies are dropped without effect" {
    var prng = std.Random.DefaultPrng.init(3);
    var client = Client.init(testConfig(.udp), prng.random());
    var broker: FakeBroker = .{};
    try broker.takeRequest(client.start(0));
    // A challenge for another attempt, or binding another request.
    const real = broker.request;
    broker.request.admission_attempt[0] ^= 1;
    try testing.expectEqual(Action.none, client.onFrame(1, try broker.challenge()));
    broker.request = real;
    broker.request.descriptor_version = 2; // changes the request bytes, so the path digest
    try testing.expectEqual(Action.none, client.onFrame(1, try broker.challenge()));
    broker.request = real;
    _ = client.onFrame(1, try broker.challenge());
    // A second, different challenge for the same attempt does not replace it.
    var other = try broker.challenge();
    var changed: [256]u8 = undefined;
    @memcpy(changed[0..other.bytes.len], other.bytes);
    changed[other.bytes.len - 1] ^= 0xff; // last cookie byte
    other = try wire.preflight(changed[0..other.bytes.len], other.bytes.len);
    try testing.expectEqual(Action.none, client.onFrame(1, other));
    // An offer binding another server sample.
    try testing.expectEqual(Action.none, client.onOffer(2, &golden_client, try broker.offer()));
    try testing.expectEqual(Phase.introducing, client.phase);

    const sent = client.onOffer(2, &golden_server, try broker.offer());
    var register: [1024]u8 = undefined;
    @memcpy(register[0..sent.send_frame.len], sent.send_frame);
    const reg = register[0..sent.send_frame.len];
    // ACCEPT whose binding covers other REGISTER bytes.
    try testing.expectEqual(Action.none, client.onFrame(3, try broker.accept(reg, struct {
        fn f(a: *schema.AcceptReply) void {
            a.transcript_binding[0] ^= 1;
        }
    }.f)));
    // A rejection of other bytes, or of another operation.
    var bad_reject = try broker.reject(reg, schema.ERROR_LIMIT, 0);
    var reject_bytes: [256]u8 = undefined;
    @memcpy(reject_bytes[0..bad_reject.bytes.len], bad_reject.bytes);
    reject_bytes[bad_reject.bytes.len - 1] ^= 1; // last digest byte
    bad_reject = try wire.preflight(reject_bytes[0..bad_reject.bytes.len], bad_reject.bytes.len);
    try testing.expectEqual(Action.none, client.onFrame(3, bad_reject));
    // A reason this phase does not permit.
    try testing.expectEqual(Action.none, client.onFrame(3, try broker.reject(reg, schema.ERROR_STALE_SESSION, 0)));
    try testing.expectEqual(Phase.registering, client.phase);
}

test "the current message is resent until the attempt deadline, then a fresh attempt follows backoff" {
    var prng = std.Random.DefaultPrng.init(4);
    var client = Client.init(testConfig(.udp), prng.random());
    var broker: FakeBroker = .{};
    try broker.takeRequest(client.start(0));
    const first = client.request;
    const first_endpoints = client.endpoints;
    try testing.expectEqual(@as(?u64, 200 * ms), client.nextDeadline());
    try testing.expectEqual(Action.none, client.poll(199 * ms));
    try testing.expectEqualDeep(Action{ .send_request = first }, client.poll(200 * ms));
    const response = client.onFrame(250 * ms, try broker.challenge());
    try testing.expectEqualDeep(response, client.poll(450 * ms));

    // The deadline is absolute: retransmission and replies never move it.
    try testing.expectEqual(Action.none, client.poll(2 * sec));
    try testing.expectEqual(Phase.backoff, client.phase);
    try testing.expectEqual(Failure.timeout, client.failure);
    const retry_at = client.nextDeadline().?;
    try testing.expect(retry_at >= 2 * sec + 50 * ms and retry_at <= 2 * sec + 100 * ms);
    // A late reply to the abandoned attempt changes nothing.
    try testing.expectEqual(Action.none, client.onOffer(2 * sec, &golden_server, try broker.offer()));
    try testing.expectEqual(Action.none, client.poll(retry_at - 1));
    const next = client.poll(retry_at);
    try testing.expect(next == .send_request);
    try testing.expect(!std.mem.eql(u8, &first.admission_attempt, &next.send_request.admission_attempt));
    try testing.expect(!std.mem.eql(u8, &first.client_nonce, &next.send_request.client_nonce));
    try testing.expect(!std.mem.eql(u8, &first_endpoints[0].writer_guid, &client.endpoints[0].writer_guid));
    try testing.expectEqual(retry_at + 2 * sec, client.attempt_deadline);

    // Backoff doubles up to its maximum.
    _ = client.poll(client.attempt_deadline);
    const second = client.retry_at - client.attempt_deadline;
    try testing.expect(second >= 100 * ms and second <= 200 * ms);
    for (0..6) |_| {
        _ = client.poll(client.retry_at);
        _ = client.poll(client.attempt_deadline);
    }
    try testing.expect(client.retry_at - client.attempt_deadline <= 1 * sec);
    try testing.expect(client.retry_at - client.attempt_deadline >= 500 * ms);
}

test "rejections stop or back off by reason" {
    var buf: [1024]u8 = undefined;
    // Retryable: back off, at least as long as the broker's hint within the bound.
    {
        var prng = std.Random.DefaultPrng.init(5);
        var client = Client.init(testConfig(.udp), prng.random());
        var broker: FakeBroker = .{};
        const reg = try toRegister(&client, &broker, &buf);
        try testing.expectEqual(Action.none, client.onFrame(10, try broker.reject(reg, schema.ERROR_OWNER_CONFLICT, 700 * ms)));
        try testing.expectEqual(Phase.backoff, client.phase);
        try testing.expectEqual(Failure.owner_conflict, client.failure);
        try testing.expectEqual(@as(u64, 10 + 700 * ms), client.retry_at);
    }
    {
        // A hint past the maximum is clamped to it.
        var prng = std.Random.DefaultPrng.init(6);
        var client = Client.init(testConfig(.tcp), prng.random());
        var broker: FakeBroker = .{};
        const reg = try toRegister(&client, &broker, &buf);
        _ = client.onFrame(10, try broker.reject(reg, schema.ERROR_TRANSACTION_EXPIRED, 60 * sec));
        try testing.expectEqual(Failure.transaction_expired, client.failure);
        try testing.expectEqual(@as(u64, 10 + 1 * sec), client.retry_at);
    }
    // Terminal: no automatic retry, and a nonzero retry hint makes the reply invalid.
    inline for (.{ .{ schema.ERROR_UNAUTHORIZED, Failure.unauthorized }, .{ schema.ERROR_UNSUPPORTED, Failure.incompatible } }) |case| {
        var prng = std.Random.DefaultPrng.init(7);
        var client = Client.init(testConfig(.udp), prng.random());
        var broker: FakeBroker = .{};
        const reg = try toRegister(&client, &broker, &buf);
        try testing.expectEqual(Action.none, client.onFrame(10, try broker.reject(reg, case[0], 1)));
        try testing.expectEqual(Phase.registering, client.phase);
        _ = client.onFrame(10, try broker.reject(reg, case[0], 0));
        try testing.expectEqual(Phase.failed, client.phase);
        try testing.expectEqual(case[1], client.failure);
        try testing.expectEqual(Action.none, client.poll(100 * sec));
        try testing.expectEqual(@as(?u64, null), client.nextDeadline());
    }
}

test "a correlated ACCEPT that breaks the protocol fails the attempt" {
    const Edit = *const fn (*schema.AcceptReply) void;
    const edits = [_]Edit{
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.origin_inventory_required = false;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.scope.domain_id = 8;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.selected_features.appendAssumeCapacity(intro.feature_downstream_resume);
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.renewal_period_ns = a.origin_lease_ns;
            }
        }.f,
        struct {
            // Longer than the participant lease the client's SPDP implies,
            // beyond a nanosecond's conversion.
            fn f(a: *schema.AcceptReply) void {
                a.origin_lease_ns = intro.default_participant_lease_ns + 2;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.admission_retry_window_ns = a.establishment_timeout_ns + 1;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.continuity_credential = schema.TokenBytes.fromSlice("token") catch unreachable;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.control_endpoints.sliceMut()[1].reader_guid[0] ^= 1; // another participant's
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.control_endpoints.sliceMut()[1].writer_guid = a.control_endpoints.slice()[0].writer_guid;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.control_endpoints.sliceMut()[0].channel_class = schema.CHANNEL_STATE;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.owner_generation = 0;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                a.receive_limits.maximum_frame_bytes = wire.header_len;
            }
        }.f,
        struct {
            fn f(a: *schema.AcceptReply) void {
                const key = schema.BOOTSTRAP_ENTITY_KEY;
                a.control_endpoints.sliceMut()[1].reader_guid[12..15].* = .{ @truncate(key >> 16), @truncate(key >> 8), @truncate(key) };
            }
        }.f,
    };
    var buf: [1024]u8 = undefined;
    for (edits, 0..) |edit, i| {
        var prng = std.Random.DefaultPrng.init(8 + i);
        var client = Client.init(testConfig(.tcp), prng.random());
        var broker: FakeBroker = .{};
        const reg = try toRegister(&client, &broker, &buf);
        try testing.expectEqual(Action.none, client.onFrame(10, try broker.accept(reg, edit)));
        try testing.expectEqual(Phase.backoff, client.phase);
        try testing.expectEqual(Failure.protocol_failure, client.failure);
    }
}

test "an offer without what the client requires is incompatible" {
    // View mode 2 needs TOPIC_CANDIDATES; the golden broker offers only 7 and 9.
    var config = testConfig(.tcp);
    config.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var prng = std.Random.DefaultPrng.init(20);
    var client = Client.init(config, prng.random());
    var broker: FakeBroker = .{};
    try broker.takeRequest(client.start(0));
    try testing.expectEqual(Action.none, client.onOffer(1, &golden_server, try broker.offer()));
    try testing.expectEqual(Phase.failed, client.phase);
    try testing.expectEqual(Failure.incompatible, client.failure);

    // No common version.
    config = testConfig(.tcp);
    config.versions = &.{.{ .major_version = 2, .minimum_minor = 0, .maximum_minor = 0 }};
    client = Client.init(config, prng.random());
    try broker.takeRequest(client.start(0));
    _ = client.onOffer(1, &golden_server, try broker.offer());
    try testing.expectEqual(Failure.incompatible, client.failure);
}

test "a broker sample from another scope or without a GUID is a protocol failure" {
    var prng = std.Random.DefaultPrng.init(21);
    var config = testConfig(.tcp);
    config.domain_tag = "test";
    var client = Client.init(config, prng.random());
    var broker: FakeBroker = .{};
    try broker.takeRequest(client.start(0));
    // The offer binds the server sample, so build a matching one per case.
    _ = client.onOffer(1, &golden_server, try broker.offer());
    try testing.expectEqual(Failure.protocol_failure, client.failure);

    config.domain_tag = "prod";
    config.domain_id = 8;
    client = Client.init(config, prng.random());
    try broker.takeRequest(client.start(0));
    _ = client.onOffer(1, &golden_server, try broker.offer());
    try testing.expectEqual(Failure.protocol_failure, client.failure);
}

test "the broker sample must name its GUID and scope, and offer the server role" {
    const Case = struct { pattern: []const u8, at: usize, byte: u8, failure: Failure };
    const cases = [_]Case{
        // No broker capabilities (PID 0x8004 renamed 0x8007).
        .{ .pattern = &.{ 0x04, 0x80, 0x34, 0x00 }, .at = 0, .byte = 0x07, .failure = .incompatible },
        // Capabilities descriptor version 2.
        .{ .pattern = &.{ 0x04, 0x80, 0x34, 0x00 }, .at = 4, .byte = 2, .failure = .incompatible },
        // Client role only.
        .{ .pattern = &.{ 0x04, 0x80, 0x34, 0x00 }, .at = 14, .byte = 1, .failure = .incompatible },
        // Another service kind only.
        .{ .pattern = &.{ 0x04, 0x80, 0x34, 0x00 }, .at = 12, .byte = 2, .failure = .incompatible },
        // Unknown role bits: malformed capabilities.
        .{ .pattern = &.{ 0x04, 0x80, 0x34, 0x00 }, .at = 14, .byte = 7, .failure = .protocol_failure },
        // No participant GUID (PID 0x0050 renamed 0x0051).
        .{ .pattern = &.{ 0x50, 0x00, 0x10, 0x00 }, .at = 0, .byte = 0x51, .failure = .protocol_failure },
        // No domain ID (PID 0x000f renamed 0x000e).
        .{ .pattern = &.{ 0x0f, 0x00, 0x04, 0x00 }, .at = 0, .byte = 0x0e, .failure = .protocol_failure },
        // Domain tag without its NUL.
        .{ .pattern = &.{ 0x14, 0x40, 0x0c, 0x00 }, .at = 12, .byte = 'x', .failure = .protocol_failure },
        // Domain tag length past its parameter.
        .{ .pattern = &.{ 0x14, 0x40, 0x0c, 0x00 }, .at = 4, .byte = 9, .failure = .protocol_failure },
        // Domain tag length zero.
        .{ .pattern = &.{ 0x14, 0x40, 0x0c, 0x00 }, .at = 4, .byte = 0, .failure = .protocol_failure },
        // Malformed list: the GUID parameter's length runs past the payload.
        .{ .pattern = &.{ 0x50, 0x00, 0x10, 0x00 }, .at = 3, .byte = 0x10, .failure = .protocol_failure },
    };
    for (cases, 0..) |case, i| {
        var sample = golden_server;
        const at = std.mem.find(u8, &sample, case.pattern).? + case.at;
        sample[at] = case.byte;
        var prng = std.Random.DefaultPrng.init(30 + i);
        var client = Client.init(testConfig(.tcp), prng.random());
        var broker: FakeBroker = .{};
        try broker.takeRequest(client.start(0));
        try testing.expectEqual(Action.none, client.onOffer(1, &sample, try broker.offerFor(&sample)));
        try testing.expectEqual(case.failure, client.failure);
    }
}

test "a REGISTER past the path's frame limit fails admission as too large, unsent" {
    var prng = std.Random.DefaultPrng.init(1);
    var config = testConfig(.tcp);
    var broker: FakeBroker = .{};
    var full = Client.init(config, prng.random());
    var buf: [register_capacity]u8 = undefined;
    const register = try toRegister(&full, &broker, &buf);

    config.send_frame_limit = register.len;
    var fits = Client.init(config, prng.random());
    broker = .{};
    _ = try toRegister(&fits, &broker, &buf);

    config.send_frame_limit = register.len - 1;
    var client = Client.init(config, prng.random());
    broker = .{};
    try broker.takeRequest(client.start(0));
    try testing.expectEqual(Action.none, client.onOffer(2, &golden_server, try broker.offer()));
    try testing.expectEqual(Phase.failed, client.phase);
    try testing.expectEqual(Failure.message_too_large, client.failure);
}

test "running out of fresh endpoint identities fails admission" {
    var prng = std.Random.DefaultPrng.init(50);
    var client = Client.init(testConfig(.tcp), prng.random());
    _ = client.start(0);
    client.next_entity_key = intro.max_entity_key;
    _ = client.poll(client.attempt_deadline);
    try testing.expectEqual(Action.none, client.poll(client.retry_at));
    try testing.expectEqual(Phase.failed, client.phase);
    try testing.expectEqual(Failure.local_resource_failure, client.failure);
}
