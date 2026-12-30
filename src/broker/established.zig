//! The reliable CONTROL and STATE streams of an admitted broker session
//! (wire.md "RTPS endpoint identities and directions"; protocol.md
//! "Establishment ordering"). Per class, each side has a writer to the
//! peer's reader and a reader of the peer's writer, with the GUIDs REGISTER
//! and ACCEPT exchanged. They are the reliable RTPS state machines the
//! built-in endpoints use, sending only on the session's channel, to the
//! address admission observed: never to an advertised locator.
//!
//! The owner feeds `onMessage` what arrives on that channel from the peer,
//! from one context at a time, and gets each frame the peer's writers
//! deliver in order through `Config.on_frame`, after the reader's lock is
//! released. UDP writers can share a periodic heartbeat timer.

const std = @import("std");
const wire = @import("wire.zig");
const schema = wire.schema;
const tr = @import("../transport/interface.zig");
const runtime_mod = @import("../runtime/core.zig");
const guid_mod = @import("../rtps/guid.zig");
const header_mod = @import("../rtps/message/header.zig");
const parser = @import("../rtps/message/parser.zig");
const sub = @import("../rtps/message/submessage.zig");
const history_mod = @import("../rtps/history.zig");
const time_mod = @import("../util/time.zig");
const writer_sm = @import("../rtps/writer_sm.zig");
const reader_sm = @import("../rtps/reader_sm.zig");

const Transport = tr.Transport;
const Locator = tr.Locator;
const Channel = tr.Channel;
const Runtime = runtime_mod.Runtime;
const Guid = guid_mod.Guid;
const GuidPrefix = guid_mod.GuidPrefix;
const EntityId = guid_mod.EntityId;
const EntityIds = guid_mod.EntityIds;
const StatefulWriter = writer_sm.StatefulWriter;
const StatefulReader = reader_sm.StatefulReader;
const CacheChange = history_mod.CacheChange;

pub const Class = enum(u1) {
    control = 0,
    state = 1,

    fn code(self: Class) u16 {
        return switch (self) {
            .control => schema.CHANNEL_CONTROL,
            .state => schema.CHANNEL_STATE,
        };
    }
};

/// What one message adds around a frame, or one fragment of it: RTPS
/// header, INFO_DST, INFO_TS and the DATA_FRAG header, which is larger
/// than DATA's. A fragment size of a path budget less this keeps every
/// message the writers send within the budget.
pub const message_overhead = 20 + 16 + 12 + 36;

pub const FrameHandler = struct {
    ctx: *anyopaque,
    /// A frame the peer's `class` writer sent, through `wire.preflight`,
    /// valid for the call.
    run: *const fn (ctx: *anyopaque, class: Class, frame: wire.Frame) void,
};

pub const Config = struct {
    /// This side's pairs and the peer's, CONTROL then STATE, as admission
    /// checked them.
    local: [2]schema.ControlEndpointPair,
    remote: [2]schema.ControlEndpointPair,
    channel: Channel,
    /// The peer's address on `channel`: the broker's, or the source the
    /// broker observed.
    peer: Locator,
    /// The largest frame delivered, as this side's receive limits gave it;
    /// a larger one is not reassembled.
    max_receive_frame_bytes: u32,
    /// The largest frame sent, as the peer's receive limits gave it.
    max_send_frame_bytes: u32,
    /// Frames larger than this go as fragments.
    fragment_size: u16,
    /// Frames each writer keeps until the peer acknowledges them.
    max_unacknowledged: u32 = 64,
    /// Frames each class queues past `max_unacknowledged`, sent in order as
    /// the peer's acknowledgements make room; `send` past both fails.
    max_queued: u32 = 0,
    on_frame: FrameHandler,
};

pub const SendError = error{ NotStarted, FrameTooLarge, OutOfResources, Closed, OutOfMemory };

pub const Streams = struct {
    alloc: std.mem.Allocator,
    config: Config,
    output: Output,
    local_prefix: GuidPrefix,
    remote_prefix: GuidPrefix,
    writers: [2]*StatefulWriter,
    readers: [2]*StatefulReader,
    sinks: [2]Sink,
    /// Frames delivered under a reader's lock, handed over after it.
    delivered: std.ArrayListUnmanaged(Delivered) = .empty,
    /// Per class, whether `startOutput` matched the writer.
    matched: [2]bool = .{ false, false },
    /// Per class, frames past the writer's room, owned, oldest first.
    queued: [2]std.ArrayListUnmanaged([]u8) = .{ .empty, .empty },

    const Delivered = struct { class: Class, bytes: []u8 };

    /// One reader's delivery callback context.
    const Sink = struct {
        streams: *Streams,
        class: Class,
    };

    /// Creates both pairs and matches them with the peer's. Writers'
    /// heartbeats run on `rt`.
    pub fn create(alloc: std.mem.Allocator, transport: Transport, rt: *Runtime, config: Config) !*Streams {
        const self = try alloc.create(Streams);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .config = config,
            .output = .{ .inner = transport, .channel = config.channel, .peer = config.peer },
            .local_prefix = .{ .bytes = config.local[0].writer_guid[0..12].* },
            .remote_prefix = .{ .bytes = config.remote[0].writer_guid[0..12].* },
            .writers = undefined,
            .readers = undefined,
            .sinks = undefined,
        };
        var made: usize = 0;
        errdefer for (0..made) |k| {
            self.writers[k].deinit();
            self.readers[k].deinit();
        };
        for (0..2) |k| {
            const class: Class = @fromBackingInt(@intCast(k));
            std.debug.assert(config.local[k].channel_class == class.code());
            std.debug.assert(config.remote[k].channel_class == class.code());
            self.sinks[k] = .{ .streams = self, .class = class };
            const w = try self.makeWriter(rt, k);
            errdefer w.deinit();
            const r = try self.makeReader(k);
            self.writers[k] = w;
            self.readers[k] = r;
            made += 1;
        }
        // Both writers are matched by startOutput and remain matched until
        // teardown. CONTROL owns the timer, so nothing fires before admission.
        // Allow for an RTPS header, INFO_DST and two GAP + HEARTBEAT pairs.
        const pair_size = 20 + 16 + 2 * (32 + 32);
        if ((config.peer == .udp_v4 or config.peer == .udp_v6) and
            @as(usize, config.fragment_size) + message_overhead >= pair_size and
            (transport.maxMessage(&config.peer) orelse pair_size) >= pair_size)
        {
            self.writers[0].pairHeartbeats(self.writers[1]);
        }
        return self;
    }

    fn makeWriter(self: *Streams, rt: *Runtime, k: usize) !*StatefulWriter {
        const peer_reader = guidOf(self.config.remote[k].reader_guid);
        const w = try StatefulWriter.init(
            self.alloc,
            guidOf(self.config.local[k].writer_guid),
            self.output.transport(),
            .keep_all,
            0,
            peer_reader.entity_id,
            self.config.fragment_size,
            false,
        );
        errdefer w.deinit();
        // What the peer acknowledged takes no room.
        w.drop_acked = true;
        // Lease challenges and freshness queries are frames. An idle stream
        // needs no positive ACK after handshake and cumulative acknowledgment.
        w.final_when_idle = true;
        w.setWriteLimits(.{ .max_samples = self.config.max_unacknowledged });
        w.attachRuntime(rt);
        return w;
    }

    /// Matches the writers with the peer's readers: from now on they send,
    /// heartbeat and repair. Until then this side sends only what its
    /// readers answer. A broker starts once the client confirmed ACCEPT
    /// (protocol.md "Establishment ordering"); a client at once.
    pub fn startOutput(self: *Streams) error{OutOfMemory}!void {
        for (self.writers, &self.matched, 0..) |w, *matched, k| {
            if (matched.*) continue;
            var proxy = try writer_sm.ReaderProxy.init(self.alloc, self.peerReader(k), &.{self.config.peer}, &.{}, false, true);
            // A proxy the writer could not add is still the caller's.
            w.addMatchedReader(proxy) catch |e| {
                proxy.deinit(self.alloc);
                return e;
            };
            matched.* = true;
        }
    }

    fn makeReader(self: *Streams, k: usize) !*StatefulReader {
        const r = try StatefulReader.init(self.alloc, guidOf(self.config.local[k].reader_guid), self.output.transport(), true);
        errdefer r.deinit();
        r.setReassemblyLimits(.{ .max_samples = 2, .max_bytes = self.config.max_receive_frame_bytes });
        // Frames behind a missing one: the peer has at most this many
        // unacknowledged; past either limit they wait for repair.
        r.setPendingLimits(.{ .max_samples = self.config.max_unacknowledged, .max_bytes = self.config.max_receive_frame_bytes });
        r.setCallback(.{ .ctx = &self.sinks[k], .on_data = onData, .on_flush = onFlush });
        var proxy = try reader_sm.WriterProxy.init(self.alloc, guidOf(self.config.remote[k].writer_guid), &.{self.config.peer}, &.{}, true);
        r.addMatchedWriter(proxy) catch |e| {
            proxy.deinit(self.alloc);
            return e;
        };
        return r;
    }

    /// Stops the writers' timers and frees everything. Not from inside
    /// `on_frame`.
    pub fn destroy(self: *Streams) void {
        // CONTROL drains the common timer before freeing STATE.
        self.writers[0].deinit();
        self.writers[1].deinit();
        for (self.readers) |r| r.deinit();
        self.dropDelivered();
        self.delivered.deinit(self.alloc);
        for (&self.queued) |*q| {
            for (q.items) |f| self.alloc.free(f);
            q.deinit(self.alloc);
        }
        self.alloc.destroy(self);
    }

    /// Queues `frame` on `class`'s writer, which sends it and repairs it
    /// until the peer acknowledges it, once output has started. Past
    /// `max_unacknowledged` unacknowledged frames, it waits, copied, behind
    /// those already waiting; out of resources past `max_queued` of them.
    pub fn send(self: *Streams, class: Class, frame: []const u8) SendError!void {
        const k = @backingInt(class);
        if (!self.matched[k]) return error.NotStarted;
        if (frame.len > self.config.max_send_frame_bytes) return error.FrameTooLarge;
        const q = &self.queued[k];
        if (q.items.len == 0) {
            if (self.write(class, frame)) |_| return else |e| if (e != error.OutOfResources) return e;
        }
        if (q.items.len >= self.config.max_queued) return error.OutOfResources;
        try q.ensureUnusedCapacity(self.alloc, 1);
        q.appendAssumeCapacity(try self.alloc.dupe(u8, frame));
    }

    /// Sends what waits, in order, while the writers take it.
    fn sendQueued(self: *Streams) void {
        for (&self.queued, 0..) |*q, k| {
            var sent: usize = 0;
            while (sent < q.items.len) : (sent += 1) {
                // Kept, whatever stopped it, for the next acknowledgement:
                // the owner already counts it sent.
                self.write(@fromBackingInt(@intCast(k)), q.items[sent]) catch break;
            }
            for (q.items[0..sent]) |f| self.alloc.free(f);
            q.replaceRangeAssumeCapacity(0, sent, &.{});
        }
    }

    fn write(self: *Streams, class: Class, frame: []const u8) SendError!void {
        const w = self.writers[@backingInt(class)];
        var adm: writer_sm.WriteAdmission = .{ .instance = history_mod.INSTANCE_HANDLE_NIL };
        w.admitWrite(&adm, false, null) catch |e| return switch (e) {
            error.Timeout => unreachable,
            else => |other| other,
        };
        _ = w.writeAdmitted(&adm, .alive, time_mod.RtpsTimestamp.now(), @splat(0), .{ .copy = frame }) catch |e| return switch (e) {
            error.Closed => error.Closed,
            else => error.OutOfMemory,
        };
    }

    /// A message from the peer on the session's channel. Submessages for
    /// these endpoints, from the peer's prefix and addressed to this side,
    /// go to their state machines; the rest are ignored.
    pub fn onMessage(self: *Streams, data: []const u8) void {
        var it = parser.MessageIterator.init(data) catch return;
        // What reached the readers before a malformed submessage is still
        // handed over, after what waited for the acknowledgements in it.
        defer self.handOver();
        defer self.sendQueued();
        var sender = it.header.guid_prefix;
        var vendor = it.header.vendor_id;
        var addressed = true;
        var timestamp: time_mod.RtpsTimestamp = .{ .seconds = 0, .fraction = 0 };
        var params: [8]sub.InlineQosParam = undefined;
        while (it.next(&params) catch return) |sm| {
            switch (sm) {
                .info_dst => |d| addressed = d.guid_prefix.eql(GuidPrefix.unknown) or d.guid_prefix.eql(self.local_prefix),
                .info_src => |s| {
                    sender = s.guid_prefix;
                    vendor = .{ .bytes = s.vendor_id };
                },
                .info_ts => |t| timestamp = t.timestamp orelse .{ .seconds = 0, .fraction = 0 },
                else => if (addressed and sender.eql(self.remote_prefix) and vendor.eql(header_mod.VENDOR_ID)) self.route(sm, timestamp),
            }
        }
    }

    fn route(self: *Streams, sm: sub.SubMessage, timestamp: time_mod.RtpsTimestamp) void {
        switch (sm) {
            .data => |d| {
                const k = self.fromPeerWriter(d.writer_entity_id, d.reader_entity_id) orelse return;
                if (!d.hasData() or d.isKey()) return;
                const change: CacheChange = .{
                    .kind = .alive,
                    .writer_guid = self.peerWriter(k),
                    .sequence_number = d.writer_sn,
                    .source_timestamp = timestamp,
                    .instance_handle = history_mod.INSTANCE_HANDLE_NIL,
                    .key_hash = @splat(0),
                    .data = @constCast(d.serialized_payload),
                };
                self.readers[k].handleData(change.writer_guid, change) catch {};
            },
            .data_frag => |df| {
                const k = self.fromPeerWriter(df.writer_entity_id, df.reader_entity_id) orelse return;
                self.readers[k].handleDataFrag(self.peerWriter(k), timestamp, df) catch {};
            },
            .heartbeat => |hb| {
                const k = self.fromPeerWriter(hb.writer_entity_id, hb.reader_entity_id) orelse return;
                self.readers[k].handleHeartbeat(self.peerWriter(k), hb.reader_entity_id, hb.first_sn, hb.last_sn, hb.count, hb.isFinal());
            },
            .heartbeat_frag => |hf| {
                const k = self.fromPeerWriter(hf.writer_entity_id, hf.reader_entity_id) orelse return;
                self.readers[k].handleHeartbeatFrag(self.peerWriter(k), hf.writer_sn, hf.last_fragment_num, hf.count);
            },
            .gap => |g| {
                const k = self.fromPeerWriter(g.writer_entity_id, g.reader_entity_id) orelse return;
                self.readers[k].handleGap(self.peerWriter(k), g.gap_start, g.gap_list);
            },
            .acknack => |an| {
                const k = self.fromPeerReader(an.reader_entity_id, an.writer_entity_id) orelse return;
                self.writers[k].handleAckNack(self.peerReader(k), an.reader_sn_state.base - 1, an.reader_sn_state, an.count, an.isFinal());
            },
            .nack_frag => |nf| {
                const k = self.fromPeerReader(nf.reader_entity_id, nf.writer_entity_id) orelse return;
                self.writers[k].handleNackFrag(self.peerReader(k), nf.writer_sn, nf.fragment_number_state, nf.count);
            },
            else => {},
        }
    }

    /// The class whose peer writer is `writer`, addressing that class's
    /// reader or any.
    fn fromPeerWriter(self: *const Streams, writer: EntityId, reader: EntityId) ?usize {
        for (0..2) |k| {
            if (!guidOf(self.config.remote[k].writer_guid).entity_id.eql(writer)) continue;
            if (!reader.eql(EntityIds.unknown) and !reader.eql(guidOf(self.config.local[k].reader_guid).entity_id)) return null;
            return k;
        }
        return null;
    }

    /// The class whose peer reader is `reader`, acknowledging this side's
    /// writer of that class.
    fn fromPeerReader(self: *const Streams, reader: EntityId, writer: EntityId) ?usize {
        for (0..2) |k| {
            if (!guidOf(self.config.remote[k].reader_guid).entity_id.eql(reader)) continue;
            if (!guidOf(self.config.local[k].writer_guid).entity_id.eql(writer)) return null;
            return k;
        }
        return null;
    }

    fn peerWriter(self: *const Streams, k: usize) Guid {
        return guidOf(self.config.remote[k].writer_guid);
    }

    fn peerReader(self: *const Streams, k: usize) Guid {
        return guidOf(self.config.remote[k].reader_guid);
    }

    /// Under the reader's lock: keeps a copy for `handOver`.
    fn onData(ctx: *anyopaque, change: *const CacheChange) history_mod.Delivery {
        const sink: *Sink = @ptrCast(@alignCast(ctx));
        const self = sink.streams;
        self.delivered.ensureUnusedCapacity(self.alloc, 1) catch return .dropped;
        const bytes = self.alloc.dupe(u8, change.data) catch return .dropped;
        self.delivered.appendAssumeCapacity(.{ .class = sink.class, .bytes = bytes });
        return .kept;
    }

    fn onFlush(_: *anyopaque) void {}

    /// After the readers' locks: each delivered frame, in order, to the
    /// owner. One that fails `wire.preflight` is dropped.
    fn handOver(self: *Streams) void {
        defer self.dropDelivered();
        for (self.delivered.items) |d| {
            const frame = wire.preflight(d.bytes, self.config.max_receive_frame_bytes) catch continue;
            self.config.on_frame.run(self.config.on_frame.ctx, d.class, frame);
        }
    }

    fn dropDelivered(self: *Streams) void {
        for (self.delivered.items) |d| self.alloc.free(d.bytes);
        self.delivered.clearRetainingCapacity();
    }
};

fn guidOf(bytes: [16]u8) Guid {
    return .{ .prefix = .{ .bytes = bytes[0..12].* }, .entity_id = .{ .entity_key = bytes[12..15].*, .entity_kind = bytes[15] } };
}

/// The writers' and readers' transport: every send goes on the session's
/// channel to the peer, whatever locator the state machine names. A send
/// on a closed channel is lost: the owner learns of the close from the
/// transport and destroys the streams.
const Output = struct {
    inner: Transport,
    channel: Channel,
    peer: Locator,

    fn transport(self: *Output) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Transport.Vtable = .{
        .capabilities = .{},
        .can_reach = canReach,
        .send = send,
        .listen = listen,
        .join_multicast = joinMulticast,
        .leave_multicast = ignore,
        .unlisten = unlisten,
        .unicast_locators = unicastLocators,
        .set_locator_change_handler = setLocatorChangeHandler,
        .close = close,
    };

    fn canReach(_: *anyopaque, _: *const Locator) bool {
        return true;
    }

    fn send(ctx: *anyopaque, _: *const Locator, data: []const u8) anyerror!void {
        const self: *Output = @ptrCast(@alignCast(ctx));
        self.inner.sendOnChannel(self.channel, &self.peer, data) catch |e| switch (e) {
            error.ChannelClosed => {},
            else => return e,
        };
    }

    fn listen(_: *anyopaque, _: *const Locator, _: tr.ReceiveHandler) anyerror!void {
        return error.Unsupported;
    }
    fn joinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {
        return error.Unsupported;
    }
    fn ignore(_: *anyopaque, _: *const Locator) void {}
    fn unlisten(_: *anyopaque, _: *const Locator, _: tr.ReceiveHandler) void {}
    fn unicastLocators(_: *anyopaque, out: *std.ArrayListUnmanaged(Locator), _: std.mem.Allocator) anyerror!void {
        out.clearRetainingCapacity();
    }
    fn setLocatorChangeHandler(_: *anyopaque, _: ?tr.LocatorChangeHandler) void {}
    fn close(_: *anyopaque) void {}
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const ScriptedBackend = @import("../runtime/backend.zig").ScriptedBackend;

const client_prefix: [12]u8 = @splat(0xc1);
const broker_prefix: [12]u8 = @splat(0xb7);

fn endpoint(prefix: [12]u8, key: u8, kind: u8) [16]u8 {
    return prefix ++ [_]u8{ 0, 0, key, kind };
}

fn pairs(prefix: [12]u8, first_key: u8) [2]schema.ControlEndpointPair {
    return .{
        .{ .channel_class = schema.CHANNEL_CONTROL, .writer_guid = endpoint(prefix, first_key, 0x43), .reader_guid = endpoint(prefix, first_key + 1, 0x44) },
        .{ .channel_class = schema.CHANNEL_STATE, .writer_guid = endpoint(prefix, first_key + 2, 0x43), .reader_guid = endpoint(prefix, first_key + 3, 0x44) },
    };
}

/// Two sides of one channel: what a side sends is queued for the other
/// until `pump` delivers it, unless `drop` says it is lost.
const Link = struct {
    sides: [2]Side,
    queue: std.ArrayListUnmanaged(struct { to: u1, bytes: []u8 }) = .empty,
    streams: [2]?*Streams = .{ null, null },
    sent: [2]usize = .{ 0, 0 },
    largest: usize = 0,
    drop: ?*const fn (link: *Link, from: u1, bytes: []const u8) bool = null,
    /// For `drop` policies.
    count: usize = 0,
    saw_ack: bool = false,

    const Side = struct {
        link: *Link,
        index: u1,

        fn transport(self: *Side) Transport {
            return .{ .ctx = self, .vtable = &side_vtable };
        }
    };

    const side_vtable: Transport.Vtable = blk: {
        var v = Output.vtable;
        v.send_on_channel = sendOnChannel;
        break :blk v;
    };

    fn init(self: *Link) void {
        self.* = .{ .sides = .{ .{ .link = self, .index = 0 }, .{ .link = self, .index = 1 } } };
    }

    fn deinit(self: *Link) void {
        for (self.queue.items) |m| testing.allocator.free(m.bytes);
        self.queue.deinit(testing.allocator);
    }

    fn sendOnChannel(ctx: *anyopaque, _: Channel, _: *const Locator, data: []const u8) anyerror!void {
        const side: *Side = @ptrCast(@alignCast(ctx));
        const self = side.link;
        self.sent[side.index] += 1;
        self.largest = @max(self.largest, data.len);
        if (self.drop) |d| if (d(self, side.index, data)) return;
        try self.queue.append(testing.allocator, .{ .to = ~side.index, .bytes = try testing.allocator.dupe(u8, data) });
    }

    /// Delivers until nothing is queued.
    fn pump(self: *Link) void {
        while (self.queue.items.len != 0) {
            const m = self.queue.orderedRemove(0);
            defer testing.allocator.free(m.bytes);
            if (self.streams[m.to]) |s| s.onMessage(m.bytes);
        }
    }
};

const Received = struct {
    frames: std.ArrayListUnmanaged(struct { class: Class, request_id: [16]u8 }) = .empty,

    fn handler(self: *Received) FrameHandler {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, class: Class, frame: wire.Frame) void {
        const self: *Received = @ptrCast(@alignCast(ctx));
        const env = wire.decodeEnvelope(frame) catch return;
        self.frames.append(testing.allocator, .{ .class = class, .request_id = env.request_id }) catch {};
    }

    fn deinit(self: *Received) void {
        self.frames.deinit(testing.allocator);
    }
};

const Harness = struct {
    sb: ScriptedBackend,
    runtime: Runtime,
    link: Link,
    received: [2]Received = .{ .{}, .{} },

    fn init(self: *Harness) void {
        self.sb = ScriptedBackend.init(0);
        self.runtime = Runtime.init(self.sb.clock(), self.sb.backend(), .{ .mode = .manual });
        self.link.init();
        self.received = .{ .{}, .{} };
    }

    /// Side 0 is the client, side 1 the broker.
    fn open(self: *Harness, side: u1, overrides: struct { fragment_size: u16 = 1148, max_unacknowledged: u32 = 64, max_queued: u32 = 0, max_send: u32 = 4096 }) !*Streams {
        const mine = if (side == 0) pairs(client_prefix, 1) else pairs(broker_prefix, 1);
        const theirs = if (side == 0) pairs(broker_prefix, 1) else pairs(client_prefix, 1);
        const s = try Streams.create(testing.allocator, self.link.sides[side].transport(), &self.runtime, .{
            .local = mine,
            .remote = theirs,
            .channel = .{ .token = 1, .generation = 1 },
            .peer = Locator.udp4(.{ 127, 0, 0, 1 }, 7400),
            .max_receive_frame_bytes = 4096,
            .max_send_frame_bytes = overrides.max_send,
            .fragment_size = overrides.fragment_size,
            .max_unacknowledged = overrides.max_unacknowledged,
            .max_queued = overrides.max_queued,
            .on_frame = self.received[side].handler(),
        });
        self.link.streams[side] = s;
        return s;
    }

    /// Runs the writers' timers for `ns`, delivering what they send.
    fn run(self: *Harness, ns: i64) !void {
        const until = self.runtime.clock.nowNs() + ns;
        while (self.runtime.clock.nowNs() < until) {
            _ = try self.runtime.drive(64, until - self.runtime.clock.nowNs());
            self.link.pump();
        }
    }

    /// Both streams in each direction keep advertising their ranges.
    /// Every heartbeat is Final and the readers stay silent.
    fn expectIdleTick(self: *Harness) !void {
        self.link.count = 0;
        self.link.saw_ack = false;
        self.link.drop = struct {
            fn observe(link: *Link, _: u1, bytes: []const u8) bool {
                var it = parser.MessageIterator.init(bytes) catch unreachable;
                var params: [8]sub.InlineQosParam = undefined;
                while (it.next(&params) catch unreachable) |sm| switch (sm) {
                    .heartbeat => |hb| if (hb.isFinal()) {
                        link.count += 1;
                    },
                    .acknack => link.saw_ack = true,
                    else => {},
                };
                return false;
            }
        }.observe;
        defer self.link.drop = null;
        try self.run(StatefulWriter.HB_INTERVAL_NS);
        try testing.expectEqual(4, self.link.count);
        try testing.expect(!self.link.saw_ack);
    }

    fn deinit(self: *Harness) void {
        for (self.link.streams) |s| if (s) |x| x.destroy();
        self.link.deinit();
        for (&self.received) |*r| r.deinit();
        self.runtime.releaseOwner();
        while (self.runtime.getState() != .backend_stopped) _ = self.runtime.drive(64, 0) catch break;
        self.runtime.deinit();
    }
};

fn testFrame(buf: []u8, id: u8, features: usize) ![]u8 {
    var ids: [128]u32 = undefined;
    for (ids[0..features], 0..) |*f, k| f.* = @intCast(k);
    return wire.writeEnvelope(buf, .view_sync, @splat(id), ids[0..features], schema.ViewSync{ .view_generation = 1 });
}

test "one UDP session combines only periodic Final heartbeats within its message budget" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{});
    const broker = try h.open(1, .{ .fragment_size = 64 });
    try client.startOutput();
    try broker.startOutput();
    h.link.pump();
    var buf: [512]u8 = undefined;
    for ([_]Class{ .control, .state }) |class| {
        try client.send(class, try testFrame(&buf, 1, 0));
        try broker.send(class, try testFrame(&buf, 2, 0));
        h.link.pump();
    }
    try h.run(StatefulWriter.HB_INTERVAL_NS * 2);
    h.link.sent = .{ 0, 0 };
    h.link.largest = 0;
    try h.expectIdleTick();
    try testing.expectEqual([2]usize{ 1, 2 }, h.link.sent);
    try testing.expectEqual(164, h.link.largest);

    // Losing one idle packet loses both advertisements. The next writes
    // and their requests for acknowledgment still go out independently.
    h.link.drop = struct {
        fn fromClient(_: *Link, from: u1, _: []const u8) bool {
            return from == 0;
        }
    }.fromClient;
    try h.run(StatefulWriter.HB_INTERVAL_NS);
    h.link.drop = null;
    h.link.sent = .{ 0, 0 };
    try client.send(.control, try testFrame(&buf, 3, 0));
    try client.send(.state, try testFrame(&buf, 4, 0));
    h.link.pump();
    try testing.expectEqual([2]usize{ 4, 2 }, h.link.sent);
    try testing.expectEqual(4, h.received[1].frames.items.len);
    try h.expectIdleTick();

    // Stop with the shared fire already queued. No callback can touch
    // either writer after the session releases them.
    h.runtime.fireDueTimers(h.runtime.clock.nowNs() + StatefulWriter.HB_INTERVAL_NS);
    h.link.streams[0] = null;
    client.destroy();
    h.link.sent[0] = 0;
    try h.run(StatefulWriter.HB_INTERVAL_NS * 2);
    try testing.expectEqual(0, h.link.sent[0]);
}

test "idle CONTROL and STATE keep heartbeating without replies and a lost ACK still releases queued frames" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{ .max_unacknowledged = 1, .max_queued = 1 });
    const broker = try h.open(1, .{});
    try client.startOutput();
    try broker.startOutput();
    h.link.pump();

    const tick = StatefulWriter.HB_INTERVAL_NS;
    try h.run(tick * 2);
    for ([_]Class{ .control, .state }) |class| {
        try h.expectIdleTick();

        // Lose the positive ACK for the first frame. Only a periodic
        // non-final heartbeat can solicit it again to unblock the second.
        h.link.count = 0;
        h.link.drop = struct {
            fn firstAck(link: *Link, from: u1, bytes: []const u8) bool {
                if (from != 1 or link.count != 0) return false;
                var it = parser.MessageIterator.init(bytes) catch return false;
                var params: [8]sub.InlineQosParam = undefined;
                while (it.next(&params) catch null) |sm| {
                    if (sm != .acknack) continue;
                    link.count += 1;
                    return true;
                }
                return false;
            }
        }.firstAck;
        var buf: [512]u8 = undefined;
        const before = h.received[1].frames.items.len;
        try client.send(class, try testFrame(&buf, 1, 0));
        try client.send(class, try testFrame(&buf, 2, 0));
        h.link.pump();
        try testing.expectEqual(1, h.link.count);
        try testing.expectEqual(before + 1, h.received[1].frames.items.len);
        try h.run(tick * 2);
        const got = h.received[1].frames.items[before..];
        try testing.expectEqual(2, got.len);
        try testing.expectEqual(1, got[0].request_id[0]);
        try testing.expectEqual(2, got[1].request_id[0]);
    }
    try h.expectIdleTick();
}

test "frames on each class reach the peer's owner in order, a lost one by repair" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{});
    const broker = try h.open(1, .{});
    try client.startOutput();
    try broker.startOutput();
    h.link.pump();

    // The client's first DATA is lost.
    h.link.drop = struct {
        fn first(link: *Link, from: u1, bytes: []const u8) bool {
            if (from != 0 or link.count != 0) return false;
            if (std.mem.indexOf(u8, bytes, wire.magic) == null) return false;
            link.count += 1;
            return true;
        }
    }.first;
    var buf: [512]u8 = undefined;
    try client.send(.control, try testFrame(&buf, 1, 0));
    try client.send(.control, try testFrame(&buf, 2, 0));
    try client.send(.state, try testFrame(&buf, 3, 0));
    try broker.send(.control, try testFrame(&buf, 4, 0));
    h.link.pump();
    try testing.expectEqual(@as(usize, 1), h.link.count);
    const got = h.received[1].frames.items;
    try testing.expectEqual(@as(usize, 3), got.len);
    // CONTROL in order, whatever STATE did.
    var control: [2]u8 = undefined;
    var n: usize = 0;
    for (got) |f| if (f.class == .control) {
        control[n] = f.request_id[0];
        n += 1;
    } else try testing.expectEqual(@as(u8, 3), f.request_id[0]);
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, control[0..n]);
    try testing.expectEqual(@as(usize, 1), h.received[0].frames.items.len);
}

test "a side whose output has not started sends only what its readers answer" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{});
    const broker = try h.open(1, .{});
    var buf: [512]u8 = undefined;
    try testing.expectError(error.NotStarted, broker.send(.control, try testFrame(&buf, 1, 0)));

    // Counts the broker's DATA and HEARTBEATs.
    h.link.drop = struct {
        fn own(link: *Link, from: u1, bytes: []const u8) bool {
            if (from != 1) return false;
            var it = parser.MessageIterator.init(bytes) catch return false;
            var params: [8]sub.InlineQosParam = undefined;
            while (it.next(&params) catch null) |sm| switch (sm) {
                .data, .data_frag, .heartbeat, .heartbeat_frag => link.count += 1,
                else => {},
            };
            return false;
        }
    }.own;
    try client.startOutput();
    try client.send(.control, try testFrame(&buf, 1, 0));
    try h.run(writer_sm.StatefulWriter.HB_INTERVAL_NS * 5);
    try testing.expectEqual(@as(usize, 1), h.received[1].frames.items.len);
    // It acknowledged, and initiated nothing.
    try testing.expect(h.link.sent[1] > 0);
    try testing.expectEqual(@as(usize, 0), h.link.count);

    try broker.startOutput();
    try broker.send(.control, try testFrame(&buf, 2, 0));
    h.link.pump();
    try testing.expectEqual(@as(usize, 1), h.received[0].frames.items.len);
    try testing.expect(h.link.count > 0);
}

test "a frame past the fragment size goes in fragments within the message budget" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const fragment: u16 = 100;
    const client = try h.open(0, .{ .fragment_size = fragment });
    _ = try h.open(1, .{});
    try client.startOutput();
    var buf: [1024]u8 = undefined;
    const frame = try testFrame(&buf, 7, 100);
    try testing.expect(frame.len > 3 * fragment);
    try client.send(.state, frame);
    try h.run(writer_sm.StatefulWriter.HB_INTERVAL_NS * 10);
    try testing.expectEqual(@as(usize, 1), h.received[1].frames.items.len);
    try testing.expectEqual(@as(u8, 7), h.received[1].frames.items[0].request_id[0]);
    try testing.expect(h.link.largest <= fragment + message_overhead);

    // A frame of exactly the fragment size goes whole, within it too.
    h.link.largest = 0;
    const whole = try testFrame(&buf, 8, 9);
    try testing.expectEqual(@as(usize, fragment), whole.len);
    try client.send(.state, whole);
    h.link.pump();
    try testing.expectEqual(@as(usize, 2), h.received[1].frames.items.len);
    try testing.expect(h.link.largest <= fragment + message_overhead);
}

test "a frame past the peer's limit, or past the unacknowledged bound, is refused" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{ .max_unacknowledged = 2, .max_send = 64 });
    _ = try h.open(1, .{});
    try client.startOutput();
    var buf: [512]u8 = undefined;
    try testing.expectError(error.FrameTooLarge, client.send(.control, try testFrame(&buf, 1, 8)));

    h.link.drop = struct {
        fn all(_: *Link, _: u1, _: []const u8) bool {
            return true;
        }
    }.all;
    try client.send(.control, try testFrame(&buf, 1, 0));
    try client.send(.control, try testFrame(&buf, 2, 0));
    try testing.expectError(error.OutOfResources, client.send(.control, try testFrame(&buf, 3, 0)));
    // STATE has room of its own.
    try client.send(.state, try testFrame(&buf, 4, 0));

    // Acknowledged, they take none.
    h.link.drop = null;
    try h.run(writer_sm.StatefulWriter.HB_INTERVAL_NS * 3);
    try testing.expectEqual(@as(usize, 3), h.received[1].frames.items.len);
    try client.send(.control, try testFrame(&buf, 5, 0));
}

test "frames past the unacknowledged bound wait, in order, for acknowledgements, up to the queue's bound" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{ .max_unacknowledged = 2, .max_queued = 2 });
    _ = try h.open(1, .{});
    try client.startOutput();
    var buf: [512]u8 = undefined;
    h.link.drop = struct {
        fn all(_: *Link, _: u1, _: []const u8) bool {
            return true;
        }
    }.all;
    for (1..5) |id| try client.send(.control, try testFrame(&buf, @intCast(id), 0));
    try testing.expectEqual(@as(usize, 2), client.queued[0].items.len);
    try testing.expectError(error.OutOfResources, client.send(.control, try testFrame(&buf, 5, 0)));

    h.link.drop = null;
    try h.run(writer_sm.StatefulWriter.HB_INTERVAL_NS * 6);
    try testing.expectEqual(@as(usize, 0), client.queued[0].items.len);
    const got = h.received[1].frames.items;
    try testing.expectEqual(@as(usize, 4), got.len);
    for (got, 1..) |f, id| try testing.expectEqual(@as(u8, @intCast(id)), f.request_id[0]);
}

test "only the peer's messages to this side's endpoints are taken, and only frames are handed over" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{});
    const broker = try h.open(1, .{});
    try client.startOutput();
    h.link.pump();

    // The client's next DATA, held in the queue.
    var buf: [512]u8 = undefined;
    try client.send(.control, try testFrame(&buf, 1, 0));
    const data = h.link.queue.items[0].bytes;
    try testing.expect(std.mem.indexOf(u8, data, wire.magic) != null);

    // Another sender's prefix in the header.
    const other = try testing.allocator.dupe(u8, data);
    defer testing.allocator.free(other);
    other[8] ^= 0xff;
    broker.onMessage(other);
    // Another vendor.
    const vendor = try testing.allocator.dupe(u8, data);
    defer testing.allocator.free(vendor);
    vendor[6] = 0x01;
    vendor[7] = 0x10;
    broker.onMessage(vendor);
    // Addressed to another participant (INFO_DST follows the header).
    const elsewhere = try testing.allocator.dupe(u8, data);
    defer testing.allocator.free(elsewhere);
    try testing.expectEqual(@as(u8, 0x0e), elsewhere[20]);
    elsewhere[24] ^= 0xff;
    broker.onMessage(elsewhere);
    // Not an RTPS message at all.
    broker.onMessage("not rtps");
    try testing.expectEqual(@as(usize, 0), h.received[1].frames.items.len);

    h.link.pump();
    try testing.expectEqual(@as(usize, 1), h.received[1].frames.items.len);

    // A sample that is no broker Frame is delivered by RTPS, and dropped.
    try client.send(.control, "not a frame, padded");
    h.link.pump();
    try testing.expectEqual(@as(usize, 1), h.received[1].frames.items.len);
    try client.send(.control, try testFrame(&buf, 2, 0));
    h.link.pump();
    try testing.expectEqual(@as(usize, 2), h.received[1].frames.items.len);
}

/// The offset of the first submessage with `id` in an RTPS message.
fn submessageAt(msg: []const u8, id: u8) usize {
    var at: usize = 20;
    while (at + 4 <= msg.len) {
        if (msg[at] == id) return at;
        const len = if (msg[at + 1] & 1 != 0) std.mem.readInt(u16, msg[at + 2 ..][0..2], .little) else std.mem.readInt(u16, msg[at + 2 ..][0..2], .big);
        at += 4 + len;
    }
    unreachable;
}

test "DATA for another reader of the peer is ignored, and the stream takes its SN later" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{});
    const broker = try h.open(1, .{});
    try client.startOutput();
    h.link.pump();

    var buf: [512]u8 = undefined;
    try client.send(.control, try testFrame(&buf, 1, 0));
    const data = h.link.queue.items[0].bytes;
    // The DATA's readerId names the broker's STATE reader instead.
    const misaddressed = try testing.allocator.dupe(u8, data);
    defer testing.allocator.free(misaddressed);
    const at = submessageAt(misaddressed, 0x15);
    misaddressed[at + 8 ..][0..4].* = pairs(broker_prefix, 1)[1].reader_guid[12..16].*;
    broker.onMessage(misaddressed);
    try testing.expectEqual(@as(usize, 0), h.received[1].frames.items.len);

    h.link.pump();
    try testing.expectEqual(@as(usize, 1), h.received[1].frames.items.len);
}

test "frames before a malformed submessage are still handed over" {
    var h: Harness = undefined;
    h.init();
    defer h.deinit();
    const client = try h.open(0, .{});
    const broker = try h.open(1, .{});
    try client.startOutput();
    h.link.pump();

    var buf: [512]u8 = undefined;
    try client.send(.control, try testFrame(&buf, 1, 0));
    const data = h.link.queue.items[0].bytes;
    // A trailing submessage whose length runs past the message.
    const truncated = try testing.allocator.alloc(u8, data.len + 4);
    defer testing.allocator.free(truncated);
    @memcpy(truncated[0..data.len], data);
    truncated[data.len..][0..4].* = .{ 0x15, 0x01, 0xff, 0x00 };
    broker.onMessage(truncated);
    try testing.expectEqual(@as(usize, 1), h.received[1].frames.items.len);
}
