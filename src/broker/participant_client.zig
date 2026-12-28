//! A participant's broker client: from its resolved broker configuration,
//! the service capabilities its SPDP announcement carries and the bootstrap
//! driver that takes it to ACCEPT and confirms it on the session's CONTROL
//! stream (protocol.md "SPDP-based broker service establishment" and
//! "Establishment ordering"), then uploads the participant's origin
//! inventory and follows it with each local change (`origin_upload.zig`).
//! It installs the broker's view and keeps each remote participant's
//! freshness from the broker's markers (`freshness.zig`): only a participant
//! holding a grant reaches discovery, and one whose grant lapses leaves it.

const std = @import("std");
const builtin = @import("builtin");
const hosted_tcp = builtin.os.tag != .freestanding;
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
const log_mod = @import("../log.zig");
const TcpTransport = if (hosted_tcp) @import("../transport/tcp.zig").TcpTransport else void;
const Waiter = @import("../protocol/waiter.zig").Waiter;
const Mutex = @import("../util/mutex.zig").Mutex;
const guid_gen = @import("../util/guid_gen.zig");
const record = @import("origin_record.zig");
const inventory = @import("inventory.zig");
const origin_upload = @import("origin_upload.zig");
const origin = @import("../discovery/origin.zig");
const view_stage = @import("view_stage.zig");
const freshness = @import("freshness.zig");
const discovery_status = @import("discovery_status.zig");

const schema = wire.schema;
const Locator = tr.Locator;
const ClientDriver = driver_mod.ClientDriver;

/// Why a broker configuration cannot run yet, or null when it can: one
/// address, UDP or TCP, IPv4 or IPv6, and any view. Either startup policy
/// runs; the factory waits for
/// BROKER_REQUIRE_READY.
pub fn unsupported(broker: *const config_mod.BrokerConfig) ?[]const u8 {
    if (broker.addresses.len != 1) return "only one broker address is implemented";
    return null;
}

/// The view mode requested for `policy`: a broker that cannot serve it
/// refuses admission, with no fallback to a wider view.
fn viewMode(policy: config_mod.BrokerViewPolicy) u16 {
    return switch (policy) {
        .all => schema.VIEW_ALL,
        .topic_candidates => schema.VIEW_TOPIC_CANDIDATES,
        .topic_partition_candidates => schema.VIEW_TOPIC_PARTITION_CANDIDATES,
    };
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
    // The candidate views it can request.
    service.supported_features.appendAssumeCapacity(intro.feature_topic_candidates);
    service.supported_features.appendAssumeCapacity(intro.feature_topic_partition_candidates);
    caps.services.appendAssumeCapacity(service);
    return intro.writeParameter(buf, .little, intro.pid_capabilities, caps) catch unreachable;
}

/// The most local changes a client holds: queued for its context, or held
/// there until the inventory commits. Past that, a fresh cut covers them.
pub const max_held_changes = 256;
/// The most MUTATEs awaiting their results at once.
pub const max_outstanding_mutations = 32;
const min_retry_delay_ns = 250 * std.time.ns_per_ms;
const max_retry_delay_ns = 5 * std.time.ns_per_s;
/// The largest view the client takes: past it, the broker refuses it.
pub const max_view_records = 4096;
pub const max_view_bytes = 16 * 1024 * 1024;
/// The least time between freshness queries.
pub const min_query_interval_ns = 250 * std.time.ns_per_ms;
/// A query unanswered for this long is abandoned for a new one.
pub const query_timeout_ns = 5 * std.time.ns_per_s;
/// How soon a view whose members the last marker gave nothing is queried
/// again.
pub const idle_query_interval_ns = std.time.ns_per_s;

pub const Client = struct {
    alloc: std.mem.Allocator,
    driver: *ClientDriver,
    /// For a TCP broker: the client's own transport, apart from user data.
    tcp: ?*TcpTransport = null,
    /// Set while a session the broker's ACCEPT admitted holds.
    established: std.atomic.Value(bool) = .init(false),
    source: Source,
    participant_guid: [16]u8,
    incarnation: [16]u8,
    /// The broker's receive limits, once admitted. In the driver's context.
    broker_limits: ?schema.ReceiveLimits = null,
    /// In the driver's context.
    upload: origin_upload.Upload,
    /// Local changes from any thread, for the driver's context to take:
    /// each an owned encoded record.
    mu: Mutex = .{},
    queue: std.ArrayList(origin_upload.Change) = .empty,
    /// More changes came than `queue` holds: the next cut covers them.
    queue_overflowed: bool = false,
    /// From enqueue through the broker's reply. The driver's context owns
    /// upload state. The stopping thread sees only this flag and the waiter
    /// under mu. A false fast path avoids locking on every incoming frame.
    removal_pending: std.atomic.Value(bool) = .init(false),
    retirement: ?*Waiter = null,
    /// One shutdown budget, independent of endpoint count and lease length.
    removal_wait_ns: i64 = 100 * std.time.ns_per_ms,
    /// In the driver's context: when a failed upload is next retried with a
    /// fresh cut, and the delay after that.
    retry_at: ?u64 = null,
    retry_delay_ns: u64 = 0,
    /// In the driver's context: the broker's view, staged and installed.
    view: view_stage.Stage,
    /// The request ID of the current generation's VIEW_REQUEST.
    view_request: schema.Id128 = @splat(0),
    /// When an abandoned view is next requested, and the delay after that.
    view_retry_at: ?u64 = null,
    view_delay_ns: u64 = 0,
    /// Where the client publishes the participant's discovery status, if
    /// anywhere; in the driver's context once started.
    status: ?*discovery_status.Cell,
    view_policy: config_mod.BrokerViewPolicy,
    /// In the driver's context: why the upload last failed, until an
    /// inventory commits.
    upload_failure: discovery_status.Failure = .no_failure,
    /// Told of the view's records whose participants hold a grant: the
    /// participant's discovery. Set before `start`.
    observer: ?view_stage.Observer = null,
    /// In the driver's context: each remote participant's freshness.
    grants: freshness.Grants,
    /// The outstanding FRESHNESS_QUERY, if any.
    query: ?Query = null,
    /// When the next query goes, if one is wanted.
    query_due: ?u64 = null,
    /// When the last query went.
    last_query_at: ?u64 = null,
    /// The view generation the last marker applied was for: READY needs the
    /// current one.
    marker_generation: u64 = 0,
    /// The view generation the broker refused to answer queries for, for
    /// good: no more are sent for it.
    refused_generation: u64 = 0,

    const Query = struct {
        request: schema.Id128,
        nonce: schema.Id128,
        /// When it was sent: grants run from here.
        t0: u64,
        generation: u64,
    };

    /// Where the client takes its inventory cuts from: the participant's
    /// committed state.
    pub const Source = struct {
        ctx: *anyopaque,
        cut: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!inventory.Cut,
    };

    pub const Params = struct {
        domain_id: u32,
        domain_tag: []const u8,
        guid_prefix: [12]u8,
        /// The participant's incarnation, which its SPDP sample's origin
        /// version carries.
        incarnation: [16]u8,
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
        source: Source,
        status: ?*discovery_status.Cell = null,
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

        const self = try alloc.create(Client);
        errdefer alloc.destroy(self);
        var request_prefix: [8]u8 = undefined;
        guid_gen.fillOsRandom(&request_prefix);
        var participant_guid: [16]u8 = undefined;
        participant_guid[0..12].* = params.guid_prefix;
        participant_guid[12..16].* = .{ 0, 0, 1, 0xc1 };
        self.* = .{
            .alloc = alloc,
            .driver = undefined,
            .source = params.source,
            .participant_guid = participant_guid,
            .incarnation = params.incarnation,
            .upload = .init(alloc, request_prefix, max_held_changes, max_outstanding_mutations),
            .view = .init(alloc, .{ .max_records = max_view_records, .max_view_bytes = max_view_bytes, .max_record_bytes = max_frame }),
            .status = params.status,
            .view_policy = broker.view,
            .grants = .init(alloc),
        };
        self.view.observer = .{ .ctx = self, .changed = onViewChange };
        errdefer self.upload.deinit();
        const transport: tr.Transport = switch (address.transport) {
            .udp => params.udp,
            .tcp => blk: {
                if (comptime !hosted_tcp) return error.UnsupportedTransport;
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
        errdefer if (comptime hosted_tcp) if (self.tcp) |t| t.deinit();
        self.driver = try ClientDriver.create(alloc, transport, rt, .{
            .admission = .{
                .transport = switch (address.transport) {
                    .udp => .udp,
                    .tcp => .tcp,
                },
                .domain_id = params.domain_id,
                .domain_tag = params.domain_tag,
                .guid_prefix = params.guid_prefix,
                .incarnation_id = params.incarnation,
                .client_sample = params.sample,
                .view_mode = viewMode(broker.view),
                .receive_limits = .{
                    .maximum_frame_bytes = max_frame,
                    .maximum_record_bytes = max_frame,
                    .maximum_records = max_view_records,
                    .maximum_view_bytes = max_view_bytes,
                    .maximum_freshness_exceptions = freshness.max_exceptions,
                    .maximum_freshness_marker_bytes = @intCast(freshness.markerBodyLen(freshness.max_exceptions)),
                },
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
            .on_frame = .{ .ctx = self, .run = onFrame },
            .on_turn = .{ .ctx = self, .run = onTurn },
            .on_settled = .{ .ctx = self, .run = onSettled },
            .on_lost = .{ .ctx = self, .run = onLost },
            .extra_queued = max_outstanding_mutations,
            .seed = params.seed,
        });
        return self;
    }

    /// Starts the first attempt. For a UDP broker, discovery must already
    /// listen on the metatraffic port.
    pub fn start(self: *Client) !void {
        // Before the driver's context can publish.
        self.publishStatus();
        try self.driver.start();
    }

    /// Not from the driver's own context. A TCP client's transport closes
    /// here too, so that nothing it receives reaches the driver after.
    pub fn stop(self: *Client) void {
        self.retireRemovals();
        self.driver.stop();
        if (comptime hosted_tcp) if (self.tcp) |t| t.deinit();
        self.tcp = null;
    }

    /// The endpoint observer has been detached. Give queued and in-flight
    /// removals one shared budget before dropping the reliable streams.
    /// A lost session or timeout leaves remote cleanup to normal expiry.
    fn retireRemovals(self: *Client) void {
        var waiter = Waiter.init(self.driver.pump.runtime, self.removal_wait_ns);
        defer waiter.deinit();
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (!self.removal_pending.load(.monotonic) or !self.established.load(.acquire)) return;
            self.retirement = &waiter;
        }
        // Wait outside mu. Manual runtimes drive the upload and its replies
        // here. Detach under mu even on timeout before the waiter goes away.
        self.driver.wake();
        _ = waiter.wait();
        self.mu.lock();
        self.retirement = null;
        self.mu.unlock();
    }

    pub fn destroy(self: *Client) void {
        self.driver.destroy();
        self.upload.deinit();
        self.view.deinit();
        self.grants.deinit();
        for (self.queue.items) |c| self.alloc.free(c.bytes);
        self.queue.deinit(self.alloc);
        self.mu.deinit();
        self.alloc.destroy(self);
    }

    /// A local endpoint's announcement committed, with its SEDP sample:
    /// for the broker. From any thread.
    pub fn noteEndpoint(self: *Client, kind: record.RecordKind, guid: [16]u8, version: ?origin.Version, sample: []const u8) void {
        const v = version orelse return;
        const key = self.keyOf(kind, guid);
        const bytes = inventory.encodeUpsert(self.alloc, key, v, sample) catch return self.overflow();
        self.enqueue(.{ .key = key, .revision = v.revision, .change = .upsert, .bytes = bytes });
    }

    /// A committed local endpoint retracted, with its removal's version.
    pub fn noteRemoved(self: *Client, kind: record.RecordKind, guid: [16]u8, removal: ?origin.Version) void {
        const v = removal orelse return;
        const key = self.keyOf(kind, guid);
        const bytes = inventory.encodeRemove(self.alloc, key, v) catch return self.overflow();
        self.enqueue(.{ .key = key, .revision = v.revision, .change = .remove, .bytes = bytes });
    }

    /// The participant's SPDP sample changed to `sample`.
    pub fn noteParticipant(self: *Client, sample: []const u8) void {
        const v = inventory.participantVersion(sample) catch return;
        const key = self.keyOf(.participant, self.participant_guid);
        const bytes = inventory.encodeUpsert(self.alloc, key, v, sample) catch return self.overflow();
        self.enqueue(.{ .key = key, .revision = v.revision, .change = .upsert, .bytes = bytes });
    }

    fn keyOf(self: *const Client, kind: record.RecordKind, guid: [16]u8) record.Key {
        return .{ .participant_guid = self.participant_guid, .incarnation = self.incarnation, .kind = kind, .entity_guid = guid };
    }

    /// Takes `c`'s bytes.
    fn enqueue(self: *Client, c: origin_upload.Change) void {
        const queued = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.queue.items.len < max_held_changes) {
                if (self.queue.append(self.alloc, c)) |_| {
                    if (c.change == .remove) self.removal_pending.store(true, .release);
                    break :blk true;
                } else |_| {}
            }
            self.queue_overflowed = true;
            break :blk false;
        };
        if (!queued) self.alloc.free(c.bytes);
        self.driver.wake();
    }

    fn overflow(self: *Client) void {
        self.mu.lock();
        self.queue_overflowed = true;
        self.mu.unlock();
        self.driver.wake();
    }

    fn onEstablished(ctx: *anyopaque, session: *const client_admission.Session) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.broker_limits = session.broker_receive_limits;
        self.established.store(true, .release);
        log_mod.dcps.info("participant: admitted by the broker", .{});
        // A new session's upload starts afresh.
        self.retry_at = null;
        self.retry_delay_ns = 0;
        self.drain();
        self.uploadCut();
        self.settle();
        // The confirming VIEW_REQUEST was the session's first.
        self.view.newSession();
        const generation = self.view.request();
        std.debug.assert(generation == driver_mod.first_view_generation);
        self.view_request = self.driver.first_view_request;
        self.view_retry_at = null;
        self.view_delay_ns = 0;
        // A new session's queries start over, and no marker of an earlier
        // one counts for its views.
        self.query = null;
        self.query_due = null;
        self.marker_generation = 0;
        self.refused_generation = 0;
    }

    /// In the driver's context: the session is lost. Nothing sent in it is
    /// awaited, and the next session uploads a fresh inventory. What the
    /// view installed stays, its participants in discovery while their
    /// grants last, until the next session's first snapshot replaces it.
    fn onLost(ctx: *anyopaque) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.established.store(false, .release);
        self.upload.lose();
        self.retry_at = null;
        self.view.abandon(self.view.generation);
        self.view_retry_at = null;
        self.query = null;
        self.query_due = null;
    }

    /// In the driver's context: the queued changes go to the upload, and a
    /// failed one is retried once due; lapsed grants take their participants
    /// out of discovery, and a freshness query goes when due. Returns when
    /// it is next due.
    fn onTurn(ctx: *anyopaque) ?u64 {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (self.broker_limits == null) return null;
        self.drain();
        const now = self.driver.nowNs();
        if (self.retry_at) |at| if (now >= at) {
            self.retry_at = null;
            self.uploadCut();
        };
        self.settle();
        if (self.view_retry_at) |at| if (now >= at) {
            self.view_retry_at = null;
            self.requestView();
        };
        self.expire(now);
        self.maybeQuery(now);
        return self.nextWake();
    }

    /// When the client's turn work is next due. A query due while another
    /// is outstanding waits for its marker or its timeout.
    pub fn nextWake(self: *const Client) ?u64 {
        var next = earlier(self.retry_at, self.view_retry_at);
        next = earlier(next, if (self.query) |q| q.t0 +| query_timeout_ns else self.query_due);
        return earlier(next, self.grants.nextExpiry());
    }

    fn earlier(a: ?u64, b: ?u64) ?u64 {
        const x = a orelse return b;
        const y = b orelse return x;
        return @min(x, y);
    }

    /// Moves the queued changes to the upload, which sends or holds them;
    /// changes lost, to overflow here or there, fail it, for a fresh cut to
    /// cover them.
    fn drain(self: *Client) void {
        var queue: std.ArrayList(origin_upload.Change) = .empty;
        var overflowed = false;
        {
            self.mu.lock();
            defer self.mu.unlock();
            std.mem.swap(std.ArrayList(origin_upload.Change), &queue, &self.queue);
            overflowed = self.queue_overflowed;
            self.queue_overflowed = false;
        }
        defer {
            for (queue.items) |c| self.alloc.free(c.bytes);
            queue.deinit(self.alloc);
        }
        var frames: origin_upload.Frames = .empty;
        defer origin_upload.freeFrames(self.alloc, &frames);
        for (queue.items) |c| self.upload.change(c, &frames) catch {
            overflowed = true;
            break;
        };
        self.send(frames.items);
        if (overflowed) self.failUpload(.local_resource_failure);
    }

    /// A failed upload with no result awaited is retried after a delay
    /// that grows with each failure in a row; without a session, by the
    /// next one's inventory.
    fn settle(self: *Client) void {
        if (self.upload.state != .failed or self.upload.outstanding.count() != 0 or self.retry_at != null) return;
        if (self.driver.streams == null) return;
        self.retry_at = self.driver.nowNs() +| self.retry_delay_ns;
        self.retry_delay_ns = std.math.clamp(self.retry_delay_ns *| 2, min_retry_delay_ns, max_retry_delay_ns);
    }

    /// Sends the participant's current committed state as an inventory.
    fn uploadCut(self: *Client) void {
        const limits = self.broker_limits orelse return;
        const cut = self.source.cut(self.source.ctx, self.alloc) catch |err| {
            self.failCut(.local_resource_failure, "participant: cannot take its broker inventory ({s})", .{@errorName(err)});
            return;
        };
        defer cut.deinit(self.alloc);
        if (!fits(&cut, limits)) {
            self.failCut(.limit, "participant: its broker inventory of {d} records ({d} bytes) exceeds the broker's limits", .{ cut.items.len, cut.total_bytes });
            return;
        }
        var frames: origin_upload.Frames = .empty;
        defer origin_upload.freeFrames(self.alloc, &frames);
        self.upload.begin(&cut, &frames) catch |err| {
            self.failCut(switch (err) {
                error.FrameTooLarge => .message_too_large,
                else => .local_resource_failure,
            }, "participant: cannot send its broker inventory ({s})", .{@errorName(err)});
            return;
        };
        self.send(frames.items);
    }

    /// Logged once in a row of failures.
    fn failCut(self: *Client, failure: discovery_status.Failure, comptime fmt: []const u8, args: anytype) void {
        if (self.retry_delay_ns == 0) log_mod.dcps.warn(fmt, args);
        self.failUpload(failure);
    }

    /// The upload failed for `failure`, reported until an inventory
    /// commits; a fresh cut follows.
    fn failUpload(self: *Client, failure: discovery_status.Failure) void {
        self.upload_failure = failure;
        self.upload.fail();
    }

    fn failureOfError(err: anyerror) discovery_status.Failure {
        return if (err == error.FrameTooLarge) .message_too_large else .local_resource_failure;
    }

    fn fits(cut: *const inventory.Cut, limits: schema.ReceiveLimits) bool {
        if (cut.items.len > limits.maximum_records or cut.total_bytes > limits.maximum_inventory_bytes) return false;
        for (cut.items) |it| if (it.bytes.len > limits.maximum_record_bytes) return false;
        return true;
    }

    /// On STATE, which queues what its writer has no room for. A frame it
    /// refuses all the same leaves the broker without what follows: the
    /// upload awaits no result for it, and starts over.
    fn send(self: *Client, frames: []const []u8) void {
        const streams = self.driver.streams orelse return;
        for (frames) |f| streams.send(.state, f) catch |err| {
            if (self.retry_delay_ns == 0) log_mod.dcps.warn("participant: cannot send to the broker ({s})", .{@errorName(err)});
            self.upload.abandon();
            self.upload_failure = failureOfError(err);
            return;
        };
    }

    /// Requests the view's next generation.
    fn requestView(self: *Client) void {
        const streams = self.driver.streams orelse return;
        const generation = self.view.request();
        // A marker for the old generation applies to nothing.
        self.query = null;
        self.driver.prng.random().bytes(&self.view_request);
        var buf: [256]u8 = undefined;
        const frame = wire.writeEnvelope(&buf, .view_request, self.view_request, &.{}, schema.ViewRequest{
            .view_mode = viewMode(self.view_policy),
            .view_generation = generation,
        }) catch unreachable;
        streams.send(.control, frame) catch |err| self.viewLost(0, "cannot request its broker view ({s})", .{@errorName(err)});
    }

    /// The view's generation is abandoned: a newer one is requested after
    /// `after_ns`, or a delay that grows with each loss in a row, the first
    /// of which is logged.
    fn viewLost(self: *Client, after_ns: u64, comptime why: []const u8, args: anytype) void {
        self.view.abandon(self.view.generation);
        if (self.view_retry_at != null) return;
        if (self.view_delay_ns == 0) log_mod.dcps.warn("participant: " ++ why ++ "; requesting its broker view again", args);
        self.view_delay_ns = std.math.clamp(self.view_delay_ns *| 2, min_retry_delay_ns, max_retry_delay_ns);
        self.view_retry_at = self.driver.nowNs() +| @max(after_ns, self.view_delay_ns);
        // Not in a turn: one requests it when due.
        self.driver.wake();
    }

    /// Sends what the stage's `action` calls for.
    fn viewAction(self: *Client, action: view_stage.Action) void {
        const streams = self.driver.streams orelse return;
        var buf: [256]u8 = undefined;
        var request_id: schema.Id128 = undefined;
        self.driver.prng.random().bytes(&request_id);
        switch (action) {
            .none => {},
            .applied => |seq| {
                // An installed snapshot ends a row of losses, and is
                // queried for its members' freshness.
                if (seq == 0) {
                    self.view_delay_ns = 0;
                    self.wantQuery();
                }
                const frame = wire.writeEnvelope(&buf, .applied, request_id, &.{}, schema.Applied{
                    .view_generation = self.view.generation,
                    .snapshot_cut = self.view.cut,
                    .applied_delivery_seq = seq,
                }) catch unreachable;
                streams.send(.control, frame) catch |err| self.viewLost(0, "cannot acknowledge its broker view ({s})", .{@errorName(err)});
            },
            .resync => |reason| {
                const generation = self.view.generation;
                const frame = wire.writeEnvelope(&buf, .resync_required, request_id, &.{}, schema.ResyncRequired{
                    .view_generation = generation,
                    .reason = reason,
                }) catch unreachable;
                streams.send(.control, frame) catch {};
                self.viewLost(0, "its broker view broke (error {d})", .{reason});
            },
        }
    }

    /// The broker's view frames, on STATE.
    fn onViewFrame(self: *Client, frame: wire.Frame) void {
        const env = wire.decodeEnvelope(frame) catch return self.viewAction(self.view.fail(schema.ERROR_MALFORMED));
        const action: view_stage.Action = switch (frame.operation) {
            .snapshot_begin => blk: {
                var v: schema.ViewBegin.View = .{};
                env.decodeBody(schema.ViewBegin, &v, std.mem.Allocator.failing) catch break :blk self.view.fail(schema.ERROR_MALFORMED);
                break :blk self.view.onBegin(.{ .view_generation = v.view_generation, .store_cut = v.store_cut, .record_count = v.record_count, .total_record_bytes = v.total_record_bytes });
            },
            .snapshot_record => blk: {
                var v: schema.ViewRecord.View = .{};
                env.decodeBody(schema.ViewRecord, &v, self.alloc) catch break :blk self.view.fail(schema.ERROR_MALFORMED);
                defer v.deinit(self.alloc);
                break :blk self.view.onRecord(v.view_generation, v.store_cut, v.item.item_index, v.item.record_bytes.bytes);
            },
            .snapshot_end => blk: {
                var v: schema.ViewEnd.View = .{};
                env.decodeBody(schema.ViewEnd, &v, std.mem.Allocator.failing) catch break :blk self.view.fail(schema.ERROR_MALFORMED);
                break :blk self.view.onEnd(.{ .view_generation = v.view_generation, .store_cut = v.store_cut, .record_count = v.record_count, .ready_through_delivery_seq = v.ready_through_delivery_seq });
            },
            .delta => blk: {
                var v: schema.Delta.View = .{};
                env.decodeBody(schema.Delta, &v, self.alloc) catch break :blk self.view.fail(schema.ERROR_MALFORMED);
                defer v.deinit(self.alloc);
                const key = view_stage.keyOf(v.entity) orelse break :blk self.view.fail(schema.ERROR_MALFORMED);
                break :blk self.view.onDelta(.{
                    .view_generation = v.view_generation,
                    .delivery_seq = v.delivery_seq,
                    .delta_kind = v.delta_kind,
                    .entity = key,
                    .origin_revision = v.origin_revision,
                    .record_bytes = v.record_bytes.bytes,
                    .removal_reason = v.removal_reason,
                });
            },
            .freshness_marker => blk: {
                var v: schema.FreshnessMarker.View = .{};
                env.decodeBody(schema.FreshnessMarker, &v, std.mem.Allocator.failing) catch break :blk self.view.fail(schema.ERROR_MALFORMED);
                break :blk self.onMarker(&v);
            },
            else => return,
        };
        self.viewAction(action);
    }

    /// A query is wanted soon: as soon as the last one allows.
    fn wantQuery(self: *Client) void {
        const now = self.driver.nowNs();
        const allowed = if (self.last_query_at) |at| @max(now, at +| min_query_interval_ns) else now;
        self.query_due = if (self.query_due) |d| @min(d, allowed) else allowed;
        // From a receive, not a turn: one sends it.
        self.driver.wake();
    }

    /// Sends a FRESHNESS_QUERY for the live view when one is due and none
    /// is outstanding; abandons one unanswered too long.
    fn maybeQuery(self: *Client, now: u64) void {
        if (self.query) |q| {
            if (now < q.t0 +| query_timeout_ns and self.driver.streams != null) return;
            // Unanswered, or its session lost.
            self.query = null;
            self.query_due = now;
        }
        const due = self.query_due orelse return;
        if (now < due) return;
        // Going live, or a new session's view doing so, wants one again.
        const streams = self.driver.streams orelse {
            self.query_due = null;
            return;
        };
        if (!self.view.live or self.refused_generation == self.view.generation) {
            self.query_due = null;
            return;
        }
        var q: Query = .{ .request = undefined, .nonce = undefined, .t0 = now, .generation = self.view.generation };
        self.driver.prng.random().bytes(&q.request);
        // Never zero: the broker refuses that.
        self.driver.prng.random().bytes(&q.nonce);
        q.nonce[0] |= 1;
        var buf: [256]u8 = undefined;
        const frame = wire.writeEnvelope(&buf, .freshness_query, q.request, &.{}, schema.FreshnessQuery{
            .view_generation = q.generation,
            .challenge_nonce = q.nonce,
        }) catch unreachable;
        self.last_query_at = now;
        streams.send(.control, frame) catch {
            self.query_due = now +| min_query_interval_ns;
            return;
        };
        self.query = q;
        self.query_due = null;
    }

    /// FRESHNESS_MARKER: for the outstanding query, on the view it covers,
    /// each installed participant is granted its exception's remaining lease
    /// or the common horizon, from the query's send time; one that holds a
    /// grant by it reaches discovery. A marker for another query or view
    /// changes nothing; one past what the view applied breaks it.
    fn onMarker(self: *Client, m: *const schema.FreshnessMarker.View) view_stage.Action {
        const q = self.query orelse return .none;
        if (!std.mem.eql(u8, &m.challenge_nonce, &q.nonce) or m.view_generation != q.generation) return .none;
        // The nonce is spent, whatever comes of it.
        self.query = null;
        if (!self.view.live or self.view.generation != q.generation) return .none;
        if (m.view_delivery_seq != self.view.applied) return self.view.fail(schema.ERROR_MALFORMED);
        // Each exception names a distinct incarnation.
        const exceptions = m.exceptions.slice();
        for (exceptions, 0..) |a, i| for (exceptions[i + 1 ..]) |b| {
            if (std.mem.eql(u8, &a.participant_guid, &b.participant_guid) and std.mem.eql(u8, &a.incarnation_id, &b.incarnation_id)) return self.view.fail(schema.ERROR_MALFORMED);
        };
        const now = self.driver.nowNs();
        var members: usize = 0;
        var least: ?u64 = null;
        var it = self.view.installed.keyIterator();
        while (it.next()) |k| {
            if (k.kind != .participant) continue;
            members += 1;
            const member: freshness.Origin = .{ .participant_guid = k.participant_guid, .incarnation = k.incarnation };
            var remaining = m.common_remaining_lease_ns;
            for (exceptions) |e| {
                if (std.mem.eql(u8, &e.participant_guid, &member.participant_guid) and std.mem.eql(u8, &e.incarnation_id, &member.incarnation)) remaining = e.remaining_lease_ns;
            }
            const d = freshness.conservative(remaining);
            if (d != 0) least = if (least) |l| @min(l, d) else d;
            // Without memory for its grant, it waits for the next marker.
            const activated = self.grants.grant(member, q.t0, remaining, now) catch false;
            if (activated) self.show(member, .upsert);
        }
        self.marker_generation = q.generation;
        // Queried again halfway to the soonest deadline granted; a view
        // whose members got nothing, sooner; an empty one, when it changes.
        if (members != 0) {
            const after = if (least) |l| l / 2 else idle_query_interval_ns;
            self.query_due = q.t0 +| @max(after, min_query_interval_ns);
        }
        // From a receive: a turn arms the timer for the new deadlines.
        self.driver.wake();
        return .none;
    }

    /// Tells the observer of each installed record of `member`: as upserts,
    /// participant first, once it holds a grant; as withdrawals, participant
    /// last, once that lapsed. Two passes, so nothing to allocate.
    fn show(self: *Client, member: freshness.Origin, kind: view_stage.Change.Kind) void {
        const o = self.observer orelse return;
        const passes: [2]bool = if (kind == .upsert) .{ true, false } else .{ false, true };
        for (passes) |participants| {
            var it = self.view.installed.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if ((k.kind == .participant) != participants) continue;
                if (!std.mem.eql(u8, &k.participant_guid, &member.participant_guid) or !std.mem.eql(u8, &k.incarnation, &member.incarnation)) continue;
                if (kind == .upsert) o.changed(o.ctx, .{ .key = k, .kind = .upsert, .bytes = e.value_ptr.bytes }) else o.changed(o.ctx, .{ .key = k, .kind = .withdraw });
            }
        }
    }

    /// Each participant whose grant lapsed by `now` leaves discovery.
    fn expire(self: *Client, now: u64) void {
        while (self.grants.takeExpired(now)) |member| self.show(member, .withdraw);
    }

    /// A change to the installed view: told on to the observer while its
    /// participant holds a grant. A removal always goes: it only defeats
    /// older revisions. A new participant without one is queried for; a
    /// participant leaving the view takes its grant with it.
    fn onViewChange(ctx: *anyopaque, change: view_stage.Change) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const k = change.key;
        const member: freshness.Origin = .{ .participant_guid = k.participant_guid, .incarnation = k.incarnation };
        const held = self.grants.holds(member);
        if (held or change.kind == .remove) if (self.observer) |o| o.changed(o.ctx, change);
        if (k.kind != .participant) return;
        switch (change.kind) {
            .upsert => if (!held) self.wantQuery(),
            // The store refuses a participant's removal, which goes by
            // CLOSE, as a withdrawal; either way the grant goes.
            .withdraw, .remove => self.grants.drop(member),
        }
    }

    /// The broker's COMMIT and REJECT replies, on CONTROL, its view's
    /// invalidations, and its ERRORs for a view request or freshness query;
    /// on STATE, its view.
    fn onFrame(ctx: *anyopaque, class: established.Class, frame: wire.Frame) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (class == .state) return self.onViewFrame(frame);
        const env = wire.decodeEnvelope(frame) catch return;
        var frames: origin_upload.Frames = .empty;
        defer origin_upload.freeFrames(self.alloc, &frames);
        switch (frame.operation) {
            .resync_required => {
                var v: schema.ResyncRequired.View = .{};
                env.decodeBody(schema.ResyncRequired, &v, std.mem.Allocator.failing) catch return;
                if (v.view_generation != self.view.generation) return;
                self.viewLost(@min(v.retry_after_ns, max_retry_delay_ns), "the broker invalidated its view (reason {d})", .{v.reason});
                return;
            },
            .@"error" => {
                var v: schema.ErrorBody.View = .{};
                env.decodeBody(schema.ErrorBody, &v, std.mem.Allocator.failing) catch return;
                if (self.query) |q| if (std.mem.eql(u8, &v.related_request, &q.request)) {
                    self.query = null;
                    // Refused for good: no marker fits this client's
                    // bounds, so this view is never READY, and is not
                    // queried again; a newer one is. Otherwise tried
                    // again, under a new nonce.
                    if (v.recovery_action == schema.RECOVERY_TERMINAL) {
                        log_mod.dcps.warn("participant: the broker cannot answer its freshness query (error {d})", .{v.error_code});
                        self.refused_generation = q.generation;
                        self.query_due = null;
                        return;
                    }
                    self.query_due = self.driver.nowNs() +| idle_query_interval_ns;
                    self.driver.wake();
                    return;
                };
                if (!std.mem.eql(u8, &v.related_request, &self.view_request)) return;
                self.viewLost(0, "the broker refused its view (error {d})", .{v.error_code});
                return;
            },
            .commit => {
                var v: schema.CommitReply.View = .{};
                env.decodeBody(schema.CommitReply, &v, std.mem.Allocator.failing) catch return;
                self.upload.onCommit(.{
                    .related_request = v.related_request,
                    .commit_kind = v.commit_kind,
                    .store_cut = v.store_cut,
                    .inventory_generation = v.inventory_generation,
                    .origin_revision = v.origin_revision,
                }, &frames) catch |err| self.failUpload(failureOfError(err));
                if (v.commit_kind == schema.COMMIT_INVENTORY and self.upload.state == .committed) {
                    self.retry_delay_ns = 0;
                    self.upload_failure = .no_failure;
                }
            },
            .reject => {
                var v: schema.RejectReply.View = .{};
                env.decodeBody(schema.RejectReply, &v, std.mem.Allocator.failing) catch return;
                const was_failed = self.upload.state == .failed;
                self.upload.onReject(v.failure.related_request, v.inventory_generation);
                if (self.upload.state == .failed and !was_failed and self.retry_delay_ns == 0)
                    log_mod.dcps.warn("participant: the broker refused its origin state (error {d}); retrying with a fresh inventory", .{v.failure.error_code});
            },
            else => return,
        }
        self.send(frames.items);
        // Not in a turn: one runs the retry when due.
        self.settle();
        if (self.retry_at != null) self.driver.wake();
    }

    fn onSettled(ctx: *anyopaque) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        self.publishStatus();
        if (!self.removal_pending.load(.acquire)) return;
        // An empty local queue can still mean the change is held behind an
        // inventory or awaiting a MUTATE result. Check the entire upload in
        // the driver context and the producer queue under mu.
        const failed = !self.established.load(.acquire) or self.upload.state == .failed;
        if (!failed and (self.upload.state != .committed or self.upload.held.count() != 0 or
            self.upload.outstanding.count() != 0)) return;
        self.mu.lock();
        defer self.mu.unlock();
        if (!failed and self.queue.items.len != 0) return;
        self.removal_pending.store(false, .monotonic);
        if (self.retirement) |w| w.settle(if (failed) .part_failed else .satisfied);
    }

    fn publishStatus(self: *Client) void {
        const cell = self.status orelse return;
        cell.publish(self.currentStatus());
    }

    /// The participant's discovery status as the client has it (api.md
    /// "What ready means"): READY once admitted, with the inventory
    /// committed, the view installed whole and followed, and a freshness
    /// marker applied to it.
    pub fn currentStatus(self: *const Client) discovery_status.Status {
        const admission = &self.driver.client;
        var s: discovery_status.Status = .{
            .view = self.view_policy,
            .failure = failureOf(admission.failure),
            .pending_local_records = self.upload.pendingRecords(),
            .rejected_local_records = self.upload.rejectedRecords(),
        };
        switch (admission.phase) {
            .idle => s.phase = .connecting,
            .introducing => s.phase = .introducing,
            .registering => s.phase = .registering,
            .backoff => {
                s.phase = .backoff;
                s.retry_pending = true;
            },
            .failed => s.phase = .failed,
            // A lost session is no longer established: admission backs off.
            .established => {
                const session = admission.session();
                s.has_session = true;
                s.broker_epoch = session.broker_epoch;
                s.session_id = session.session_id;
                s.owner_generation = session.owner_generation;
                s.view_complete = self.view.live;
                s.view_generation = if (self.view.live) self.view.generation else 0;
                // A refusal first, while refused records remain.
                s.failure = if (self.upload.rejectedRecords() != 0) .registration_rejected else self.upload_failure;
                // With the view's members accounted for by a marker.
                s.ready = s.view_complete and self.upload.state == .committed and self.marker_generation == self.view.generation;
                s.phase = if (s.ready) .ready else .synchronizing;
                // A failed upload always starts over, once the results it
                // awaits are in.
                s.retry_pending = self.upload.state == .failed or self.retry_at != null or self.view_retry_at != null;
            },
        }
        return s;
    }

    fn failureOf(f: client_admission.Failure) discovery_status.Failure {
        return switch (f) {
            .none => .no_failure,
            .transaction_expired => .timeout,
            .path_closed => .transport_failure,
            .lease_lapsed => .timeout,
            // The rest by name.
            inline else => |tag| @field(discovery_status.Failure, @tagName(tag)),
        };
    }
};

const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

pub fn brokerLocator(address: config_mod.BrokerAddress) Locator {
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

test "one address of either transport and family, and any view, run" {
    const udp = try config_mod.BrokerAddress.parse("udp://192.0.2.1:7400");
    const tcp = try config_mod.BrokerAddress.parse("tcp://192.0.2.1:7400");
    const v6 = try config_mod.BrokerAddress.parse("udp://[2001:db8::1]:7400");
    for ([_]config_mod.BrokerAddress{ udp, tcp, v6 }) |a| {
        const broker: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{a} };
        try testing.expectEqual(null, unsupported(&broker));
        const ready: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{a}, .startup = .require_ready };
        try testing.expectEqual(null, unsupported(&ready));
        const topics: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{a}, .view = .topic_candidates };
        try testing.expectEqual(null, unsupported(&topics));
        const partitions: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{a}, .view = .topic_partition_candidates };
        try testing.expectEqual(null, unsupported(&partitions));
    }

    const cases = [_]config_mod.BrokerConfig{
        .{ .enabled = true },
        .{ .enabled = true, .addresses = &.{ udp, tcp } },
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
    try testing.expectEqualSlices(u32, &.{ intro.feature_topic_candidates, intro.feature_topic_partition_candidates }, service.supported_features.slice());
}
