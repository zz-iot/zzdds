//! TypeLookup service — the server side (DDS-XTypes 1.3 §7.6.3.3).
//!
//! A peer that receives this participant's PID_TYPE_INFORMATION and lacks
//! the TypeObjects asks for them: it writes a `TypeLookup_Request` to the
//! TypeLookup request reader, and reads the `TypeLookup_Reply` from the
//! reply writer. zzdds has no client yet, so it has only these two
//! endpoints, and advertises only them (`advertised_endpoints`).
//!
//! Requests are answered from the participant's type metadata registry.
//! The reply writer is reliable and volatile. It keeps a reply until every
//! matched reply reader has acknowledged it, and at most the last
//! `reply_depth`: a peer that never acknowledges can hold only that many,
//! and a client whose reply was dropped first is sent a GAP for it, and asks
//! again. Each reply goes to
//! every matched reply reader; a client keeps those whose related request
//! is its own (1.3 §7.6.3.3.4).
//!
//! Builtin-endpoint matching and dispatch reuse BuiltinPair; the endpoints
//! receive through SEDP's metatraffic listener, after SEDP and WLP.

const std = @import("std");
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
const codec = xtypes.type_lookup;

/// The bits a participant serving type lookups adds to its
/// BuiltinEndpointSet: the request reader and the reply writer.
pub const advertised_endpoints: u32 =
    BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_READER |
    BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_WRITER;

/// The most replies the reply writer keeps unacknowledged.
pub const reply_depth = 64;

pub const TypeLookupEndpoints = struct {
    alloc: std.mem.Allocator,
    transport: Transport,
    /// Our request reader, matched to peers' request writers.
    requests: BuiltinPair = .{
        .writer_entity_id = EntityIds.tl_svc_req_writer,
        .reader_entity_id = EntityIds.tl_svc_req_reader,
        .remote_writer_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_WRITER,
        .remote_reader_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REQUEST_DATA_READER,
        .reliable = true,
    },
    /// Our reply writer, matched to peers' reply readers.
    replies: BuiltinPair = .{
        .writer_entity_id = EntityIds.tl_svc_reply_writer,
        .reader_entity_id = EntityIds.tl_svc_reply_reader,
        .remote_writer_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_WRITER,
        .remote_reader_bit = BuiltinEndpointSet.BUILTIN_ENDPOINT_TYPE_LOOKUP_REPLY_DATA_READER,
        .reliable = true,
    },
    /// The participant's, from `start`; null serves nothing.
    registry: ?*xtypes.Registry = null,
    /// The participant's, from `start`: requests naming another are ignored.
    local_prefix: GuidPrefix = .{ .bytes = @splat(0) },
    tracer: trace.Tracer = trace.Tracer.noop(),
    runtime: ?*runtime_mod.Runtime = null,
    /// Requests the reader received under its lock, answered from its
    /// on_flush: answering writes to the reply writer.
    deferred: DrainQueue([]u8) = .{},

    const Self = @This();

    pub fn init(alloc: std.mem.Allocator, transport: Transport) !*Self {
        const self = try alloc.create(Self);
        self.* = .{ .alloc = alloc, .transport = transport };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.requests.deinit();
        self.replies.deinit();
        self.deferred.deinit(self.alloc, self);
        self.alloc.destroy(self);
    }

    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
    }

    /// Runs the reply writer's heartbeat on `rt`. Call once, before `start`.
    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime) void {
        self.runtime = rt;
    }

    pub fn start(self: *Self, local: *const iface.ParticipantAnnouncement) !void {
        self.registry = local.type_metadata;
        const prefix = local.guid.prefix;
        self.local_prefix = prefix;
        self.replies.writer = try StatefulWriter.init(
            self.alloc,
            Guid{ .prefix = prefix, .entity_id = EntityIds.tl_svc_reply_writer },
            self.transport,
            .keep_last,
            reply_depth,
            EntityIds.tl_svc_reply_reader,
            writer_sm_mod.DEFAULT_FRAG_SIZE,
            false, // VOLATILE: a reply is for the requests already made
        );
        // No replay: a reply is dropped once acknowledged.
        self.replies.writer.?.drop_acked = true;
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
    }

    pub fn stop(self: *Self) void {
        self.replies.stop();
    }

    /// From SPDP, through combined.zig's DiscoveredFanout.
    pub fn onParticipantDiscovered(ctx: *anyopaque, data: *const iface.ParticipantData) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const uc = iface.filterReachableLocators(self.alloc, data.metatraffic_unicast_locators, self.transport, "type lookup metatraffic unicast", self);
        defer self.alloc.free(uc);
        const mc = iface.filterReachableLocators(self.alloc, data.metatraffic_multicast_locators, self.transport, "type lookup metatraffic multicast", self);
        defer self.alloc.free(mc);
        self.requests.matchRemote(self.alloc, data, uc, mc);
        self.replies.matchRemote(self.alloc, data, uc, mc);
    }

    pub fn onParticipantLost(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.requests.unmatchRemote(prefix);
        self.replies.unmatchRemote(prefix);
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

    /// Under the request reader's lock: queue a copy for onFlush.
    fn onRequest(ctx: *anyopaque, change: *const history_mod.CacheChange) history_mod.Delivery {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const copy = self.alloc.dupe(u8, change.data) catch {
            log.xtypes.warn("type lookup: out of memory queueing a request; dropped", .{});
            return .dropped;
        };
        self.deferred.push(self.alloc, copy) catch {
            self.alloc.free(copy);
            log.xtypes.warn("type lookup: out of memory queueing a request; dropped", .{});
            return .dropped;
        };
        return .kept;
    }

    fn onFlush(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deferred.drain(self.alloc, self);
    }

    /// DrainQueue context: answer one request, with no lock held.
    pub fn process(self: *Self, payload: []u8) void {
        defer self.alloc.free(payload);
        self.answer(payload) catch |err| log.xtypes.debug("type lookup: request not answered: {s}", .{@errorName(err)});
    }

    /// DrainQueue context: a request never answered.
    pub fn discard(self: *Self, payload: []u8) void {
        self.alloc.free(payload);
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

test "type lookup endpoints match a peer's request writer and reply reader only" {
    const alloc = testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try TypeLookupEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const local = testLocal(1, null);
    try self.start(&local);
    defer self.stop();

    var peer = testPeer(2, 0x0000F000);
    TypeLookupEndpoints.onParticipantDiscovered(self, &peer);
    try testing.expectEqual(@as(usize, 1), self.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 1), self.replies.writer.?.reader_proxies.items.len);
    TypeLookupEndpoints.onParticipantLost(self, peer.guid.prefix);
    try testing.expectEqual(@as(usize, 0), self.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 0), self.replies.writer.?.reader_proxies.items.len);

    // A peer with only a TypeLookup server matches nothing here.
    peer = testPeer(2, advertised_endpoints);
    TypeLookupEndpoints.onParticipantDiscovered(self, &peer);
    try testing.expectEqual(@as(usize, 0), self.requests.reader.?.writer_proxies.items.len);
    try testing.expectEqual(@as(usize, 0), self.replies.writer.?.reader_proxies.items.len);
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
    try self.start(&local);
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
