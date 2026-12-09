//! A participant's broker client: from its resolved broker configuration,
//! the service capabilities its SPDP announcement carries and the bootstrap
//! driver that takes it to ACCEPT and confirms it on the session's CONTROL
//! stream (protocol.md "SPDP-based broker service establishment" and
//! "Establishment ordering"), then uploads the participant's origin
//! inventory and follows it with each local change (`origin_upload.zig`).
//! No view or readiness runs yet.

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
const Mutex = @import("../util/mutex.zig").Mutex;
const guid_gen = @import("../util/guid_gen.zig");
const record = @import("origin_record.zig");
const inventory = @import("inventory.zig");
const origin_upload = @import("origin_upload.zig");
const origin = @import("../discovery/origin.zig");
const view_stage = @import("view_stage.zig");
const discovery_status = @import("discovery_status.zig");

const schema = wire.schema;
const Locator = tr.Locator;
const ClientDriver = driver_mod.ClientDriver;

/// Why a broker configuration cannot run yet, or null when it can: one
/// address, UDP or TCP, IPv4 or IPv6, and the whole view. Either startup
/// policy runs; the factory waits for BROKER_REQUIRE_READY.
pub fn unsupported(broker: *const config_mod.BrokerConfig) ?[]const u8 {
    if (broker.addresses.len != 1) return "only one broker address is implemented";
    if (broker.view != .all) return "only the whole broker view is implemented";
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

pub const Client = struct {
    alloc: std.mem.Allocator,
    driver: *ClientDriver,
    /// For a TCP broker: the client's own transport, apart from user data.
    tcp: ?*TcpTransport = null,
    /// Set once the broker's ACCEPT is validated.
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
        };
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
                .view_mode = schema.VIEW_ALL,
                .receive_limits = .{
                    .maximum_frame_bytes = max_frame,
                    .maximum_record_bytes = max_frame,
                    .maximum_records = max_view_records,
                    .maximum_view_bytes = max_view_bytes,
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
        self.driver.stop();
        if (comptime hosted_tcp) if (self.tcp) |t| t.deinit();
        self.tcp = null;
    }

    pub fn destroy(self: *Client) void {
        self.driver.destroy();
        self.upload.deinit();
        self.view.deinit();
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
                if (self.queue.append(self.alloc, c)) |_| break :blk true else |_| {}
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
        self.drain();
        self.uploadCut();
        self.settle();
        // The confirming VIEW_REQUEST was the session's first.
        self.view.newSession();
        const generation = self.view.request();
        std.debug.assert(generation == driver_mod.first_view_generation);
        self.view_request = self.driver.first_view_request;
        self.view_retry_at = null;
    }

    /// In the driver's context: the queued changes go to the upload, and a
    /// failed one is retried once due. Returns when it is next due.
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
        const view_at = self.view_retry_at orelse return self.retry_at;
        const upload_at = self.retry_at orelse return view_at;
        return @min(view_at, upload_at);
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
    /// that grows with each failure in a row.
    fn settle(self: *Client) void {
        if (self.upload.state != .failed or self.upload.outstanding.count() != 0 or self.retry_at != null) return;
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
        self.driver.prng.random().bytes(&self.view_request);
        var buf: [256]u8 = undefined;
        const frame = wire.writeEnvelope(&buf, .view_request, self.view_request, &.{}, schema.ViewRequest{
            .view_mode = schema.VIEW_ALL,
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
                // An installed snapshot ends a row of losses.
                if (seq == 0) self.view_delay_ns = 0;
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
            else => return,
        };
        self.viewAction(action);
    }

    /// The broker's COMMIT and REJECT replies, on CONTROL, its view's
    /// invalidations, and its ERRORs for a view request; on STATE, its view.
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
    }

    fn publishStatus(self: *Client) void {
        const cell = self.status orelse return;
        cell.publish(self.currentStatus());
    }

    /// The participant's discovery status as the client has it (api.md
    /// "What ready means"): READY once admitted, with the inventory
    /// committed and the view installed whole and followed.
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
            // Nothing reconnects a lost session yet.
            .established => if (self.driver.streams == null) {
                s.phase = .failed;
                s.failure = if (self.driver.lease_lapsed) .timeout else .transport_failure;
            } else {
                const session = admission.session();
                s.has_session = true;
                s.broker_epoch = session.broker_epoch;
                s.session_id = session.session_id;
                s.owner_generation = session.owner_generation;
                s.view_complete = self.view.live;
                s.view_generation = if (self.view.live) self.view.generation else 0;
                // A refusal first, while refused records remain.
                s.failure = if (self.upload.rejectedRecords() != 0) .registration_rejected else self.upload_failure;
                s.ready = s.view_complete and self.upload.state == .committed;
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
            // The rest by name.
            inline else => |tag| @field(discovery_status.Failure, @tagName(tag)),
        };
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
        const ready: config_mod.BrokerConfig = .{ .enabled = true, .addresses = &.{a}, .startup = .require_ready };
        try testing.expectEqual(null, unsupported(&ready));
    }

    const cases = [_]config_mod.BrokerConfig{
        .{ .enabled = true },
        .{ .enabled = true, .addresses = &.{ udp, tcp } },
        .{ .enabled = true, .addresses = &.{udp}, .view = .topic_candidates },
        .{ .enabled = true, .addresses = &.{udp}, .view = .topic_partition_candidates },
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
