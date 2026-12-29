//! TypeLookup service (DDS-XTypes 1.3 §7.6.3.3): server and client.
//!
//! **Server.** A peer that receives this participant's PID_TYPE_INFORMATION
//! and lacks the TypeObjects asks for them: it writes a `TypeLookup_Request`
//! to the request reader, and reads the `TypeLookup_Reply` from the reply
//! writer. Requests are answered from the participant's type metadata
//! registry. The reply writer is reliable and volatile. It keeps a reply
//! until every matched reply reader has acknowledged it, and at most the
//! last `reply_depth`: a peer that never acknowledges can hold only that
//! many, and a client whose reply was dropped first is sent a GAP for it,
//! and asks again. Each reply goes to every matched reply reader; a client
//! keeps those whose related request is its own (1.3 §7.6.3.3.4).
//!
//! **Client.** Matching asks whether a reader's type is assignable from a
//! writer's when one is local and the other remote, and their identifiers
//! differ (`judgement`). Unless that is known, the client fetches the remote
//! type's minimal TypeObjects from the remote endpoint's participant with
//! `getTypes`: first the type and what its TypeInformation lists, then
//! whatever the TypeObjects received name that neither this participant nor
//! the cache has. Fetched TypeObjects are checked against their identifiers
//! and cached (`xtypes.remote_types`) while a participant that sent them
//! remains. A request without a reply is sent again, with backoff, while the
//! participant remains; so that one that never answers can't hold up the
//! others, few of a participant's types wait at once (`max_wants_per_peer`),
//! and a type refused for want of room is asked for again once there is
//! some. Once the remote type is whole, it is compared with the local one,
//! under the reader's policy and the pair's encoding version, the answer
//! kept while the participant remains, and the participant's
//! `on_types_judged` told. A peer that doesn't announce a
//! server is never asked: its types are unresolved.
//!
//! Builtin-endpoint matching and dispatch reuse BuiltinPair; the endpoints
//! receive through SEDP's metatraffic listener, after SEDP and WLP.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const iface = @import("interface.zig");
const tr_iface = @import("../transport/interface.zig");
const guid_mod = @import("../rtps/guid.zig");
const pid_mod = @import("../rtps/pid.zig");
const writer_sm_mod = @import("../rtps/writer_sm.zig");
const reader_sm_mod = @import("../rtps/reader_sm.zig");
const submessage_mod = @import("../rtps/message/submessage.zig");
const history_mod = @import("../rtps/history.zig");
const time_mod = @import("../util/time.zig");
const Mutex = @import("../util/mutex.zig").Mutex;
const DrainQueue = @import("../util/drain_queue.zig").DrainQueue;
const builtin_endpoint_mod = @import("builtin_endpoint.zig");
const runtime_mod = @import("../runtime/core.zig");
const xtypes = @import("../xtypes/root.zig");

const Transport = tr_iface.Transport;
const Guid = guid_mod.Guid;
const GuidPrefix = guid_mod.GuidPrefix;
const EntityIds = guid_mod.EntityIds;
const StatefulWriter = writer_sm_mod.StatefulWriter;
const StatefulReader = reader_sm_mod.StatefulReader;
const BuiltinEndpointSet = pid_mod.BuiltinEndpointSet;
const BuiltinPair = builtin_endpoint_mod.BuiltinPair;
const TypeKey = xtypes.TypeKey;
const codec = xtypes.type_lookup;
const remote_types = xtypes.remote_types;

/// The bits of a TypeLookup server: its request reader and reply writer.
pub const server_endpoints: u32 =
    BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_READER |
    BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_WRITER;

/// The bits a participant with this service adds to its BuiltinEndpointSet:
/// a server's and a client's (request writer, reply reader).
pub const advertised_endpoints: u32 = server_endpoints |
    BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_WRITER |
    BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_READER;

/// The most replies the reply writer keeps unacknowledged.
pub const reply_depth = 64;
/// The most requests the request writer keeps unacknowledged.
pub const request_depth = 64;
/// The most bytes of fetched TypeObjects kept.
pub const cache_size: usize = 4 << 20;
/// The most remote types waiting to be fetched.
pub const max_wants = 256;
/// The most of them from one participant, so that one which never answers
/// can't keep the others' types from being fetched.
pub const max_wants_per_peer = 16;
/// The wait for a reply before the first resend; it doubles each time, up
/// to `max_retry_ns`.
pub const first_retry_ns: i64 = std.time.ns_per_s;
/// The longest wait between resends.
pub const max_retry_ns: i64 = 16 * std.time.ns_per_s;
/// The most answers kept; past it, the oldest is dropped, and asked again
/// if matching needs it.
pub const max_decided = 1024;
/// The most requests made for one remote type: each asks for what the
/// TypeObjects received so far name and nothing has.
pub const max_rounds = 16;

/// What a request reader or reply reader received, processed with no lock
/// held.
const Inbound = struct {
    kind: enum { request, reply },
    payload: []u8,
    /// The participant whose writer sent it.
    sender: GuidPrefix,
};

/// A remote type to fetch, and the local type to compare it with.
const Want = struct {
    prefix: GuidPrefix,
    /// The remote endpoint's GUID, for logs.
    endpoint: [16]u8,
    is_writer: bool,
    /// The remote type's name, for logs.
    type_name: []u8,
    root: TypeKey,
    local: TypeKey,
    consistency: iface.TypeConsistency,
    encoding_version_2: bool,
    /// What its TypeInformation lists, asked for with it.
    listed: []const TypeKey,
    /// Requests made for it.
    rounds: u8 = 0,

    fn deinit(self: Want, alloc: std.mem.Allocator) void {
        alloc.free(self.type_name);
        alloc.free(self.listed);
    }
};

/// A comparison's answer, for a remote type of a participant.
const Decided = struct {
    prefix: GuidPrefix,
    root: TypeKey,
    local: TypeKey,
    is_writer: bool,
    consistency: iface.TypeConsistency,
    encoding_version_2: bool,
    judgement: Judgement,

    fn answers(self: Decided, prefix: GuidPrefix, root: TypeKey, q: *const iface.TypeQuery) bool {
        return self.prefix.eql(prefix) and self.root.eql(root) and self.local.eql(q.local) and self.is_writer == q.is_writer and
            std.meta.eql(self.consistency, q.consistency) and self.encoding_version_2 == q.encoding_version_2;
    }
};

/// A request sent and not yet answered.
const Pending = struct {
    prefix: GuidPrefix,
    sequence: u32,
    keys: []TypeKey,
    /// The wait before the next resend.
    backoff_ns: i64,
    due_ns: i64,
};

pub const Judgement = iface.TypeJudgement;

pub const TypeLookupEndpoints = struct {
    pub const Outcome = Judgement;

    alloc: std.mem.Allocator,
    transport: Transport,
    /// Our request reader, matched to peers' request writers; our request
    /// writer, to peers' request readers.
    requests: BuiltinPair = .{
        .writer_entity_id = EntityIds.tl_svc_req_writer,
        .reader_entity_id = EntityIds.tl_svc_req_reader,
        .remote_writer_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_WRITER,
        .remote_reader_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_READER,
        .reliable = true,
    },
    /// Our reply writer, matched to peers' reply readers; our reply reader,
    /// to peers' reply writers.
    replies: BuiltinPair = .{
        .writer_entity_id = EntityIds.tl_svc_reply_writer,
        .reader_entity_id = EntityIds.tl_svc_reply_reader,
        .remote_writer_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_WRITER,
        .remote_reader_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_READER,
        .reliable = true,
    },
    /// The participant's, from `start`; null serves and compares nothing.
    registry: ?*xtypes.Registry = null,
    /// The participant's, from `start`: requests naming another are ignored.
    local_prefix: GuidPrefix = .{ .bytes = @splat(0) },
    tracer: trace.Tracer = trace.Tracer.noop(),
    runtime: ?*runtime_mod.Runtime = null,
    /// Requests and replies the readers received under their locks,
    /// processed from their on_flush: answering writes to the reply writer.
    deferred: DrainQueue(Inbound) = .{},

    /// Guards the client's state below.
    mu: Mutex = .{},
    cache: remote_types.Cache,
    wants: std.ArrayList(Want) = .empty,
    /// Answers, oldest first.
    decided: std.ArrayList(Decided) = .empty,
    /// The participants whose types were judged since `step` last told,
    /// and those refused for want of room since room was made.
    judged_peers: std.ArrayList(GuidPrefix) = .empty,
    /// Participants with a type not fetched for want of room: told, as if
    /// judged, once a wanted type leaves, so that it is asked for again.
    refused: std.ArrayList(GuidPrefix) = .empty,
    /// The participant's, from `start`: told of judged types.
    callbacks: ?*const iface.Callbacks = null,
    pending: std.ArrayList(Pending) = .empty,
    /// Peers that announce a server.
    servers: std.ArrayList(GuidPrefix) = .empty,
    next_sequence: u32 = 1,
    /// Sends requests and resends them; on the runtime's timers context.
    timer: runtime_mod.Timer = undefined,
    has_timer: bool = false,
    stopping: bool = false,
    /// Test builds: each comparison's outcome, in order.
    judged: if (builtin.is_test) std.ArrayList(Judgement) else void = if (builtin.is_test) .empty else {},

    const Self = @This();

    pub fn init(alloc: std.mem.Allocator, transport: Transport) !*Self {
        const self = try alloc.create(Self);
        self.* = .{ .alloc = alloc, .transport = transport, .cache = remote_types.Cache.init(alloc, cache_size) };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.requests.deinit();
        self.replies.deinit();
        self.deferred.deinit(self.alloc, self);
        self.cache.deinit();
        for (self.wants.items) |w| w.deinit(self.alloc);
        self.wants.deinit(self.alloc);
        self.decided.deinit(self.alloc);
        self.judged_peers.deinit(self.alloc);
        self.refused.deinit(self.alloc);
        for (self.pending.items) |p| self.alloc.free(p.keys);
        self.pending.deinit(self.alloc);
        self.servers.deinit(self.alloc);
        if (builtin.is_test) self.judged.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
    }

    /// Runs the writers' heartbeats on `rt`, and the client's requests on a
    /// timer in `timers`. Call once, before `start`.
    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime, timers: *runtime_mod.Context) void {
        self.runtime = rt;
        self.timer = runtime_mod.Timer.init(timers, onTimer);
        self.has_timer = true;
    }

    pub fn start(self: *Self, local: *const iface.ParticipantAnnouncement, callbacks: ?*const iface.Callbacks) !void {
        self.registry = local.type_metadata;
        self.callbacks = callbacks;
        const prefix = local.guid.prefix;
        self.local_prefix = prefix;
        self.replies.writer = try StatefulWriter.init(
            self.alloc,
            Guid{ .prefix = prefix, .entity_id = EntityIds.tl_svc_reply_writer },
            self.transport,
            .keep_last,
            reply_depth,
            EntityIds.tl_svc_reply_reader,
            local.fragment_size,
            false, // VOLATILE: a reply is for the requests already made
        );
        // No replay: a reply is dropped once acknowledged.
        self.replies.writer.?.drop_acked = true;
        self.replies.writer.?.final_when_idle = true;
        self.replies.writer.?.setTracer(self.tracer);
        if (self.runtime) |rt| self.replies.writer.?.attachRuntime(rt);

        self.requests.reader = try StatefulReader.init(
            self.alloc,
            Guid{ .prefix = prefix, .entity_id = EntityIds.tl_svc_req_reader },
            self.transport,
            true,
        );
        self.requests.reader.?.setTracer(self.tracer);
        self.requests.reader.?.setCallback(.{ .ctx = self, .on_data = onRequest, .on_flush = onFlush });

        self.requests.writer = try StatefulWriter.init(
            self.alloc,
            Guid{ .prefix = prefix, .entity_id = EntityIds.tl_svc_req_writer },
            self.transport,
            .keep_last,
            request_depth,
            EntityIds.tl_svc_req_reader,
            local.fragment_size,
            false, // VOLATILE: a request is for the servers there now
        );
        self.requests.writer.?.drop_acked = true;
        self.requests.writer.?.final_when_idle = true;
        self.requests.writer.?.setTracer(self.tracer);
        if (self.runtime) |rt| self.requests.writer.?.attachRuntime(rt);

        self.replies.reader = try StatefulReader.init(
            self.alloc,
            Guid{ .prefix = prefix, .entity_id = EntityIds.tl_svc_reply_reader },
            self.transport,
            true,
        );
        self.replies.reader.?.setTracer(self.tracer);
        // A reply larger than the cache couldn't be kept anyway.
        self.replies.reader.?.setReassemblyLimits(.{ .max_bytes = cache_size });
        self.replies.reader.?.setCallback(.{ .ctx = self, .on_data = onReply, .on_flush = onFlush });
    }

    pub fn stop(self: *Self) void {
        {
            self.mu.lock();
            defer self.mu.unlock();
            self.stopping = true;
        }
        if (self.has_timer) self.runtime.?.cancelTimer(&self.timer);
        self.replies.stop();
        self.requests.stop();
    }

    /// From the reconciled participant record.
    pub fn onParticipantDiscovered(ctx: *anyopaque, data: *const iface.ParticipantData) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const uc = iface.filterReachableLocators(self.alloc, data.metatraffic_unicast_locators, self.transport, "type lookup metatraffic unicast", self);
        defer self.alloc.free(uc);
        const mc = iface.filterReachableLocators(self.alloc, data.metatraffic_multicast_locators, self.transport, "type lookup metatraffic multicast", self);
        defer self.alloc.free(mc);
        self.requests.matchRemote(self.alloc, data, uc, mc);
        self.replies.matchRemote(self.alloc, data, uc, mc);
        if (data.builtin_endpoint_set & server_endpoints == server_endpoints and !data.guid.prefix.eql(self.local_prefix)) {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.serverIndexLocked(data.guid.prefix) != null) return;
            self.servers.append(self.alloc, data.guid.prefix) catch {
                log.xtypes.warn("type lookup: out of memory recording a server; its types won't be fetched", .{});
                return;
            };
            // A comparison made while the peer had no server can now run.
            var i: usize = 0;
            while (i < self.decided.items.len) {
                const d = self.decided.items[i];
                if (d.judgement == .unresolved and d.prefix.eql(data.guid.prefix)) {
                    _ = self.decided.orderedRemove(i);
                } else i += 1;
            }
        }
    }

    pub fn onParticipantLost(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.unmatchWithdrawn(prefix, advertised_endpoints);
    }

    /// Our fetches depend only on the remote server. A peer can stop
    /// asking us for types while still answering our outstanding requests.
    pub fn unmatchWithdrawn(self: *Self, prefix: GuidPrefix, removed: u32) void {
        self.requests.unmatchWithdrawn(prefix, removed);
        self.replies.unmatchWithdrawn(prefix, removed);
        if (removed & server_endpoints == 0) return;
        self.mu.lock();
        const tell = self.forgetLocked(prefix);
        self.mu.unlock();
        if (tell) self.kick();
    }

    /// Forgets what the client knows of `prefix`'s types. Returns whether a
    /// refused participant is now to be told (see `refused`).
    fn forgetLocked(self: *Self, prefix: GuidPrefix) bool {
        const wanted = self.wants.items.len;
        if (self.serverIndexLocked(prefix)) |i| _ = self.servers.swapRemove(i);
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const p = self.pending.items[i];
            if (p.prefix.eql(prefix)) {
                self.alloc.free(p.keys);
                _ = self.pending.swapRemove(i);
            } else i += 1;
        }
        i = 0;
        while (i < self.wants.items.len) {
            const w = self.wants.items[i];
            if (w.prefix.eql(prefix)) {
                w.deinit(self.alloc);
                _ = self.wants.swapRemove(i);
            } else i += 1;
        }
        i = 0;
        while (i < self.decided.items.len) {
            if (self.decided.items[i].prefix.eql(prefix)) _ = self.decided.orderedRemove(i) else i += 1;
        }
        self.cache.dropSupplier(prefix.bytes);
        removePrefix(&self.refused, prefix);
        return self.makeRoomLocked(wanted);
    }

    /// Tells the participants refused for want of room, once `wanted` types
    /// were wanted and fewer are. Returns whether there were any.
    fn makeRoomLocked(self: *Self, wanted: usize) bool {
        if (self.wants.items.len >= wanted or self.refused.items.len == 0) return false;
        for (self.refused.items) |p| self.noteJudgedLocked(p);
        self.refused.clearRetainingCapacity();
        return true;
    }

    fn noteJudgedLocked(self: *Self, prefix: GuidPrefix) void {
        for (self.judged_peers.items) |p| {
            if (p.eql(prefix)) return;
        }
        self.judged_peers.append(self.alloc, prefix) catch {};
    }

    fn removePrefix(list: *std.ArrayList(GuidPrefix), prefix: GuidPrefix) void {
        for (list.items, 0..) |p, i| if (p.eql(prefix)) {
            _ = list.swapRemove(i);
            return;
        };
    }

    fn serverIndexLocked(self: *Self, prefix: GuidPrefix) ?usize {
        for (self.servers.items, 0..) |s, i| if (s.eql(prefix)) return i;
        return null;
    }

    /// What SEDP and WLP don't take, from SEDP's metatraffic listener.
    pub fn tryHandle(ctx: *anyopaque, sm: submessage_mod.SubMessage, src_prefix: GuidPrefix) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.requests.tryHandle(sm, src_prefix) or self.replies.tryHandle(sm, src_prefix);
    }

    /// For filterReachableLocators: a locator kind discovery can't reach.
    pub fn warnUnsupportedLocatorOnce(_: *Self, loc: tr_iface.Locator, context: []const u8) void {
        log.xtypes.debug("type lookup: ignoring unsupported {s} locator kind={d}", .{ context, loc.wireKind() });
    }

    // ── Server ────────────────────────────────────────────────────────────────

    /// Under the request reader's lock: queue a copy for onFlush.
    fn onRequest(ctx: *anyopaque, change: *const history_mod.CacheChange) history_mod.Delivery {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.queue(.request, change.data, change.writer_guid.prefix);
    }

    /// Under the reply reader's lock: queue a copy for onFlush.
    fn onReply(ctx: *anyopaque, change: *const history_mod.CacheChange) history_mod.Delivery {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.queue(.reply, change.data, change.writer_guid.prefix);
    }

    fn queue(self: *Self, kind: @FieldType(Inbound, "kind"), data: []const u8, sender: GuidPrefix) history_mod.Delivery {
        const copy = self.alloc.dupe(u8, data) catch {
            log.xtypes.warn("type lookup: out of memory queueing a {s}; dropped", .{@tagName(kind)});
            return .dropped;
        };
        self.deferred.push(self.alloc, .{ .kind = kind, .payload = copy, .sender = sender }) catch {
            self.alloc.free(copy);
            log.xtypes.warn("type lookup: out of memory queueing a {s}; dropped", .{@tagName(kind)});
            return .dropped;
        };
        return .kept;
    }

    fn onFlush(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deferred.drain(self.alloc, self);
    }

    /// DrainQueue context: answer a request, or take a reply, with no lock
    /// held.
    pub fn process(self: *Self, in: Inbound) void {
        defer self.alloc.free(in.payload);
        switch (in.kind) {
            .request => self.answer(in.payload) catch |err| log.xtypes.debug("type lookup: request not answered: {s}", .{@errorName(err)}),
            .reply => self.takeReply(in.payload, in.sender) catch |err| log.xtypes.debug("type lookup: reply dropped: {s}", .{@errorName(err)}),
        }
    }

    /// DrainQueue context: one never processed.
    pub fn discard(self: *Self, in: Inbound) void {
        self.alloc.free(in.payload);
    }

    fn answer(self: *Self, payload: []const u8) !void {
        const registry = self.registry orelse return;
        const writer = self.replies.writer orelse return;
        const req = (try codec.decodeRequest(self.alloc, payload)) orelse return error.UnknownOperation;
        defer req.deinit(self.alloc);
        // Another server's request: its answer is that server's to give.
        if (req.target) |target| {
            if (!std.mem.eql(u8, &target, &self.local_prefix.bytes)) return;
        }
        const reply = try codec.encodeReply(self.alloc, registry, &req);
        defer self.alloc.free(reply);
        _ = try writer.write(.alive, time_mod.RtpsTimestamp.now(), history_mod.INSTANCE_HANDLE_NIL, history_mod.INSTANCE_HANDLE_NIL, reply);
    }

    // ── Client ────────────────────────────────────────────────────────────────

    /// The answer to `q`, if known. Otherwise null, and the remote type is
    /// fetched and compared: `on_types_judged` tells when. Queues the work:
    /// callers may hold their own locks.
    pub fn judgement(self: *Self, q: *const iface.TypeQuery) ?Judgement {
        if (self.registry == null) return .unresolved;
        const root = xtypes.metadata.minimalKeyOf(q.type_information) orelse return .unresolved;
        const prefix = q.endpoint.prefix;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.stopping) return null;
            for (self.decided.items) |d| {
                if (d.answers(prefix, root, q)) return d.judgement;
            }
            // One comparison per remote type, local type, direction, policy
            // and encoding.
            for (self.wants.items) |w| {
                if (w.prefix.eql(prefix) and w.root.eql(root) and w.local.eql(q.local) and w.is_writer == q.is_writer and
                    std.meta.eql(w.consistency, q.consistency) and w.encoding_version_2 == q.encoding_version_2) return null;
            }
            var of_peer: usize = 0;
            for (self.wants.items) |w| {
                if (w.prefix.eql(prefix)) of_peer += 1;
            }
            if (self.wants.items.len == max_wants or of_peer == max_wants_per_peer) {
                log.xtypes.info("type lookup: too many types waiting; type '{s}' of remote {s} not fetched yet", .{ q.type_name, kindName(q.is_writer) });
                for (self.refused.items) |p| {
                    if (p.eql(prefix)) break;
                } else self.refused.append(self.alloc, prefix) catch {};
                return null;
            }
            const listed = (xtypes.metadata.minimalDependencies(self.alloc, q.type_information) catch null) orelse &.{};
            const type_name = self.alloc.dupe(u8, q.type_name) catch {
                self.alloc.free(listed);
                return null;
            };
            self.wants.append(self.alloc, .{
                .prefix = prefix,
                .endpoint = std.mem.toBytes(q.endpoint),
                .is_writer = q.is_writer,
                .type_name = type_name,
                .root = root,
                .local = q.local,
                .consistency = q.consistency,
                .encoding_version_2 = q.encoding_version_2,
                .listed = listed,
            }) catch {
                self.alloc.free(type_name);
                self.alloc.free(listed);
                return null;
            };
        }
        self.kick();
        return null;
    }

    /// Runs the client's work soon, on the runtime.
    fn kick(self: *Self) void {
        if (!self.has_timer) return;
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.stopping) _ = self.runtime.?.armTimerNoLater(&self.timer, 0);
    }

    fn onTimer(t: *runtime_mod.Timer, turn: *runtime_mod.Turn) void {
        const self: *Self = @alignCast(@fieldParentPtr("timer", t));
        const next = self.step(turn.now_ns);
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.stopping) if (next) |due| {
            _ = turn.runtime.armTimerNoLater(&self.timer, due);
        };
    }

    /// A request to send, built under `mu` and sent after.
    const Send = struct { payload: []u8 };

    /// Compares what is whole, asks for what is missing, and resends what
    /// went unanswered, then tells the participant whose types it judged.
    /// Returns when to run again, if anything waits.
    pub fn step(self: *Self, now_ns: i64) ?i64 {
        var sends: std.ArrayList(Send) = .empty;
        defer {
            for (sends.items) |s| self.alloc.free(s.payload);
            sends.deinit(self.alloc);
        }
        var judged: std.ArrayList(GuidPrefix) = .empty;
        defer judged.deinit(self.alloc);
        const next = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.stopping) return null;
            self.retryLocked(now_ns, &sends);
            self.advanceLocked(now_ns, &sends);
            std.mem.swap(std.ArrayList(GuidPrefix), &judged, &self.judged_peers);
            var next: ?i64 = null;
            for (self.pending.items) |p| next = if (next) |n| @min(n, p.due_ns) else p.due_ns;
            break :blk next;
        };
        if (self.callbacks) |cbs| if (cbs.on_types_judged) |f| for (judged.items) |prefix| f(cbs.ctx, prefix);
        if (self.requests.writer) |writer| for (sends.items) |s| {
            _ = writer.write(.alive, time_mod.RtpsTimestamp.now(), history_mod.INSTANCE_HANDLE_NIL, history_mod.INSTANCE_HANDLE_NIL, s.payload) catch |err| {
                log.xtypes.debug("type lookup: request not sent: {s}", .{@errorName(err)});
            };
        };
        return next;
    }

    /// Resends requests past due, the same request each time, so a late
    /// reply to an earlier attempt still answers it. A request that can't be
    /// built again is dropped: what waits on it asks again.
    fn retryLocked(self: *Self, now_ns: i64, sends: *std.ArrayList(Send)) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const p = &self.pending.items[i];
            if (p.due_ns > now_ns) {
                i += 1;
                continue;
            }
            if (self.encodeLocked(p.prefix, p.keys, p.sequence, sends)) {
                p.backoff_ns = @min(p.backoff_ns * 2, max_retry_ns);
                p.due_ns = now_ns + p.backoff_ns;
                i += 1;
                continue;
            }
            const gone = self.pending.swapRemove(i);
            self.alloc.free(gone.keys);
        }
    }

    /// Compares each wanted type that is whole, and asks for what the others
    /// miss that isn't already asked for.
    fn advanceLocked(self: *Self, now_ns: i64, sends: *std.ArrayList(Send)) void {
        const wanted = self.wants.items.len;
        defer _ = self.makeRoomLocked(wanted);
        const registry = self.registry orelse return;
        const chain: remote_types.Chain = .{ .sources = &.{ self.cache.source(), registry.source() } };
        var missing: std.ArrayList(TypeKey) = .empty;
        defer missing.deinit(self.alloc);
        var i: usize = 0;
        while (i < self.wants.items.len) {
            const w = &self.wants.items[i];
            const drop = drop: {
                if (self.serverIndexLocked(w.prefix) == null) {
                    log.xtypes.info("type lookup: the participant of remote {s} {x} serves no types; type '{s}' not compared", .{ kindName(w.is_writer), &w.endpoint, w.type_name });
                    self.judgeLocked(w.*, .unresolved);
                    break :drop true;
                }
                missing.clearRetainingCapacity();
                remote_types.missing(self.alloc, &self.cache, w.prefix.bytes, registry.source(), w.root, &missing) catch |err| {
                    switch (err) {
                        error.OutOfMemory => return,
                        error.CacheFull => {
                            log.xtypes.info("type lookup: the type of remote {s} {x} ('{s}') doesn't fit in the cache; not compared", .{ kindName(w.is_writer), &w.endpoint, w.type_name });
                            self.judgeLocked(w.*, .unresolved);
                        },
                        else => self.judgeLocked(w.*, .invalid),
                    }
                    break :drop true;
                };
                if (missing.items.len == 0) {
                    if (self.compareLocked(w.*, chain.source())) |j| self.judgeLocked(w.*, j);
                    break :drop true;
                }
                // Asked for the first time: what TypeInformation lists too.
                if (missing.items[0].eql(w.root) and missing.items.len == 1) {
                    for (w.listed) |k| {
                        if (chain.source().object(k) != null) continue;
                        const c = k.component();
                        for (missing.items) |m| {
                            if (m.eql(c)) break;
                        } else missing.append(self.alloc, c) catch return;
                    }
                }
                if (!(self.askLocked(w.prefix, missing.items, now_ns, sends) catch return)) break :drop false;
                w.rounds += 1;
                if (w.rounds > max_rounds) {
                    log.xtypes.info("type lookup: the type of remote {s} {x} ('{s}') is still not whole after {d} requests; not compared", .{ kindName(w.is_writer), &w.endpoint, w.type_name, max_rounds });
                    self.judgeLocked(w.*, .unresolved);
                    break :drop true;
                }
                break :drop false;
            };
            if (drop) {
                w.deinit(self.alloc);
                _ = self.wants.swapRemove(i);
            } else i += 1;
        }
    }

    /// Asks `prefix` for those of `keys` not already asked of it. Returns
    /// whether it asked.
    fn askLocked(self: *Self, prefix: GuidPrefix, keys: []const TypeKey, now_ns: i64, sends: *std.ArrayList(Send)) error{OutOfMemory}!bool {
        var ask: std.ArrayList(TypeKey) = .empty;
        defer ask.deinit(self.alloc);
        for (keys) |k| {
            const asked = asked: for (self.pending.items) |p| {
                if (!p.prefix.eql(prefix)) continue;
                for (p.keys) |q| if (q.eql(k)) break :asked true;
            } else false;
            if (!asked) try ask.append(self.alloc, k);
        }
        if (ask.items.len == 0) return false;
        try self.pending.ensureUnusedCapacity(self.alloc, 1);
        const owned = try ask.toOwnedSlice(self.alloc);
        const sequence = self.next_sequence;
        if (!self.encodeLocked(prefix, owned, sequence, sends)) {
            self.alloc.free(owned);
            return false;
        }
        self.next_sequence +%= 1;
        self.pending.appendAssumeCapacity(.{
            .prefix = prefix,
            .sequence = sequence,
            .keys = owned,
            .backoff_ns = first_retry_ns,
            .due_ns = now_ns + first_retry_ns,
        });
        return true;
    }

    /// Encodes request `sequence` for `keys` to `prefix`'s server, queued in
    /// `sends`. Returns whether it could be built.
    fn encodeLocked(self: *Self, prefix: GuidPrefix, keys: []const TypeKey, sequence: u32, sends: *std.ArrayList(Send)) bool {
        const id: codec.SampleIdentity = .{
            .writer_guid = std.mem.toBytes(Guid{ .prefix = self.local_prefix, .entity_id = EntityIds.tl_svc_req_writer }),
            .sequence_high = 0,
            .sequence_low = sequence,
        };
        sends.ensureUnusedCapacity(self.alloc, 1) catch return false;
        const payload = codec.encodeRequest(self.alloc, id, prefix.bytes, keys) catch return false;
        sends.appendAssumeCapacity(.{ .payload = payload });
        return true;
    }

    /// Takes a reply to one of this client's requests, from the participant
    /// it was asked of.
    fn takeReply(self: *Self, payload: []const u8, sender: GuidPrefix) !void {
        const reply = (try codec.decodeReply(self.alloc, payload)) orelse return;
        defer reply.deinit(self.alloc);
        const ours = std.mem.toBytes(Guid{ .prefix = self.local_prefix, .entity_id = EntityIds.tl_svc_req_writer });
        if (!std.mem.eql(u8, &reply.related.writer_guid, &ours) or reply.related.sequence_high != 0) return;
        {
            self.mu.lock();
            defer self.mu.unlock();
            const i = for (self.pending.items, 0..) |p, i| {
                if (p.sequence == reply.related.sequence_low and p.prefix.eql(sender)) break i;
            } else return;
            const p = self.pending.swapRemove(i);
            defer self.alloc.free(p.keys);
            const added = try self.cache.add(p.prefix.bytes, reply.objects);
            // Which minimal identifiers asked for complete TypeObjects answer.
            for (reply.complete_to_minimal) |pair| {
                for (p.keys) |k| {
                    if (k.eql(pair.minimal) or k.eql(pair.minimal.component())) break;
                } else continue;
                try self.cache.hint(p.prefix.bytes, pair.minimal, pair.complete);
            }
            if (added.mismatched != 0) log.xtypes.warn("type lookup: {d} TypeObjects from participant {x} don't match their identifiers; dropped", .{ added.mismatched, &p.prefix.bytes });
            if (added.full != 0) log.xtypes.info("type lookup: {d} TypeObjects from participant {x} dropped: the cache is full", .{ added.full, &p.prefix.bytes });
        }
        self.kick();
    }

    /// Whether the reader's type is assignable from the writer's: the local
    /// type's, for a remote writer; the remote type's, for a remote reader.
    /// Null out of memory: nothing is kept, and the next match asks again.
    fn compareLocked(self: *Self, w: Want, remote: xtypes.assignability.Source) ?Judgement {
        const local = self.registry.?.source();
        const options: xtypes.assignability.Options = .{
            .ignore_sequence_bounds = w.consistency.ignore_sequence_bounds,
            .ignore_string_bounds = w.consistency.ignore_string_bounds,
            .ignore_member_names = w.consistency.ignore_member_names,
            .prevent_type_widening = w.consistency.prevent_type_widening,
            .encoding_version_2 = w.encoding_version_2,
        };
        const result = if (w.is_writer)
            xtypes.assignability.isAssignable(self.alloc, local, w.local, remote, w.root, options)
        else
            xtypes.assignability.isAssignable(self.alloc, remote, w.root, local, w.local, options);
        const ok = result catch |err| return switch (err) {
            error.Unresolved => .unresolved,
            error.Invalid => .invalid,
            error.OutOfMemory => null,
        };
        return if (ok) .assignable else .not_assignable;
    }

    /// Keeps `j` as `w`'s answer, and has `step` tell `w`'s participant.
    fn judgeLocked(self: *Self, w: Want, j: Judgement) void {
        if (builtin.is_test) self.judged.append(self.alloc, j) catch {};
        const kind = kindName(w.is_writer);
        switch (j) {
            .assignable, .not_assignable => log.xtypes.info("type lookup: remote {s} {x} with type '{s}' {s} the local type (DDS-XTypes 1.3 §7.2.4)", .{
                kind,
                &w.endpoint,
                w.type_name,
                if (j == .assignable) "is consistent with" else "is NOT consistent with",
            }),
            .unresolved, .invalid => log.xtypes.info("type lookup: the type of remote {s} {x} ('{s}') could not be compared: {s}; it matches no local endpoint", .{ kind, &w.endpoint, w.type_name, @tagName(j) }),
        }
        if (self.decided.items.len == max_decided) _ = self.decided.orderedRemove(0);
        self.decided.append(self.alloc, .{
            .prefix = w.prefix,
            .root = w.root,
            .local = w.local,
            .is_writer = w.is_writer,
            .consistency = w.consistency,
            .encoding_version_2 = w.encoding_version_2,
            .judgement = j,
        }) catch {};
        self.noteJudgedLocked(w.prefix);
    }

    fn kindName(is_writer: bool) []const u8 {
        return if (is_writer) "writer" else "reader";
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testLocal(prefix: u8, registry: ?*xtypes.Registry) iface.ParticipantAnnouncement {
    return .{
        .guid = .{ .prefix = .{ .bytes = @splat(prefix) }, .entity_id = EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
        .type_metadata = registry,
    };
}

fn testPeer(prefix: u8, eps: u32) iface.ParticipantData {
    return .{
        .guid = .{ .prefix = .{ .bytes = @splat(prefix) }, .entity_id = EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = eps,
        .vendor_id = .{ .bytes = .{ 0, 0 } },
    };
}

test "type lookup endpoints match a peer's client and server endpoints" {
    const alloc = testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try TypeLookupEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const local = testLocal(1, null);
    try self.start(&local, null);
    defer self.stop();

    var peer = testPeer(2, 0x0000F000);
    TypeLookupEndpoints.onParticipantDiscovered(self, &peer);
    try testing.expectEqual(@as(usize, 1), self.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 1), self.replies.writer.?.reader_proxies.items.len);
    TypeLookupEndpoints.onParticipantLost(self, peer.guid.prefix);
    try testing.expectEqual(@as(usize, 0), self.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 0), self.replies.writer.?.reader_proxies.items.len);

    // A peer with only a TypeLookup server matches the client's endpoints,
    // and is asked for types.
    peer = testPeer(2, server_endpoints);
    TypeLookupEndpoints.onParticipantDiscovered(self, &peer);
    try testing.expectEqual(@as(usize, 0), self.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 0), self.replies.writer.?.reader_proxies.items.len);
    try testing.expectEqual(@as(usize, 1), self.requests.writer.?.reader_proxies.items.len);
    try testing.expectEqual(@as(usize, 1), self.replies.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 1), self.servers.items.len);
    // Discovered again: still one.
    TypeLookupEndpoints.onParticipantDiscovered(self, &peer);
    try testing.expectEqual(@as(usize, 1), self.servers.items.len);
    TypeLookupEndpoints.onParticipantLost(self, peer.guid.prefix);
    try testing.expectEqual(@as(usize, 0), self.servers.items.len);
}

test "a request is answered from on_flush, not on_data, with the registered TypeObjects" {
    const alloc = testing.allocator;
    const mock = @import("../transport/mock.zig");
    const wire = xtypes.wire;
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = xtypes.metadata.testHash(wire.EK_MINIMAL, 1), .object = "topic" },
    }, &.{.{ .key = xtypes.metadata.testHash(wire.EK_COMPLETE, 1), .object = "complete" }});
    defer md.deinit(alloc);
    var reg = xtypes.Registry.init(alloc);
    defer reg.deinit();
    try reg.register("T", md.type_information, md.type_objects);

    const self = try TypeLookupEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const local = testLocal(1, &reg);
    try self.start(&local, null);
    defer self.stop();

    // getTypes for the complete topic type, addressed to this participant
    // (prefix 01..01), its GUID in full as implementations send it.
    const ours = "dds.builtin.TOS.010101010101010101010101000001c1";
    var w: wire.Writer = .{ .origin = 4 };
    defer w.deinit(alloc);
    try w.bytes(alloc, &.{ 0x00, 0x07, 0x00, 0x00 });
    try w.bytes(alloc, &@as([16]u8, @splat(0x22)));
    try w.i32_(alloc, 0);
    try w.u32_(alloc, 7);
    try w.u32_(alloc, ours.len + 1);
    const name_at = w.buf.items.len;
    try w.bytes(alloc, ours);
    try w.u8_(alloc, 0);
    const call = try w.reserve(alloc);
    try w.u32_(alloc, codec.GET_TYPES_HASH);
    const in = try w.reserve(alloc);
    const m = try w.member(alloc, 0x0c536065);
    const seq = try w.reserve(alloc);
    try w.u32_(alloc, 1);
    try wire.writeIdentifier(&w, alloc, xtypes.metadata.testHash(wire.EK_COMPLETE, 1));
    w.patch(seq);
    w.patch(m);
    w.patch(in);
    w.patch(call);

    // A client to hold the reply for: unmatched, it is acknowledged at once.
    const client = testPeer(2, 0x0000F000);
    TypeLookupEndpoints.onParticipantDiscovered(self, &client);

    var ch = std.mem.zeroes(history_mod.CacheChange);
    ch.data = w.buf.items;
    _ = TypeLookupEndpoints.onRequest(self, &ch);
    const writer = self.replies.writer.?;
    try testing.expect(writer.cache.getChange(1) == null);
    TypeLookupEndpoints.onFlush(self);
    const reply = writer.cache.getChange(1) orelse return error.TestExpectedReply;
    var r: wire.Reader = .{ .buf = reply.data, .pos = 4, .origin = 4 };
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x22)), try r.bytes(16));
    _ = try r.i32_();
    try testing.expectEqual(@as(u32, 7), try r.u32_());
    try testing.expect(std.mem.indexOf(u8, reply.data, "complete") != null);

    // Acknowledged, the reply is dropped.
    const client_reader = Guid{ .prefix = client.guid.prefix, .entity_id = EntityIds.tl_svc_reply_reader };
    writer.handleAckNack(client_reader, 1, .{ .base = 2, .num_bits = 0, .bitmap = std.mem.zeroes([8]u32) }, 1, false);
    try testing.expect(writer.cache.getChange(1) == null);

    // A request for another participant gets no reply: its server answers.
    w.buf.items[name_at + 17] = '2';
    _ = TypeLookupEndpoints.onRequest(self, &ch);
    TypeLookupEndpoints.onFlush(self);
    try testing.expect(writer.cache.getChange(2) == null);

    // An unknown operation gets no reply.
    w.buf.items[name_at + 17] = '1';
    const op = w.buf.items[call + 4 ..][0..4].*;
    std.mem.writeInt(u32, w.buf.items[call + 4 ..][0..4], 0x1234, .little);
    _ = TypeLookupEndpoints.onRequest(self, &ch);
    TypeLookupEndpoints.onFlush(self);
    try testing.expect(writer.cache.getChange(2) == null);

    // A client that never acknowledges holds only the last `reply_depth`.
    w.buf.items[call + 4 ..][0..4].* = op;
    for (0..reply_depth + 1) |_| {
        _ = TypeLookupEndpoints.onRequest(self, &ch);
        TypeLookupEndpoints.onFlush(self);
    }
    try testing.expectEqual(@as(usize, reply_depth), writer.cache.len());
    try testing.expect(writer.cache.getChange(2) == null);
    try testing.expect(writer.cache.getChange(reply_depth + 2) != null);
}

/// Registers `outer`, which names `inner`, as `name` in `reg`.
fn testRegisterNested(alloc: std.mem.Allocator, reg: *xtypes.Registry, name: []const u8, outer: *const TestBoth, inner: *const TestBoth) !void {
    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = outer.minimal.key, .object = outer.minimal.body },
        .{ .key = inner.minimal.key, .object = inner.minimal.body },
    }, &.{
        .{ .key = outer.complete.key, .object = outer.complete.body },
        .{ .key = inner.complete.key, .object = inner.complete.body },
    });
    defer md.deinit(alloc);
    try reg.register(name, md.type_information, md.type_objects);
}

test "a pair is compared in its encoding version: an appendable member is delimited only in version 2, and each version's answer is kept apart" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    // The local reader's T{x, Inner{a}}; the remote writer's T{x, Inner{a, b}}.
    const inner_a = try testBoth(alloc, "M::Inner", &.{.{ .name = "a", .ref = .{ .primitive = long } }});
    defer inner_a.deinit(alloc);
    const outer_a = try testBoth(alloc, "M::Outer", &.{ .{ .name = "x", .ref = .{ .primitive = long } }, .{ .name = "i", .ref = .{ .nested = &inner_a } } });
    defer outer_a.deinit(alloc);
    const inner_b = try testBoth(alloc, "M::Inner", &.{ .{ .name = "a", .ref = .{ .primitive = long } }, .{ .name = "b", .ref = .{ .primitive = long } } });
    defer inner_b.deinit(alloc);
    const outer_b = try testBoth(alloc, "M::Outer", &.{ .{ .name = "x", .ref = .{ .primitive = long } }, .{ .name = "i", .ref = .{ .nested = &inner_b } } });
    defer outer_b.deinit(alloc);
    try testRegisterNested(alloc, &p.reg_a, "T", &outer_a, &inner_a);
    try testRegisterNested(alloc, &p.reg_b, "T", &outer_b, &inner_b);

    const info = p.reg_b.typeInformation("T").?;
    try testing.expectEqual(@as(?Judgement, null), p.askIn(2, "T", true, info, .{}, true));
    try testing.expectEqual(@as(?Judgement, null), p.askIn(2, "T", true, info, .{}, false));
    try testing.expectEqual(@as(usize, 2), p.a.wants.items.len);
    p.exchange(0);
    _ = p.a.step(0);
    // In XCDR2, Inner{a} reads Inner{a, b}, which a DHEADER delimits; in
    // XCDR1, nothing marks where Inner{a, b} ends.
    try testing.expectEqualSlices(Judgement, &.{ .assignable, .not_assignable }, p.a.judged.items);
    try testing.expectEqual(@as(?Judgement, .assignable), p.askIn(2, "T", true, info, .{}, true));
    try testing.expectEqual(@as(?Judgement, .not_assignable), p.askIn(2, "T", true, info, .{}, false));
    try testing.expectEqual(@as(usize, 0), p.a.wants.items.len);
}

test "a server that answers with complete TypeObjects has minimal ones derived from them" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    const inner = try testBoth(alloc, "M::Inner", &.{ .{ .name = "a", .ref = .{ .primitive = short } }, .{ .name = "b", .ref = .{ .primitive = long } } });
    defer inner.deinit(alloc);
    const outer = try testBoth(alloc, "M::Outer", &.{ .{ .name = "x", .ref = .{ .primitive = long } }, .{ .name = "i", .ref = .{ .nested = &inner } } });
    defer outer.deinit(alloc);
    const types = [_]*const TestBoth{ &outer, &inner };
    // The local T: Outer's first member, under its name.
    const local = try testBoth(alloc, "M::Outer", &.{.{ .name = "x", .ref = .{ .primitive = long } }});
    defer local.deinit(alloc);
    const local_md = try xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = local.minimal.key, .object = local.minimal.body }}, &.{.{ .key = local.complete.key, .object = local.complete.body }});
    defer local_md.deinit(alloc);
    try p.reg_a.register("T", local_md.type_information, local_md.type_objects);

    // Listed: one request, answered with both complete TypeObjects.
    const listed = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = outer.minimal.key, .object = outer.minimal.body },
        .{ .key = inner.minimal.key, .object = inner.minimal.body },
    }, &.{
        .{ .key = outer.complete.key, .object = outer.complete.body },
        .{ .key = inner.complete.key, .object = inner.complete.body },
    });
    defer listed.deinit(alloc);
    p.wantAs("T", true, listed.type_information);
    try serveComplete(&p, alloc, &types, .honest);
    try testing.expectEqual(@as(i64, 2), p.sent_a);
    // Appendable: T{long} reads T{long, Inner}, from the derived TypeObjects,
    // which are those the server's identifiers name.
    try testing.expectEqualSlices(Judgement, &.{.assignable}, p.a.judged.items);
    try testing.expectEqualSlices(u8, outer.minimal.body, p.a.cache.get(outer.minimal.key).?[4..]);
    try testing.expectEqualSlices(u8, inner.minimal.body, p.a.cache.get(inner.minimal.key).?[4..]);

    // Not listed: the complete TypeObject Outer names is asked for next, by
    // its complete identifier.
    TypeLookupEndpoints.onParticipantLost(p.a, .{ .bytes = @splat(2) });
    TypeLookupEndpoints.onParticipantDiscovered(p.a, &testPeer(2, advertised_endpoints));
    try testing.expectEqual(@as(usize, 0), p.a.cache.entries.count());
    const unlisted = try xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = outer.minimal.key, .object = outer.minimal.body }}, &.{.{ .key = outer.complete.key, .object = outer.complete.body }});
    defer unlisted.deinit(alloc);
    p.wantAs("T", true, unlisted.type_information);
    try serveComplete(&p, alloc, &types, .honest);
    try testing.expectEqual(@as(i64, 4), p.sent_a);
    try testing.expectEqualSlices(Judgement, &.{ .assignable, .assignable }, p.a.judged.items);

    // A complete TypeObject said to be of a minimal identifier it doesn't
    // reduce to.
    TypeLookupEndpoints.onParticipantLost(p.a, .{ .bytes = @splat(2) });
    TypeLookupEndpoints.onParticipantDiscovered(p.a, &testPeer(2, advertised_endpoints));
    p.wantAs("T", true, unlisted.type_information);
    try serveComplete(&p, alloc, &types, .lying);
    try testing.expectEqualSlices(Judgement, &.{ .assignable, .assignable, .invalid }, p.a.judged.items);
    try testing.expectEqual(@as(usize, 0), p.a.wants.items.len);
}

/// A struct as its minimal and complete TypeObjects.
const TestBoth = struct {
    minimal: TestStruct,
    complete: TestStruct,

    fn deinit(self: TestBoth, alloc: std.mem.Allocator) void {
        alloc.free(self.minimal.body);
        alloc.free(self.complete.body);
    }
};

const TestNamed = struct {
    name: []const u8,
    ref: union(enum) { primitive: u8, nested: *const TestBoth },
};

/// The appendable struct `type_name` of `members`, as both TypeObjects.
fn testBoth(alloc: std.mem.Allocator, type_name: []const u8, members: []const TestNamed) !TestBoth {
    const minimal = try testObject(alloc, xtypes.wire.EK_MINIMAL, type_name, members);
    errdefer alloc.free(minimal.body);
    return .{ .minimal = minimal, .complete = try testObject(alloc, xtypes.wire.EK_COMPLETE, type_name, members) };
}

fn testObject(alloc: std.mem.Allocator, eq: u8, type_name: []const u8, members: []const TestNamed) !TestStruct {
    const wire = xtypes.wire;
    const complete = eq == wire.EK_COMPLETE;
    var w: wire.Writer = .{};
    defer w.deinit(alloc);
    const string = struct {
        fn write(sw: *wire.Writer, a: std.mem.Allocator, v: []const u8) !void {
            try sw.u32_(a, @intCast(v.len + 1));
            try sw.bytes(a, v);
            try sw.u8_(a, 0);
        }
    }.write;
    const dh = try w.reserve(alloc);
    try w.bytes(alloc, &.{ eq, xtypes.type_object.TK_STRUCTURE });
    try w.u16_(alloc, xtypes.type_object.IS_APPENDABLE);
    const header = try w.reserve(alloc);
    try w.u8_(alloc, xtypes.type_object.TK_NONE);
    if (complete) {
        try w.bytes(alloc, &.{ 0, 0 }); // no annotations
        try string(&w, alloc, type_name);
    }
    w.patch(header);
    const seq = try w.reserve(alloc);
    try w.u32_(alloc, @intCast(members.len));
    for (members, 0..) |m, i| {
        const me = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(i));
        try w.u16_(alloc, 0);
        switch (m.ref) {
            .primitive => |k| try w.u8_(alloc, k),
            .nested => |t| try wire.writeIdentifier(&w, alloc, if (complete) t.complete.key else t.minimal.key),
        }
        if (complete) {
            try string(&w, alloc, m.name);
            try w.bytes(alloc, &.{ 0, 0 }); // no annotations
        } else try w.bytes(alloc, &xtypes.minimize.nameHash(m.name));
        w.patch(me);
    }
    w.patch(seq);
    w.patch(dh);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(w.buf.items, &digest, .{});
    var h: [15]u8 = undefined;
    h[0] = eq;
    h[1..].* = digest[0..14].*;
    return .{ .key = .{ .hash = h }, .body = try alloc.dupe(u8, w.buf.items[4..]) };
}

/// Steps `p.a` and answers its requests, as a server that sends complete
/// TypeObjects for minimal identifiers would, until nothing is asked. A
/// lying one sends the next type's instead, said to be of the one asked.
fn serveComplete(p: *TestPair, alloc: std.mem.Allocator, types: []const *const TestBoth, how: enum { honest, lying }) !void {
    const wire = xtypes.wire;
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        if (rounds > max_rounds) return error.TestTooManyRounds;
        _ = p.a.step(0);
        const c = p.a.requests.writer.?.cache.getChange(p.sent_a) orelse return;
        p.sent_a += 1;
        const req = (try codec.decodeRequest(alloc, c.data)).?;
        defer req.deinit(alloc);
        var w: wire.Writer = .{ .origin = 4 };
        defer w.deinit(alloc);
        try w.bytes(alloc, &.{ 0x00, 0x07, 0x00, 0x00 });
        try w.bytes(alloc, &req.id.writer_guid);
        try w.i32_(alloc, req.id.sequence_high);
        try w.u32_(alloc, req.id.sequence_low);
        try w.u32_(alloc, 0);
        const ret = try w.reserve(alloc);
        try w.u32_(alloc, 0x018252d3); // getTypes
        const result = try w.reserve(alloc);
        try w.i32_(alloc, 0);
        const out = try w.reserve(alloc);
        var objects: std.ArrayList(TestStruct) = .empty;
        defer objects.deinit(alloc);
        var pairs: std.ArrayList([2]TypeKey) = .empty;
        defer pairs.deinit(alloc);
        for (req.type_ids) |k| for (types, 0..) |t, i| {
            if (k.eql(t.minimal.key)) {
                const sent = if (how == .lying) types[(i + 1) % types.len] else t;
                try objects.append(alloc, sent.complete);
                try pairs.append(alloc, .{ sent.complete.key, k });
            } else if (k.eql(t.complete.key)) try objects.append(alloc, t.complete);
        };
        const m = try w.member(alloc, 0x02804ad1); // types
        const seq = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(objects.items.len));
        for (objects.items) |o| {
            try wire.writeIdentifier(&w, alloc, o.key);
            const dh = try w.reserve(alloc);
            try w.bytes(alloc, o.body);
            w.patch(dh);
        }
        w.patch(seq);
        w.patch(m);
        const c2m = try w.member(alloc, 0x0b8e6577); // complete_to_minimal
        const pseq = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(pairs.items.len));
        for (pairs.items) |pair| {
            try wire.writeIdentifier(&w, alloc, pair[0]);
            try wire.writeIdentifier(&w, alloc, pair[1]);
        }
        w.patch(pseq);
        w.patch(c2m);
        w.patch(out);
        w.patch(result);
        w.patch(ret);
        var ch = std.mem.zeroes(history_mod.CacheChange);
        ch.data = w.buf.items;
        ch.writer_guid.prefix = .{ .bytes = @splat(2) };
        _ = TypeLookupEndpoints.onReply(p.a, &ch);
        TypeLookupEndpoints.onFlush(p.a);
    }
}

/// A hash-identified minimal appendable struct TypeObject whose members are
/// primitives of `kinds`: its identifier and its body after the DHEADER.
const TestStruct = struct { key: TypeKey, body: []u8 };

/// A member: a primitive, a type by identifier, or a key string<bound>.
const TestMember = union(enum) { primitive: u8, key: TypeKey, key_string: u8 };

fn testStruct(alloc: std.mem.Allocator, kinds: []const u8) !TestStruct {
    var members: [8]TestMember = undefined;
    for (kinds, 0..) |k, i| members[i] = .{ .primitive = k };
    return testStructOf(alloc, members[0..kinds.len]);
}

fn testStructOf(alloc: std.mem.Allocator, members: []const TestMember) !TestStruct {
    const wire = xtypes.wire;
    var w: wire.Writer = .{};
    defer w.deinit(alloc);
    const dh = try w.reserve(alloc);
    try w.bytes(alloc, &.{ wire.EK_MINIMAL, xtypes.type_object.TK_STRUCTURE, xtypes.type_object.IS_APPENDABLE, 0 });
    const header = try w.reserve(alloc);
    try w.u8_(alloc, xtypes.type_object.TK_NONE);
    w.patch(header);
    const seq = try w.reserve(alloc);
    try w.u32_(alloc, @intCast(members.len));
    for (members, 0..) |m, i| {
        const me = try w.reserve(alloc);
        try w.u32_(alloc, @intCast(i));
        try w.bytes(alloc, &.{ if (m == .key_string) xtypes.type_object.IS_KEY else 0, 0 });
        switch (m) {
            .primitive => |k| try w.u8_(alloc, k),
            .key => |k| try wire.writeIdentifier(&w, alloc, k),
            .key_string => |bound| try w.bytes(alloc, &.{ 0x70, bound }),
        }
        try w.bytes(alloc, &.{ @intCast(i), 7, 7, 7 }); // name hash
        w.patch(me);
    }
    w.patch(seq);
    w.patch(dh);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(w.buf.items, &digest, .{});
    var h: [15]u8 = undefined;
    h[0] = wire.EK_MINIMAL;
    h[1..].* = digest[0..14].*;
    return .{ .key = .{ .hash = h }, .body = try alloc.dupe(u8, w.buf.items[4..]) };
}

/// Registers `name` as the struct of `kinds` in `reg`.
fn testRegister(alloc: std.mem.Allocator, reg: *xtypes.Registry, name: []const u8, kinds: []const u8) !void {
    const t = try testStruct(alloc, kinds);
    defer alloc.free(t.body);
    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = t.key, .object = t.body }}, &.{
        .{ .key = xtypes.metadata.testHash(xtypes.wire.EK_COMPLETE, @intCast(kinds.len)), .object = "complete" },
    });
    defer md.deinit(alloc);
    try reg.register(name, md.type_information, md.type_objects);
}

/// Hands what `writer` holds from sequence number `next.*` on to `to`, as
/// its reader would.
fn relay(writer: *StatefulWriter, next: *i64, to: *TypeLookupEndpoints, on: *const fn (*anyopaque, *const history_mod.CacheChange) history_mod.Delivery) void {
    while (writer.cache.getChange(next.*)) |c| : (next.* += 1) {
        var ch = std.mem.zeroes(history_mod.CacheChange);
        ch.data = c.data;
        ch.writer_guid = c.writer_guid;
        _ = on(to, &ch);
    }
    TypeLookupEndpoints.onFlush(to);
}

const TestPair = struct {
    net: *@import("../transport/mock.zig").MockNetwork,
    mt: *@import("../transport/mock.zig").MockTransport,
    reg_a: xtypes.Registry,
    reg_b: xtypes.Registry,
    a: *TypeLookupEndpoints,
    b: *TypeLookupEndpoints,
    sent_a: i64 = 1,
    sent_b: i64 = 1,
    /// `a`'s callbacks, and how often it told of judged types: `b`'s, and
    /// other participants'.
    told: iface.Callbacks = undefined,
    judged_told: usize = 0,
    others_told: usize = 0,

    fn onTypesJudged(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self: *TestPair = @ptrCast(@alignCast(ctx));
        if (prefix.eql(.{ .bytes = @splat(2) })) self.judged_told += 1 else self.others_told += 1;
    }

    /// `a`, the client, and `b`, the server, have discovered each other.
    fn init(self: *TestPair, alloc: std.mem.Allocator) !void {
        const mock = @import("../transport/mock.zig");
        self.* = .{
            .net = try mock.MockNetwork.init(alloc),
            .mt = undefined,
            .reg_a = xtypes.Registry.init(alloc),
            .reg_b = xtypes.Registry.init(alloc),
            .a = undefined,
            .b = undefined,
        };
        self.mt = try mock.MockTransport.init(alloc, self.net, &.{});
        self.a = try TypeLookupEndpoints.init(alloc, self.mt.transport());
        self.b = try TypeLookupEndpoints.init(alloc, self.mt.transport());
        self.told = .{ .ctx = self, .on_participant_discovered = undefined, .on_participant_lost = undefined, .on_writer_discovered = undefined, .on_writer_lost = undefined, .on_reader_discovered = undefined, .on_reader_lost = undefined, .on_wlp_alive = undefined, .on_types_judged = onTypesJudged };
        const la = testLocal(1, &self.reg_a);
        try self.a.start(&la, &self.told);
        const lb = testLocal(2, &self.reg_b);
        try self.b.start(&lb, null);
        TypeLookupEndpoints.onParticipantDiscovered(self.a, &testPeer(2, advertised_endpoints));
        TypeLookupEndpoints.onParticipantDiscovered(self.b, &testPeer(1, advertised_endpoints));
    }

    fn deinit(self: *TestPair) void {
        self.a.stop();
        self.b.stop();
        self.a.deinit();
        self.b.deinit();
        self.reg_a.deinit();
        self.reg_b.deinit();
        self.mt.deinit();
        self.net.deinit();
    }

    /// `a` asks for the type `b` registered as `name`.
    fn want(self: *TestPair, name: []const u8, is_writer: bool) void {
        self.wantAs(name, is_writer, self.reg_b.typeInformation(name).?);
    }

    /// As `a`'s participant asks, comparing with its own type of `name`.
    fn wantAs(self: *TestPair, name: []const u8, is_writer: bool, type_information: []const u8) void {
        _ = self.ask(name, is_writer, type_information, .{});
    }

    fn ask(self: *TestPair, name: []const u8, is_writer: bool, type_information: []const u8, consistency: iface.TypeConsistency) ?Judgement {
        return self.askOf(2, name, is_writer, type_information, consistency);
    }

    /// As `ask`, for an endpoint of participant `peer`.
    fn askOf(self: *TestPair, peer: u8, name: []const u8, is_writer: bool, type_information: []const u8, consistency: iface.TypeConsistency) ?Judgement {
        return self.askIn(peer, name, is_writer, type_information, consistency, true);
    }

    /// As `askOf`, for a pair in encoding version 2 or not.
    fn askIn(self: *TestPair, peer: u8, name: []const u8, is_writer: bool, type_information: []const u8, consistency: iface.TypeConsistency, encoding_version_2: bool) ?Judgement {
        return self.a.judgement(&.{
            .endpoint = .{ .prefix = .{ .bytes = @splat(peer) }, .entity_id = EntityIds.tl_svc_req_writer },
            .is_writer = is_writer,
            .type_name = name,
            .type_information = type_information,
            .local = self.reg_a.minimalKey(name).?,
            .consistency = consistency,
            .encoding_version_2 = encoding_version_2,
        });
    }

    /// `a` steps; its requests reach `b`, and `b`'s replies `a`.
    fn exchange(self: *TestPair, now_ns: i64) void {
        _ = self.a.step(now_ns);
        relay(self.a.requests.writer.?, &self.sent_a, self.b, TypeLookupEndpoints.onRequest);
        relay(self.b.replies.writer.?, &self.sent_b, self.a, TypeLookupEndpoints.onReply);
    }
};

const long: u8 = 0x04;
const short: u8 = 0x03;

test "a client fetches a peer's type and compares it with the local one" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    try testRegister(alloc, &p.reg_a, "U", &.{long});
    try testRegister(alloc, &p.reg_b, "U", &.{short});

    p.want("T", true);
    p.want("T", true); // once per remote type, local type and direction
    p.want("U", false);
    try testing.expectEqual(@as(usize, 2), p.a.wants.items.len);
    p.exchange(0);
    try testing.expectEqual(@as(usize, 0), p.a.pending.items.len);
    try testing.expectEqual(@as(usize, 2), p.a.cache.entries.count());
    _ = p.a.step(0);
    // T{long} reads T{long, long}; U{short} doesn't read U{long}.
    try testing.expectEqualSlices(Judgement, &.{ .assignable, .not_assignable }, p.a.judged.items);
    try testing.expectEqual(@as(usize, 0), p.a.wants.items.len);

    // Each direction: a reader's key string bound holds the writer's. The
    // local K reads the remote K, which can't read the local one.
    const k10 = try testStructOf(alloc, &.{.{ .key_string = 10 }});
    defer alloc.free(k10.body);
    const k20 = try testStructOf(alloc, &.{.{ .key_string = 20 }});
    defer alloc.free(k20.body);
    const complete = [_]xtypes.metadata.TestMetadata.Type{.{ .key = xtypes.metadata.testHash(xtypes.wire.EK_COMPLETE, 9), .object = "c" }};
    const md10 = try xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = k10.key, .object = k10.body }}, &complete);
    defer md10.deinit(alloc);
    const md20 = try xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = k20.key, .object = k20.body }}, &complete);
    defer md20.deinit(alloc);
    try p.reg_a.register("K", md20.type_information, md20.type_objects);
    try p.reg_b.register("K", md10.type_information, md10.type_objects);
    p.want("K", true);
    p.want("K", false);
    p.exchange(0);
    _ = p.a.step(0);
    try testing.expectEqualSlices(Judgement, &.{ .assignable, .not_assignable, .assignable, .not_assignable }, p.a.judged.items);
    p.a.judged.clearRetainingCapacity();

    // Each step that judged told the participant once.
    try testing.expectEqual(@as(usize, 2), p.judged_told);
    // Answers are kept: asked again, nothing is fetched.
    try testing.expectEqual(@as(?Judgement, .assignable), p.ask("T", true, p.reg_b.typeInformation("T").?, .{}));
    try testing.expectEqual(@as(?Judgement, .not_assignable), p.ask("U", false, p.reg_b.typeInformation("U").?, .{}));
    try testing.expectEqual(@as(usize, 0), p.a.wants.items.len);
    // Under another policy, a pair is compared again: the local K's string
    // bound holds the remote's without ignoring bounds, too.
    try testing.expectEqual(@as(?Judgement, null), p.ask("K", true, p.reg_b.typeInformation("K").?, .{ .ignore_string_bounds = false }));
    p.exchange(0);
    _ = p.a.step(0);
    try testing.expectEqualSlices(Judgement, &.{.assignable}, p.a.judged.items);

    // Lost, the peer's types and answers go.
    TypeLookupEndpoints.onParticipantLost(p.a, .{ .bytes = @splat(2) });
    try testing.expectEqual(@as(usize, 0), p.a.cache.entries.count());
    try testing.expectEqual(@as(usize, 0), p.a.decided.items.len);
}

/// The `n`th of distinct policies: each is a comparison of its own.
fn testPolicy(n: usize) iface.TypeConsistency {
    return .{
        .ignore_sequence_bounds = n & 1 != 0,
        .ignore_string_bounds = n & 2 != 0,
        .ignore_member_names = n & 4 != 0,
        .prevent_type_widening = n & 8 != 0,
        .force_type_validation = n & 16 != 0,
    };
}

test "few of one participant's types wait at once, and one refused for want of room is asked for again once there is some" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    const info = p.reg_b.typeInformation("T").?;

    // Participant 3, which never answers, can't take every place.
    for (0..max_wants_per_peer + 1) |n| try testing.expectEqual(@as(?Judgement, null), p.askOf(3, "T", true, info, testPolicy(n)));
    try testing.expectEqual(@as(usize, max_wants_per_peer), p.a.wants.items.len);
    p.want("T", true);
    try testing.expectEqual(@as(usize, max_wants_per_peer + 1), p.a.wants.items.len);

    // The others take the rest; `b`'s next type waits for room.
    var peer: u8 = 4;
    while (p.a.wants.items.len < max_wants) : (peer += 1) {
        for (0..max_wants_per_peer) |n| _ = p.askOf(peer, "T", true, info, testPolicy(n));
    }
    try testing.expectEqual(@as(?Judgement, null), p.ask("T", true, info, testPolicy(1)));
    try testing.expectEqual(@as(usize, max_wants), p.a.wants.items.len);

    // Theirs leave, unresolved: they serve none. `b` is told, as if judged,
    // before its first type is, so that its next is asked for again.
    p.exchange(0);
    try testing.expectEqual(@as(usize, 1), p.a.wants.items.len);
    try testing.expectEqual(@as(usize, 1), p.judged_told);
    try testing.expectEqual(@as(usize, 0), p.a.refused.items.len);
    try testing.expectEqual(@as(?Judgement, null), p.ask("T", true, info, testPolicy(1)));
    try testing.expectEqual(@as(usize, 2), p.a.wants.items.len);
}

test "a request without a reply is sent again, with backoff, while its peer remains" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    p.want("T", true);

    const writer = p.a.requests.writer.?;
    var now: i64 = 0;
    try testing.expectEqual(@as(?i64, first_retry_ns), p.a.step(now));
    try testing.expect(writer.cache.getChange(1) != null);
    // Not yet due.
    _ = p.a.step(first_retry_ns - 1);
    try testing.expect(writer.cache.getChange(2) == null);
    // Resent after 1, 2, 4, 8 and 16 s, then every 16 s.
    var sent: i64 = 1;
    var gaps: [8]i64 = undefined;
    var last: i64 = 0;
    while (sent <= gaps.len) {
        const due = p.a.step(now).?;
        if (writer.cache.getChange(sent + 1) != null) {
            gaps[@intCast(sent - 1)] = now - last;
            last = now;
            sent += 1;
        }
        now = due;
    }
    const s = std.time.ns_per_s;
    try testing.expectEqualSlices(i64, &.{ 1 * s, 2 * s, 4 * s, 8 * s, 16 * s, 16 * s, 16 * s, 16 * s }, &gaps);
    try testing.expectEqual(@as(usize, 1), p.a.wants.items.len);
    try testing.expectEqual(@as(usize, 1), p.a.pending.items.len);
    try testing.expectEqual(@as(usize, 0), p.a.judged.items.len);

    // A request still pending is dropped with its peer.
    TypeLookupEndpoints.onParticipantLost(p.a, .{ .bytes = @splat(2) });
    try testing.expectEqual(@as(usize, 0), p.a.wants.items.len);
    try testing.expectEqual(@as(usize, 0), p.a.pending.items.len);

    // A peer that serves no types is never asked: its types are unresolved.
    TypeLookupEndpoints.onParticipantDiscovered(p.a, &testPeer(2, 0));
    p.want("T", true);
    try testing.expectEqual(@as(?i64, null), p.a.step(now));
    try testing.expectEqual(@as(usize, 0), p.a.wants.items.len);
    try testing.expect(writer.cache.getChange(sent + 1) == null);
    try testing.expectEqualSlices(Judgement, &.{.unresolved}, p.a.judged.items);
    try testing.expectEqual(@as(?Judgement, .unresolved), p.ask("T", true, p.reg_b.typeInformation("T").?, .{}));
}

test "an unresolved comparison can run when the peer starts serving types" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    const peer = testPeer(2, advertised_endpoints);
    p.a.unmatchWithdrawn(peer.guid.prefix, server_endpoints);
    // The same question about a different peer stays unresolved.
    const info = p.reg_b.typeInformation("T").?;
    try testing.expectEqual(null, p.askOf(3, "T", true, info, .{}));
    p.want("T", true);
    _ = p.a.step(0);
    try testing.expectEqualSlices(Judgement, &.{ .unresolved, .unresolved }, p.a.judged.items);
    TypeLookupEndpoints.onParticipantDiscovered(p.a, &peer);
    try testing.expectEqual(@as(?Judgement, .unresolved), p.askOf(3, "T", true, info, .{}));
    p.want("T", true);
    p.exchange(0);
    _ = p.a.step(0);
    try testing.expectEqualSlices(Judgement, &.{ .unresolved, .unresolved, .assignable }, p.a.judged.items);
}

test "a peer withdrawing only its client still answers an in-flight type request" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    p.want("T", true);
    _ = p.a.step(0);
    relay(p.a.requests.writer.?, &p.sent_a, p.b, TypeLookupEndpoints.onRequest);
    const peer = testPeer(2, server_endpoints);
    p.a.unmatchWithdrawn(peer.guid.prefix, advertised_endpoints & ~server_endpoints);
    TypeLookupEndpoints.onParticipantDiscovered(p.a, &peer);
    try testing.expectEqual(0, p.a.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(0, p.a.replies.writer.?.reader_proxies.items.len);
    try testing.expectEqual(1, p.a.pending.items.len);
    relay(p.b.replies.writer.?, &p.sent_b, p.a, TypeLookupEndpoints.onReply);
    _ = p.a.step(0);
    try testing.expectEqualSlices(Judgement, &.{.assignable}, p.a.judged.items);
}

test "a request sent again is the same request, so a late reply to it still answers it" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    p.want("T", true);
    _ = p.a.step(0);
    // The server answers the first attempt, but the reply is late.
    relay(p.a.requests.writer.?, &p.sent_a, p.b, TypeLookupEndpoints.onRequest);
    _ = p.a.step(first_retry_ns);
    const writer = p.a.requests.writer.?;
    const first = (try codec.decodeRequest(alloc, writer.cache.getChange(1).?.data)).?;
    defer first.deinit(alloc);
    const again = (try codec.decodeRequest(alloc, writer.cache.getChange(2).?.data)).?;
    defer again.deinit(alloc);
    try testing.expectEqual(first.id, again.id);
    relay(p.b.replies.writer.?, &p.sent_b, p.a, TypeLookupEndpoints.onReply);
    try testing.expectEqual(@as(usize, 0), p.a.pending.items.len);
    _ = p.a.step(first_retry_ns);
    try testing.expectEqualSlices(Judgement, &.{.assignable}, p.a.judged.items);
}

test "replies that aren't this client's, or whose types don't match, are dropped" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    try testRegister(alloc, &p.reg_a, "T", &.{long});
    try testRegister(alloc, &p.reg_b, "T", &.{ long, long });
    p.want("T", true);
    _ = p.a.step(0);
    relay(p.a.requests.writer.?, &p.sent_a, p.b, TypeLookupEndpoints.onRequest);
    const reply = p.b.replies.writer.?.cache.getChange(1).?.data;

    // Another client's, an unknown request's, and this one's from another
    // participant than the one asked.
    const other = try alloc.dupe(u8, reply);
    defer alloc.free(other);
    other[4] ^= 1;
    var ch = std.mem.zeroes(history_mod.CacheChange);
    ch.data = other;
    ch.writer_guid.prefix = .{ .bytes = @splat(2) };
    _ = TypeLookupEndpoints.onReply(p.a, &ch);
    @memcpy(other, reply);
    other[4 + 20] ^= 1;
    _ = TypeLookupEndpoints.onReply(p.a, &ch);
    var elsewhere = ch;
    elsewhere.data = reply;
    elsewhere.writer_guid.prefix = .{ .bytes = @splat(3) };
    _ = TypeLookupEndpoints.onReply(p.a, &elsewhere);
    TypeLookupEndpoints.onFlush(p.a);
    try testing.expectEqual(@as(usize, 1), p.a.pending.items.len);
    try testing.expectEqual(@as(usize, 0), p.a.cache.entries.count());

    // A TypeObject altered on the way: dropped, and asked for again, up to
    // `max_rounds` times.
    @memcpy(other, reply);
    other[std.mem.indexOf(u8, other, &.{ 1, 7, 7, 7 }).? + 1] ^= 1; // a name hash

    var rounds: usize = 0;
    while (p.a.wants.items.len != 0) : (rounds += 1) {
        if (rounds > max_rounds) return error.TestExpectedGivenUp;
        _ = TypeLookupEndpoints.onReply(p.a, &ch);
        TypeLookupEndpoints.onFlush(p.a);
        try testing.expectEqual(@as(usize, 0), p.a.cache.entries.count());
        // Each round's request has the next sequence number.
        other[4 + 20] +%= 1;
        _ = p.a.step(0);
    }
    try testing.expectEqual(@as(usize, max_rounds), rounds);
    // Given up, the type is unresolved.
    try testing.expectEqualSlices(Judgement, &.{.unresolved}, p.a.judged.items);
}

test "a type's dependencies are fetched, whether its TypeInformation lists them or not" {
    const alloc = testing.allocator;
    var p: TestPair = undefined;
    try p.init(alloc);
    defer p.deinit();
    // Not the local type, which the client wouldn't ask for.
    const inner = try testStruct(alloc, &.{ short, long });
    defer alloc.free(inner.body);
    const outer = try testStructOf(alloc, &.{ .{ .primitive = long }, .{ .key = inner.key } });
    defer alloc.free(outer.body);
    const complete = [_]xtypes.metadata.TestMetadata.Type{.{ .key = xtypes.metadata.testHash(xtypes.wire.EK_COMPLETE, 9), .object = "c" }};
    const md = try xtypes.metadata.TestMetadata.build(alloc, &.{
        .{ .key = outer.key, .object = outer.body },
        .{ .key = inner.key, .object = inner.body },
    }, &complete);
    defer md.deinit(alloc);
    try p.reg_b.register("T", md.type_information, md.type_objects);
    try testRegister(alloc, &p.reg_a, "T", &.{long});

    // Listed: one request for both.
    p.want("T", true);
    p.exchange(0);
    try testing.expectEqual(@as(i64, 2), p.sent_a);
    try testing.expectEqual(@as(usize, 2), p.a.cache.entries.count());
    _ = p.a.step(0);
    // Appendable: T{long} reads T{long, S}.
    try testing.expectEqualSlices(Judgement, &.{.assignable}, p.a.judged.items);

    // Not listed: found in the type's TypeObject, and asked for next.
    TypeLookupEndpoints.onParticipantLost(p.a, .{ .bytes = @splat(2) });
    TypeLookupEndpoints.onParticipantDiscovered(p.a, &testPeer(2, advertised_endpoints));
    const unlisted = try xtypes.metadata.TestMetadata.build(alloc, &.{.{ .key = outer.key, .object = outer.body }}, &complete);
    defer unlisted.deinit(alloc);
    p.wantAs("T", true, unlisted.type_information);
    p.exchange(0);
    try testing.expectEqual(@as(usize, 1), p.a.cache.entries.count());
    p.exchange(0);
    try testing.expectEqual(@as(usize, 2), p.a.cache.entries.count());
    _ = p.a.step(0);
    try testing.expectEqualSlices(Judgement, &.{ .assignable, .assignable }, p.a.judged.items);
}
