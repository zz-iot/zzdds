//! RTPS Writer state machines (RTPS 2.5 §8.4.8, §8.4.9).
//!
//! StatelessWriter: best-effort, no acknowledgment tracking. Used for SPDP.
//!   - Sends to a fixed set of reader locators.
//!   - No per-reader state; all data goes to all locators.
//!
//! StatefulWriter: reliable, per-reader ACK tracking. Used for SEDP and data.
//!   - Maintains a ReaderProxy per matched reader.
//!   - Sends Heartbeat, handles NACK (retransmit).

const std = @import("std");
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const mutex_mod = @import("../util/mutex.zig");
const condvar_mod = @import("../util/condvar.zig");
const history_mod = @import("history.zig");
const guid_mod = @import("guid.zig");
const sn_mod = @import("sequence_number.zig");
const time_mod = @import("../util/time.zig");
const msg = @import("message/root.zig");
const iface = @import("../transport/interface.zig");
const locator_selector = @import("../transport/locator_selector.zig");
const runtime_mod = @import("../runtime/core.zig");
const CloseLatch = @import("../runtime/close_latch.zig").CloseLatch;
const ack_wait = @import("../protocol/ack_wait.zig");
const write_admission = @import("../protocol/write_admission.zig");

const MessageBuilder = msg.builder.MessageBuilder;
const SCRATCH_SIZE = msg.builder.SCRATCH_SIZE;
const IoVec = msg.builder.IoVec;

pub const HistoryCache = history_mod.HistoryCache;
pub const PayloadRef = history_mod.PayloadRef;
pub const Lender = history_mod.Lender;
const PayloadRefParam = msg.submessage.PayloadRefParam;
pub const Payload = history_mod.Payload;
pub const PayloadLoan = history_mod.PayloadLoan;
pub const CacheChange = history_mod.CacheChange;
pub const ChangeKind = history_mod.ChangeKind;
pub const InstanceHandle = history_mod.InstanceHandle;
pub const Guid = guid_mod.Guid;
pub const GuidPrefix = guid_mod.GuidPrefix;
pub const EntityId = guid_mod.EntityId;
pub const SequenceNumber = sn_mod.SequenceNumber;
pub const RtpsTimestamp = time_mod.RtpsTimestamp;
pub const Transport = iface.Transport;
pub const Locator = iface.Locator;
const WritableWaiter = iface.WritableWaiter;

// ── Helpers ───────────────────────────────────────────────────────────────────

/// Convert ChangeKind to the PID_STATUS_INFO value for inline QoS.
/// Returns null for .alive (no STATUS_INFO needed).
fn statusInfoFromKind(kind: ChangeKind) ?u32 {
    return switch (kind) {
        .alive => null,
        .not_alive_disposed => 0x00000001,
        .not_alive_unregistered => 0x00000002,
        .not_alive_disposed_unregistered => 0x00000003,
    };
}

/// The inline `PID_KEY_HASH` value to place on a DATA / DATA_FRAG (fragment 1),
/// or `null` to omit the parameter. A keyed writer always sends it — RTPS §8.7.9
/// SHOULD, and it spares the subscriber from reconstructing a per-instance hash
/// from the payload — even when the hash is all-zeros (a zero-valued key). A
/// non-keyed writer only ever carries a non-zero hash (from a built-in endpoint
/// keyed on its GUID); a plain keyless user topic omits it.
fn inlineKeyHash(keyed: bool, kh: [16]u8) ?[16]u8 {
    if (keyed or !std.mem.eql(u8, &kh, &std.mem.zeroes([16]u8))) return kh;
    return null;
}

// ── Message send helper ───────────────────────────────────────────────────────

/// Largest RTPS message sent over a transport without a `maxMessage` of its
/// own (UDP). A writer sends a reader there samples of up to its
/// `frag_size` (default 1280) whole and larger ones in DATA_FRAGs of that
/// size, well under it; a message past it fails with error.MessageTooLarge.
/// Over shared memory and TCP, the transport's `maxMessage` sets the sizes
/// (StatefulWriter.setPathLocked).
pub const MAX_SEND_BYTES: usize = Transport.max_send_bytes;

/// Payload bytes a writer sends a loss-reporting reader before it asks for
/// an acknowledgment, whatever its RESOURCE_LIMITS
/// (StatefulWriter.solicitIfHalfFullLocked).
pub const ACK_SOLICIT_BYTES: usize = 512 * 1024;

/// What a caller installs with a match of a remote endpoint, in the same
/// critical section as its proxy, so the two are one update (see
/// docs/design/concurrency/architecture.md#remote-endpoint-match-and-loss).
/// Called under the endpoint's lock: must take only leaf locks and the
/// caller's own entity lock, and must not reach application code.
pub const MatchCommit = struct {
    ctx: *anyopaque,
    /// False when a newer discovery decision has superseded this match:
    /// nothing is then added, refreshed or installed.
    is_current: *const fn (ctx: *anyopaque) bool,
    /// Installs the caller's own state for the remote endpoint; `is_new`
    /// unless the match refreshes an existing one.
    install: *const fn (ctx: *anyopaque, is_new: bool) void,
};

/// Removes a caller's own state for a remote endpoint whose proxy is being
/// removed, in the same critical section. Called under the endpoint's lock,
/// as MatchCommit.
pub const UnmatchCommit = struct {
    ctx: *anyopaque,
    /// `will_notify_not_ready` is true iff a deferred protocol-ready(false)
    /// callback will be fired for this removal after locks are released.
    remove: *const fn (ctx: *anyopaque, guid: Guid, will_notify_not_ready: bool) void,
};

/// What adding a match did.
pub const MatchResult = enum { added, refreshed, superseded };

/// Default fragment size used when no explicit value is provided.
pub const DEFAULT_FRAG_SIZE: u16 = 1280;

/// The largest payload a message holds on a path whose transport gives no
/// limit of its own: Transport.sendGather's, less room for the message's
/// headers and inline QoS (StatefulWriter.MESSAGE_HEADROOM).
const max_path_room: usize = iface.Transport.max_send_bytes - 1024;

/// Sends one message given as a gather list. A send that would block is a
/// lost datagram, counted by the transport; reliable endpoints repair it as
/// any other (docs/design/concurrency/transport-adapters.md#output-submission).
/// Protocol messages go this way: what a lost one said is sent again from
/// current state. DATA to a matched reader goes through `sendDataIovecs`.
pub fn sendIovecs(transport: Transport, locator: *const Locator, iovecs: []const IoVec) !void {
    _ = try transport.sendGather(locator, iovecs);
}

pub fn sendBuilder(transport: Transport, locator: *const Locator, builder: *const msg.MessageBuilder) !void {
    const ios = builder.checkedIovecs() catch |err| {
        log.rtps.warn("RTPS message builder overflow; dropping message", .{});
        return err;
    };
    return sendIovecs(transport, locator, ios);
}

fn sendDataBuilder(transport: Transport, locs: []const Locator, builder: *const msg.MessageBuilder, hold: bool) DataSend {
    const ios = builder.checkedIovecs() catch {
        log.rtps.warn("StatefulWriter: message builder overflow; dropping DATA", .{});
        return .sent;
    };
    return sendData(transport, locs, ios, hold);
}

fn sendRefBuilder(transport: Transport, lender: Lender, loc: *const Locator, builder: *const msg.MessageBuilder, ref: PayloadRefParam) bool {
    const ios = builder.checkedIovecs() catch {
        log.rtps.warn("StatefulWriter: message builder overflow; dropping DATA ref", .{});
        lender.takeBack(loc, ref);
        return false;
    };
    return sendRef(transport, lender, loc, ios, ref);
}

/// Sends one DATA or DATA_FRAG message to each of a reader's locators.
/// False when it would block, no locator took it and the writer holds
/// readers (`hold`, StatefulWriter.resume_held): the reader did not get it,
/// and is sent it again once output is ready. Otherwise a send that would
/// block is lost as for `sendIovecs`. Any other failure is logged and counts
/// as sent: holding the reader would not help.
fn sendDataIovecs(transport: Transport, locs: []const Locator, iovecs: []const IoVec, hold: bool) bool {
    return sendData(transport, locs, iovecs, hold) != .blocked;
}

const DataSend = enum {
    sent,
    /// Not sent: hold the reader (sendDataIovecs).
    blocked,
    /// Sent, and the transport knows it was lost at the reader: a full
    /// shared-memory lane, say.
    dropped,
};

/// sendDataIovecs, telling a message lost at its receiver from one sent.
fn sendData(transport: Transport, locs: []const Locator, iovecs: []const IoVec, hold: bool) DataSend {
    var took = false;
    var blocked = false;
    var dropped = false;
    for (locs) |*loc| {
        const outcome = transport.sendGather(loc, iovecs) catch |err| {
            switch (err) {
                // SEDP already filtered proxy locators to those canReach(); this is defence-in-depth.
                error.UnsupportedLocatorKind => {},
                else => log.rtps.warn("StatefulWriter: DATA send error: {}", .{err}),
            }
            continue;
        };
        switch (outcome) {
            .completed => took = true,
            // Lost at the reader: as a datagram sent and then dropped.
            .dropped => {
                took = true;
                dropped = true;
            },
            .would_block => blocked = true,
        }
    }
    if (!(took or !blocked or !hold)) return .blocked;
    return if (dropped) .dropped else .sent;
}

/// Sends a HEARTBEAT message to each of a reader's locators. False when
/// every send would have blocked, so that the reader did not get it; any
/// other outcome counts as sent, as for sendDataIovecs.
fn sendHeartbeatIovecs(transport: Transport, locs: []const Locator, iovecs: []const IoVec) bool {
    var took = false;
    var blocked = false;
    for (locs) |*loc| {
        const outcome = transport.sendGather(loc, iovecs) catch |err| {
            switch (err) {
                error.UnsupportedLocatorKind => {},
                else => log.rtps.warn("StatefulWriter: HEARTBEAT send error: {}", .{err}),
            }
            continue;
        };
        if (outcome == .would_block) blocked = true else took = true;
    }
    return took or !blocked;
}

/// Periodic final HEARTBEATs from discovery writers, grouped by
/// remote participant and UDP destination for one timer turn. Own the
/// serialized bytes so no writer lock or reader proxy survives collection.
pub const HeartbeatBatch = struct {
    const Key = struct { prefix: GuidPrefix, loc: Locator };
    // RTPS header, INFO_DST, then up to five GAP + HEARTBEAT pairs.
    const max_bytes = 20 + 16 + 5 * (32 + 32);
    const Packet = struct { bytes: [max_bytes]u8, len: usize };
    const max_routes = 256;
    // A broker session has exactly one route. Use stack storage for one
    // timer turn instead of retaining a hash table per session.
    const Single = struct { key: Key = undefined, packet: Packet = undefined, used: bool = false };
    single: ?*Single = null,

    alloc: std.mem.Allocator,
    transport: Transport,
    packets: std.AutoArrayHashMapUnmanaged(Key, Packet) = .empty,

    pub fn deinit(self: *HeartbeatBatch) void {
        self.packets.deinit(self.alloc);
        self.packets = .empty;
    }

    /// The builder contains only scratch-backed control submessages.
    /// A full batch, small transport limit or allocation failure leaves
    /// this message to the ordinary send path.
    fn append(self: *HeartbeatBatch, writer: *StatefulWriter, prefix: GuidPrefix, loc: Locator, bytes: []const u8, header_len: usize) bool {
        if (writer.transport.ctx != self.transport.ctx or writer.transport.vtable != self.transport.vtable) return false;
        if ((loc != .udp_v4 and loc != .udp_v6) or loc.isMulticast()) return false;
        const key = Key{ .prefix = prefix, .loc = loc };
        const limit = @min(max_bytes, writer.transport.maxMessage(&loc) orelse std.math.maxInt(usize));
        if (bytes.len > limit) return false;
        const packet = self.packetFor(key) orelse return false;
        if (packet.len == 0) {
            @memcpy(packet.bytes[0..bytes.len], bytes);
            packet.len = bytes.len;
            return true;
        }
        // Only reuse an identical header and INFO_DST.
        if (!std.mem.eql(u8, packet.bytes[0..header_len], bytes[0..header_len])) return false;
        const tail = bytes[header_len..];
        if (packet.len + tail.len > limit) return false;
        @memcpy(packet.bytes[packet.len..][0..tail.len], tail);
        packet.len += tail.len;
        return true;
    }

    fn packetFor(self: *HeartbeatBatch, key: Key) ?*Packet {
        if (self.single) |slot| {
            if (!slot.used) {
                slot.key = key;
                slot.packet.len = 0;
                slot.used = true;
            } else if (!std.meta.eql(slot.key, key)) return null;
            return &slot.packet;
        }
        if (self.packets.getPtr(key)) |packet| return packet;
        if (self.packets.count() >= max_routes) return null;
        const entry = self.packets.getOrPut(self.alloc, key) catch return null;
        entry.value_ptr.len = 0;
        return entry.value_ptr;
    }

    pub fn flush(self: *HeartbeatBatch) void {
        if (self.single) |slot| {
            if (slot.used) {
                _ = sendHeartbeatIovecs(self.transport, &.{slot.key.loc}, &.{.{ .base = &slot.packet.bytes, .len = slot.packet.len }});
                slot.used = false;
            }
            return;
        }
        for (self.packets.keys(), self.packets.values()) |*key, *packet| {
            _ = sendHeartbeatIovecs(self.transport, &.{key.loc}, &.{.{ .base = &packet.bytes, .len = packet.len }});
        }
        self.packets.clearRetainingCapacity();
    }
};

// ── StatelessWriter ───────────────────────────────────────────────────────────

/// Sends a DATA carrying `ref` to `loc`, and takes the reference back
/// unless the transport took the message: a message dropped at its receiver,
/// or not sent, gives back what lending it took
/// (docs/design/shmem-payload-segments.md, Sending a reference).
/// False when the reader didn't get it: the reference is taken back.
fn sendRef(transport: Transport, lender: Lender, loc: *const Locator, iovecs: []const IoVec, ref: PayloadRefParam) bool {
    const outcome = transport.sendGather(loc, iovecs) catch |err| blk: {
        log.rtps.warn("StatefulWriter: DATA send error: {}", .{err});
        break :blk .dropped;
    };
    if (outcome == .completed) return true;
    lender.takeBack(loc, ref);
    return false;
}

/// The DATA parameters for change `ch`, its payload apart.
fn changeDataParams(
    reader: EntityId,
    writer: EntityId,
    keyed: bool,
    lifespan: ?time_mod.RtpsDuration,
    ch: *const CacheChange,
) MessageBuilder.DataParams {
    return .{
        .reader_entity_id = reader,
        .writer_entity_id = writer,
        .writer_sn = ch.sequence_number,
        .key_hash = inlineKeyHash(keyed, ch.key_hash),
        .is_key = ch.kind != .alive,
        .status_info = statusInfoFromKind(ch.kind),
        .coherent_set_sn = ch.coherent_set_sn,
        .group_seq_num = ch.group_seq_num,
        .group_coherent_sn = ch.group_coherent_sn,
        .writer_group_info = ch.writer_group_info,
        .inline_qos_params = ch.inline_qos,
        .lifespan = if (ch.kind == .alive) lifespan else null,
    };
}

/// A reader endpoint for the stateless writer to deliver data to.
pub const ReaderLocator = struct {
    locator: Locator,
    expects_inline_qos: bool = false,
};

/// Best-effort writer. Sends changes to a fixed set of locators; no ACK tracking.
/// Typical use: SPDP participant announcement.
///
/// Thread-safe: all public methods lock `mu`.
pub const StatelessWriter = struct {
    alloc: std.mem.Allocator,
    guid: Guid,
    transport: Transport,
    cache: HistoryCache,
    reader_locators: std.ArrayListUnmanaged(ReaderLocator),
    /// Entity ID used as the reader entity ID in DATA submessages.
    reader_entity_id: EntityId,
    mu: mutex_mod.Mutex,
    tracer: trace.Tracer,

    const Self = @This();

    /// Allocates and initializes a StatelessWriter on the heap.
    pub fn init(
        alloc: std.mem.Allocator,
        guid: Guid,
        transport: Transport,
        cache_depth: u32,
        reader_entity_id: EntityId,
    ) !*Self {
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .guid = guid,
            .transport = transport,
            .cache = HistoryCache.init(alloc, .keep_last, cache_depth),
            .reader_locators = .empty,
            .reader_entity_id = reader_entity_id,
            .mu = .{},
            .tracer = trace.Tracer.noop(),
        };
        return self;
    }

    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
    }

    pub fn deinit(self: *Self) void {
        self.cache.deinit();
        self.reader_locators.deinit(self.alloc);
        self.mu.deinit();
        self.alloc.destroy(self);
    }

    /// Add a locator that will receive all future (and existing) history.
    pub fn addReaderLocator(self: *Self, rl: ReaderLocator) !void {
        self.mu.lock();
        defer self.mu.unlock();
        // Deduplicate by locator bytes.
        for (self.reader_locators.items) |ex| {
            if (ex.locator.eql(rl.locator)) return;
        }
        try self.reader_locators.append(self.alloc, rl);
    }

    pub fn removeReaderLocator(self: *Self, locator: Locator) void {
        self.mu.lock();
        defer self.mu.unlock();
        var i: usize = self.reader_locators.items.len;
        while (i > 0) {
            i -= 1;
            if (self.reader_locators.items[i].locator.eql(locator)) {
                _ = self.reader_locators.swapRemove(i);
            }
        }
    }

    /// Add a change to the cache. Does NOT send immediately; call `sendAll`.
    pub fn write(
        self: *Self,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: []const u8,
    ) !SequenceNumber {
        self.mu.lock();
        defer self.mu.unlock();
        return self.cache.addWriterChange(kind, self.guid, source_timestamp, instance_handle, key_hash, data);
    }

    /// Send all cached changes to all registered reader locators.
    /// Called on a timer by SPDP to re-announce the participant.
    pub fn sendAll(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();

        for (self.reader_locators.items) |rl| {
            self.sendChangesToLocked(rl.locator);
        }
    }

    /// Send all cached changes to a single locator, which need not be a
    /// registered reader locator. Used for a targeted unicast retransmit (e.g.
    /// SPDP's SEDP-traffic-seen heuristic) without blasting every registered
    /// peer the way sendAll() would.
    pub fn sendToLocator(self: *Self, locator: Locator) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.sendChangesToLocked(locator);
    }

    fn sendChangesToLocked(self: *Self, locator: Locator) void {
        var scratch: [SCRATCH_SIZE]u8 = undefined;

        for (self.cache.changes.items) |*ch| {
            var builder = MessageBuilder.init(&scratch, self.guid.prefix);
            builder.addInfoTs(ch.source_timestamp);
            builder.addData(.{
                .reader_entity_id = self.reader_entity_id,
                .writer_entity_id = self.guid.entity_id,
                .writer_sn = ch.sequence_number,
                .key_hash = if (!std.mem.eql(u8, &ch.key_hash, &std.mem.zeroes([16]u8)))
                    ch.key_hash
                else
                    null,
                .is_key = ch.kind != .alive,
                .status_info = statusInfoFromKind(ch.kind),
                .inline_qos_params = ch.inline_qos,
            }, ch.data);
            self.tracer.submit(.{ .send_data = .{
                .src_prefix = self.guid.prefix,
                .writer_eid = self.guid.entity_id,
                .reader_eid = self.reader_entity_id,
                .sn = ch.sequence_number,
                .key_hash = ch.key_hash,
                .data_len = @intCast(ch.data.len),
            } });
            sendBuilder(self.transport, &locator, &builder) catch |err| switch (err) {
                error.UnsupportedLocatorKind => {},
                else => log.rtps.warn("StatelessWriter.sendChangesToLocked: send error: {}", .{err}),
            };
        }
    }
};

// ── ReaderProxy (StatefulWriter) ──────────────────────────────────────────────

/// One match of a reader (ReaderProxy.match): what code that releases the
/// writer's `mu` re-finds its proxy by, so a reader removed and matched
/// again meanwhile is not taken for the match it began with
/// (StatefulWriter.findMatchLocked).
pub const ReaderMatch = struct { guid: Guid, id: u64 };

/// State that a StatefulWriter tracks for each matched reader.
pub const WriteLimits = write_admission.WriteLimits;
pub const WriteAdmission = write_admission.WriteAdmission;

pub const ReaderProxy = struct {
    pub const Repair = struct {
        at_ns: i64,
        sns: msg.submessage.SequenceNumberSet,
    };

    guid: Guid,
    unicast_locators: std.ArrayListUnmanaged(Locator),
    multicast_locators: std.ArrayListUnmanaged(Locator),
    /// Ranked, cached subset of unicast_locators (or multicast_locators as
    /// fallback) actually used for sends. See transport.locator_selector.
    /// Recomputed only when unicast_locators/multicast_locators change (at
    /// construction, and moved on lease refresh in addMatchedReader) — never
    /// per-send.
    selected_locators: std.ArrayListUnmanaged(Locator),
    expects_inline_qos: bool,
    /// True when the matched reader is RELIABLE; false for BEST_EFFORT.
    /// BEST_EFFORT proxies never send AckNack so they are excluded from
    /// wait_for_acknowledgments checks.
    reliable: bool,
    /// Highest SN the reader has cumulatively acknowledged.
    highest_acked_sn: SequenceNumber,
    /// First SN this reader is eligible to receive. Set to 1 for
    /// TRANSIENT_LOCAL+ (gets full history). For VOLATILE, the first SN not
    /// yet sent at match time (firstUnsentSnLocked): late joiners skip
    /// historical data, but get a coherent set still open whole.
    start_sn: SequenceNumber,
    /// Last accepted ACKNACK count for stale-submessage suppression (§8.3.7.1).
    /// Null until the first ACKNACK that causes a retransmit is accepted.
    /// Updated only when data or a trailing HB is actually sent; this lets a
    /// reader that repeats the same count (to probe availability) keep getting
    /// processed until our reply is successfully delivered.
    last_ack_nack_count: ?i32,
    /// Last accepted NACK_FRAG count for stale-submessage suppression (§8.3.8.12).
    /// Null until the first NACK_FRAG from this reader is accepted.
    last_nack_frag_count: ?i32,
    /// Hold live DATA until the reader acknowledges or the cache evicts
    /// its history. Most readers must acknowledge with Final clear to give
    /// RTI Connext time to flush its durability buffer.
    /// A BEST_EFFORT proxy holds live DATA only while sending the replay.
    suppress_live_data: bool,
    /// Last SN of the history at match time. A coherent set still open
    /// then lies above this floor and is excluded from replay.
    history_floor_sn: SequenceNumber,
    /// Only for zzdds built-in readers. Other peers can still be flushing
    /// their durability buffers after a final ACKNACK covering the floor.
    final_ack_completes_replay: bool = false,
    /// Non-zero while a liveness probe is active for this reader proxy.
    /// Monotonic deadline (ns): if no ACKNACK arrives before this time, the
    /// heartbeat thread fires the probe-result callback (checkProbeDeadlines).
    /// Cleared immediately on any incoming ACKNACK (reader is alive).
    probe_deadline_ns: i64,
    /// firstSN of the first Heartbeat actually sent to this proxy (set once,
    /// at match time, in `addMatchedReader`/`replayHistoryToProxyLocked`).
    /// Null until that first Heartbeat is sent. Used as the correlation floor
    /// for `protocol_ready`: a RELIABLE proxy is considered protocol-ready once
    /// an AckNack's `nack_set.base` (next-expected SN) reaches this floor,
    /// proving the reader has processed the initial Heartbeat handshake (not
    /// just SEDP discovery). Deliberately `base`, not `highest_sn`: for an
    /// empty-cache writer the floor is 1 (empty-HB convention), which
    /// `highest_sn` can never reach.
    first_sent_hb_first_sn: ?SequenceNumber = null,
    /// True once this proxy has completed the RELIABLE readiness handshake
    /// (or, for BEST_EFFORT proxies, immediately at match — no handshake
    /// exists). Sticky: never cleared by a later stale/duplicate AckNack.
    /// Drives the `on_reliable_reader_ready` extended listener callback.
    protocol_ready: bool = false,
    /// True when this specific reader requested TRANSIENT_LOCAL+ durability
    /// and therefore wants historical replay. A reader requesting VOLATILE
    /// never wants replay regardless of what durability the writer offers
    /// (DDS DURABILITY §2.2.3.4), so it must not be held in
    /// `suppress_live_data` waiting for an ACKNACK it has no reason to send.
    /// Defaults to true so existing callers that don't track per-reader
    /// durability keep today's behavior.
    wants_replay: bool = true,
    /// See protocol.MatchedReaderInfo.needs_pid_coherent_set_marker. Set from
    /// vtAddMatchedReader; defaults to false (Example 3, the smaller spec-legal
    /// end-of-coherent-set form) for readers with no known quirk.
    needs_pid_coherent_set_marker: bool = false,
    /// True when this proxy represents the reader's OWN local participant --
    /// i.e. it exists only to bootstrap same-participant builtin-endpoint
    /// matching (see combined.zig's `self_data` call), not a genuinely remote
    /// reader reachable over a lossy network. Set by BuiltinPair.matchRemote.
    /// Excludes this proxy from the periodic heartbeat thread's keepalive
    /// sends and from liveness probing (see sendHeartbeat/beginProbe): RTPS's
    /// HEARTBEAT/ACKNACK retry protocol exists to recover from real media
    /// loss, which a same-process match can't suffer from -- without this,
    /// the writer would re-offer/probe its own port, pointlessly, forever.
    is_local: bool = false,
    /// Sum of transport.connectionGeneration() across this proxy's effective
    /// locators, as of the last time we replayed to it (at match, or on a
    /// detected reconnect). UDP/connectionless locators always report
    /// generation 0, so this stays 0 and is never acted on for them. Checked
    /// periodically from the heartbeat thread — see checkConnectionGenerations.
    last_seen_connection_generation: u32 = 0,
    /// The SNs the last ACKNACK from this reader drew a repair of, and when.
    /// A NACK of one of them again within `NACK_SUPPRESSION_NS`, before the
    /// reader acknowledges anything more, is not answered (RTPS 2.5 §8.4.7.1
    /// nackSuppressionDuration): the reader hears
    /// the periodic HEARTBEAT and NACKs again. Without it, a sample lost on
    /// every send would draw a repair, a HEARTBEAT and a NACK each round trip.
    last_repair: ?Repair = null,
    /// Set when replayHistoryToProxyUnlocked's BEST_EFFORT branch couldn't
    /// build its unlocked-send snapshot (OOM) and had to stop the history
    /// replay -- this proxy's only history-delivery path, since BEST_EFFORT
    /// never ACKNACKs. Live data to the proxy stays held until the retry, so
    /// the history still arrives ahead of it. Retried on the next heartbeat-thread
    /// tick (see checkConnectionGenerations) rather than left permanently
    /// lost: the retry reuses the same deadlock-safe unlocked replay path,
    /// just re-invoked later once the transient OOM has likely cleared
    /// (Greptile PR #64 review: the original log-and-skip-forever behavior
    /// was correctness-safe re: deadlock but silently dropped delivery with
    /// no recovery path at all, unlike every other OOM-fallback in this file
    /// where the change stays durably in self.cache for RELIABLE proxies to
    /// recover via HEARTBEAT/ACKNACK).
    pending_replay_retry: bool = false,
    /// First SN this proxy has not been sent because a send to it would
    /// block, while the writer waits for the transport's output; null
    /// otherwise. Live data to it is held, and it is sent from here on in SN
    /// order once output is ready (StatefulWriter.resumeHeldLocked), so
    /// a full send buffer delays its data rather than losing it
    /// (docs/design/concurrency/transport-adapters.md#output-submission).
    unsent_from_sn: ?SequenceNumber = null,
    /// When `unsent_from_sn` is a fragmented sample a best-effort reader was
    /// sent part of: the first fragment it was not sent, where its resume
    /// carries on. 1 otherwise.
    unsent_frag: u32 = 1,
    /// The first SN of a send to this proxy under way with the writer's `mu`
    /// released, while the writer holds readers (`resume_held`); null
    /// otherwise. Nothing else is sent to it meanwhile, so nothing overtakes
    /// that send, and its changes stay in the history in case it would block
    /// (StatefulWriter.deferToSenderLocked, trimAckedLocked).
    sending_sn: ?SequenceNumber = null,
    /// Which match of `guid` this is (ReaderMatch): given by
    /// addOrRefreshMatchedReaderWith, kept by a lease refresh.
    match_id: u64 = 0,
    /// Every locator selected for it belongs to a transport that reports its
    /// losses (`Transport.reportsLoss`: shared memory, TCP). Then the writer
    /// sends it no HEARTBEAT after each sample, and the periodic one only
    /// while it owes an acknowledgment
    /// (docs/design/reliability-over-reliable-transports.md). Set with its
    /// locators.
    reports_loss: bool = false,
    /// The last SN sent to it as live data, or its replay's last: a live
    /// sample that doesn't follow it gets a HEARTBEAT even on a
    /// loss-reporting path, so the reader learns of the SNs between.
    last_live_sn: SequenceNumber = 0,
    /// A HEARTBEAT asking for its acknowledgment went to it, on demand
    /// (solicitAckLocked) or periodic, and no ACKNACK has answered it: an
    /// on-demand one waits for the answer or the next tick.
    solicited: bool = false,
    /// It is to be asked for its acknowledgment once output is ready: it
    /// was held when asked, or the HEARTBEAT asking would have blocked
    /// (StatefulWriter.oweAskLocked). Lost to a full socket, that HEARTBEAT
    /// would leave it `solicited` with nothing to answer until the tick.
    ask_owed: bool = false,
    /// An ACKNACK from it has been answered with a HEARTBEAT naming it,
    /// sent: one whose send would have blocked doesn't count.
    /// Its ACKNACK shows it has matched this writer, so that HEARTBEAT
    /// isn't ignored, as the one sent at the match may have been: on a
    /// loss-reporting path, the reader is ready (on_reliable_writer_ready)
    /// once it arrives, and until then the periodic HEARTBEAT keeps going.
    heard: bool = false,
    /// Payload bytes sent it live since it last acknowledged or was asked
    /// to: past ACK_SOLICIT_BYTES the writer asks (solicitIfHalfFullLocked).
    unasked_bytes: usize = 0,
    /// The largest payload sent it as one DATA, and the fragment size of a
    /// larger one, for its path (StatefulWriter.setPathLocked); null: the
    /// writer's `frag_size` for both, as over UDP.
    whole_max: ?usize = null,
    frag_size: ?u16 = null,
    /// The largest payload its path's messages hold (setPathLocked): a
    /// dispose or unregister goes whole up to it (fragmentsFor).
    path_room: usize = max_path_room,
    /// Its path reports its losses and holds back what it has no room for
    /// yet (TCP: Transport.blocksWhenFull): it is sent every fragment of a
    /// sample at once, and no HEARTBEAT_FRAG. Over a path that drops what it
    /// has no room for (a shared-memory lane), fragment 1 and a
    /// HEARTBEAT_FRAG, and NACK_FRAG for the rest, as over UDP: a burst
    /// larger than the lane would only be dropped.
    bursts: bool = false,
    /// A live sample sent it since its last was lost at it, as its transport
    /// reported (a full shared-memory lane): the next one gets a HEARTBEAT
    /// (StatefulWriter.trailingHeartbeatLocked).
    live_lost: bool = false,

    pub fn init(
        alloc: std.mem.Allocator,
        guid: Guid,
        unicast_locators: []const Locator,
        multicast_locators: []const Locator,
        expects_inline_qos: bool,
        reliable: bool,
    ) !ReaderProxy {
        var self = ReaderProxy{
            .guid = guid,
            .unicast_locators = .empty,
            .multicast_locators = .empty,
            .selected_locators = .empty,
            .expects_inline_qos = expects_inline_qos,
            .reliable = reliable,
            .highest_acked_sn = 0,
            .start_sn = 1,
            .last_ack_nack_count = null,
            .last_nack_frag_count = null,
            .suppress_live_data = false,
            .history_floor_sn = 0,
            .probe_deadline_ns = 0,
        };
        try self.unicast_locators.appendSlice(alloc, unicast_locators);
        errdefer self.unicast_locators.deinit(alloc);
        try self.multicast_locators.appendSlice(alloc, multicast_locators);
        errdefer self.multicast_locators.deinit(alloc);
        // Selection failure must not fail proxy construction — fall back to
        // an empty selected_locators (effectiveLocators() then returns
        // nothing, which every call site already handles gracefully).
        locator_selector.selectInto(&self.selected_locators, alloc, self.unicast_locators.items, self.multicast_locators.items) catch {};
        return self;
    }

    pub fn deinit(self: *ReaderProxy, alloc: std.mem.Allocator) void {
        self.unicast_locators.deinit(alloc);
        self.multicast_locators.deinit(alloc);
        self.selected_locators.deinit(alloc);
    }

    /// Primary locator for sending: first unicast, else first multicast.
    pub fn primaryLocator(self: *const ReaderProxy) ?Locator {
        if (self.unicast_locators.items.len > 0) return self.unicast_locators.items[0];
        if (self.multicast_locators.items.len > 0) return self.multicast_locators.items[0];
        return null;
    }

    /// Ranked subset of locators to deliver to — see transport.locator_selector.
    /// Cached at construction/lease-refresh time; O(1) per call. Prefers the
    /// best-reachability-tier, single address family among unicast_locators
    /// (falling back to multicast_locators when unicast is empty), while still
    /// delivering to every distinct locator tied at that best tier/family (e.g.
    /// a peer advertising both a VPN and a LAN address on the same family).
    pub fn match(self: *const ReaderProxy) ReaderMatch {
        return .{ .guid = self.guid, .id = self.match_id };
    }

    pub fn effectiveLocators(self: *const ReaderProxy) []const Locator {
        return self.selected_locators.items;
    }
};

// ── StatefulWriter ────────────────────────────────────────────────────────────

/// An end-of-coherent-set marker (RTPS 2.5 §8.7.6): a DATA without a payload
/// that ends this writer's part of a coherent set.  The writer keeps it like a
/// cached sample, so a reader that missed it gets it again on NACK or replay
/// instead of a GAP, which would leave that reader unable to tell whether the
/// set is complete.  §8.7.6 keeps an End Coherent Set sample until every
/// sample of its set is gone from the writer's cache; retireEndMarkersLocked
/// also waits for every reliable reader to acknowledge it.
pub const EndMarker = struct {
    sn: SequenceNumber,
    /// This writer's samples in the set: [first_sn, last_sn].  Empty
    /// (first_sn > last_sn) for a GROUP writer that wrote nothing in the set.
    first_sn: SequenceNumber,
    last_sn: SequenceNumber,
    /// GROUP scope (an End Coherent Set marker): the marker's
    /// PID_GROUP_SEQ_NUM, PID_GROUP_COHERENT_SET and PID_WRITER_GROUP_INFO.
    group: ?history_mod.GroupCoherentSet = null,

    /// The marker's DATA submessage for one reader.  It has no PID_COHERENT_SET
    /// (RTPS 2.5 §9.6.4.2 Table 9.22), except that a TOPIC/INSTANCE-scope marker
    /// gets PID_COHERENT_SET=SEQUENCENUMBER_UNKNOWN for readers whose vendor
    /// rejects a DATA with neither payload nor inline QoS (see
    /// header_mod.needsPidCoherentSetMarker).  A GROUP End Coherent Set marker
    /// always carries inline QoS (§8.7.6), so it never needs it.
    pub fn dataParams(
        self: EndMarker,
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        needs_pid_coherent_set_marker: bool,
    ) msg.builder.MessageBuilder.DataParams {
        return .{
            .reader_entity_id = reader_entity_id,
            .writer_entity_id = writer_entity_id,
            .writer_sn = self.sn,
            .no_payload = true,
            .coherent_set_sn = if (needs_pid_coherent_set_marker and self.group == null) sn_mod.SEQUENCENUMBER_UNKNOWN else null,
            .group_seq_num = if (self.group) |g| g.end_gsn else null,
            .group_coherent_sn = if (self.group) |g| g.first_gsn else null,
            .writer_group_info = if (self.group) |g| g.writer_group_info else null,
        };
    }
};

/// A replay snapshot entry (see replayHistoryToProxyUnlocked) for a retained
/// end marker.
fn markerSnapshot(comptime Snapshot: type, m: EndMarker) Snapshot {
    return .{
        .payload = .empty,
        .sn = m.sn,
        .key_hash = std.mem.zeroes([16]u8),
        .kind = .alive,
        .source_timestamp = .{ .seconds = 0, .fraction = 0 },
        .coherent_set_sn = null,
        .group_seq_num = null,
        .group_coherent_sn = null,
        .writer_group_info = null,
        .marker = m,
    };
}

/// Upper bound on retained end markers whose sets have left the cache and
/// which wait only for every reliable reader's acknowledgement; this keeps a
/// reader that never acknowledges from growing the list without bound.  A
/// reader that misses a marker dropped this way gets a GAP for it and
/// discards that set.  A marker whose set is still cached is never dropped:
/// a reader the set is replayed to needs it, and the cache bounds those.
pub const MAX_END_MARKERS: usize = 1024;

/// Upper bound on the catch-up rounds of a BEST_EFFORT history replay (see
/// replayHistoryToProxyUnlocked): each round sends what was published while
/// the previous one went out.  The history retained when the replay starts
/// is not counted against it.
pub const MAX_BEST_EFFORT_REPLAY_ROUNDS: usize = 16;

/// Reliable writer with per-reader ACK tracking.
/// Typical use: SEDP publications/subscriptions announcements, user data.
///
/// Thread-safe: all public methods lock `mu`.
pub const StatefulWriter = struct {
    alloc: std.mem.Allocator,
    guid: Guid,
    transport: Transport,
    cache: HistoryCache,
    reader_proxies: std.ArrayListUnmanaged(ReaderProxy),
    /// Entity ID used in DATA/HEARTBEAT submessages as reader entity ID.
    reader_entity_id: EntityId,
    mu: mutex_mod.Mutex,
    ack_cond: condvar_mod.Condvar,
    /// Monotonically increasing count for HEARTBEAT / HEARTBEAT_FRAG submessages.
    hb_count: i32,
    tracer: trace.Tracer,
    /// Fragment size in bytes. Payloads larger than this are sent as DATA_FRAG
    /// submessages. Configured per writer; fixed for the writer's lifetime.
    frag_size: u16,
    /// Optional cap on matched remote readers (0 = unlimited).
    max_matched_readers: u32 = 0,
    /// When true, replay history cache to newly matched readers (TRANSIENT_LOCAL
    /// and above). When false (VOLATILE), skip replay — late joiners only receive
    /// data written after they matched.
    replay_on_match: bool,
    /// Set by `stopHeartbeat`: nothing arms the periodic HEARTBEAT after.
    hb_stopping: std.atomic.Value(bool),
    /// Combined discovery supplies a shared periodic timer. Other writers
    /// use hb_timer in their own context. Both modes use hb_ctx for resume.
    /// mu guards hb_armed and shared_heartbeat.
    runtime: ?*runtime_mod.Runtime = null,
    hb_ctx: runtime_mod.Context = undefined,
    hb_timer: runtime_mod.Timer = undefined,
    hb_latch: CloseLatch = .{},
    hb_armed: bool = false,
    shared_heartbeat: bool = false,
    /// For two writers matched for the same lifetime. Set before matching
    /// and drain this writer's timer before freeing its companion.
    heartbeat_companion: ?*StatefulWriter = null,

    /// With a runtime whose transport reports writability: a proxy whose
    /// send would block is held (ReaderProxy.unsent_from_sn) rather than
    /// losing the data, and `resume_timer` sends it what it was not sent
    /// once `writable_waiter` reports the output ready. Set once, with
    /// `runtime`; the timer fires in `hb_ctx`.
    resume_held: bool = false,
    resume_timer: runtime_mod.Timer = undefined,
    writable_waiter: WritableWaiter = .{ .on_writable = onWritable },
    /// The last ReaderProxy.match_id given. Guarded by `mu`.
    last_match_id: u64 = 0,
    /// The acknowledgment waits this writer has still to settle
    /// (`beginAckWait`). Guarded by `mu`, as is `ack_waits_closed`, set by
    /// `closeAckWaits`.
    ack_waits: std.ArrayListUnmanaged(*ack_wait.Capture) = .empty,
    ack_waits_closed: bool = false,
    /// RESOURCE_LIMITS for `admitWrite`, set once before any write
    /// (`setWriteLimits`); 0 is no limit.
    write_limits: WriteLimits = .{},
    /// Writes admitted or waiting for room, oldest first (`admitWrite`),
    /// and whether `closeWrites` has run. Guarded by `mu`.
    admissions: std.ArrayListUnmanaged(*WriteAdmission) = .empty,
    writes_closed: bool = false,
    /// The last sequence number `write` or `writeReserved` committed: what
    /// an acknowledgment wait covers. Not `cache.next_sn - 1`, which a
    /// write that failed may have taken. Guarded by `mu`.
    last_committed_sn: SequenceNumber = 0,
    /// When true, write() defers DATA sends and accumulates SNs in
    /// coherent_pending_sns.  Cleared by endCoherentSet().
    coherent_active: bool,
    /// SNs written since the last beginCoherentSet() call; flushed in endCoherentSet().
    coherent_pending_sns: std.ArrayListUnmanaged(SequenceNumber),
    /// Index into coherent_pending_sns where the actual coherent window begins.
    /// Non-zero only when suspend_publications was active before begin_coherent_changes:
    /// items [0..coherent_window_start) were written during suspension and are flushed
    /// without coherent QoS; items [coherent_window_start..) are the true coherent set.
    coherent_window_start: usize,
    /// Highest SN actually delivered to readers via sendChangeToAllLocked (i.e. sent
    /// on the wire, not merely buffered in coherent_pending_sns).  Used to cap the
    /// background heartbeat's last_sn during coherent-set buffering so that the HB
    /// does not advertise unsent SNs, which readers would then NACK.
    last_flushed_sn: SequenceNumber,
    /// Per-publisher group sequence number counter (starts at 0; first emitted GSN = 1).
    /// Incremented by N after each group coherent set of N samples is flushed.
    group_seq_num_counter: i64,
    /// Opt in before attaching the runtime. Built-in writers can advertise
    /// an acknowledged range without asking every idle reader to reply.
    final_when_idle: bool = false,
    /// Drop each change once every reliable reader has acknowledged it: set
    /// for a RELIABLE VOLATILE writer, which replays nothing to readers
    /// matched later, so acknowledged changes only take RESOURCE_LIMITS space
    /// (the DDS HISTORY QoS). Set once, before any reader matches.
    drop_acked: bool = false,
    /// Highest SN dropped as acknowledged; guarded by `mu`. With an empty
    /// cache, HEARTBEATs announce up to it.
    trimmed_through: SequenceNumber = 0,
    /// End marker allocated by endCoherentSet(defer_eoc=true) whose DATA the
    /// publisher has yet to send (takeEOCProxyInfos/sendCombinedEOCData).
    /// Cleared by flushGroupEOCHBOnly().
    pending_eoc_sn: ?SequenceNumber,
    /// End-of-coherent-set markers this writer still answers NACKs and replays
    /// with, oldest first (see EndMarker).
    end_markers: std.ArrayListUnmanaged(EndMarker),
    /// Optional callback fired when a liveness probe resolves.
    /// Called with (ctx, prefix, alive): alive=true means an ACKNACK was received;
    /// alive=false means the probe deadline expired and the proxy was removed.
    probe_result_fn: ?*const fn (*anyopaque, GuidPrefix, bool) void,
    probe_result_ctx: ?*anyopaque,
    /// Optional callback fired when a reader proxy's `protocol_ready` state
    /// transitions. Called with (ctx, guid, ready): ready=true when the
    /// RELIABLE handshake completes (or immediately at match for BEST_EFFORT);
    /// ready=false when the proxy is removed after having been ready.
    protocol_ready_fn: ?*const fn (*anyopaque, Guid, bool) void,
    protocol_ready_ctx: ?*anyopaque,
    /// PID_LIFESPAN QoS, sent as inline QoS on every alive DATA submessage (not just
    /// via SEDP writer announcement) — some readers only apply lifespan-based expiry
    /// to samples that carry it inline. null = no lifespan configured.
    lifespan: ?time_mod.RtpsDuration,
    /// True when this writer's topic type is keyed. Keyed writers emit inline
    /// PID_KEY_HASH on *every* DATA/DATA_FRAG (RTPS §8.7.9 SHOULD) — including
    /// when the hash is all-zeros (a zero-valued key), so a subscriber never has
    /// to reconstruct a per-instance hash from the payload. Non-keyed writers
    /// leave it false and only ever send a non-zero hash (they never have one).
    /// Set once at creation via `setKeyed`, before any reader match; read
    /// without the lock, like `guid`.
    keyed: bool,
    /// The participant's shared-memory segment, which loans payloads and
    /// lends them to same-host readers by reference
    /// (docs/design/shmem-payload-segments.md). Set once, before any match,
    /// by `setLender`.
    lender: ?Lender = null,

    const Self = @This();

    /// Interval between periodic HEARTBEAT probes.
    const HB_INTERVAL_MS: u64 = 200;
    pub const HB_INTERVAL_NS: i64 = HB_INTERVAL_MS * std.time.ns_per_ms;
    /// How long a repair to a reader stands before the same SNs are repaired
    /// to it again: one heartbeat period, so a sample lost on every send is
    /// repaired about once per period.
    pub const NACK_SUPPRESSION_NS: i64 = HB_INTERVAL_NS;

    pub fn init(
        alloc: std.mem.Allocator,
        guid: Guid,
        transport: Transport,
        cache_kind: history_mod.HistoryKind,
        cache_depth: u32,
        reader_entity_id: EntityId,
        frag_size: u16,
        replay_on_match: bool,
    ) !*Self {
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .guid = guid,
            .transport = transport,
            .cache = HistoryCache.init(alloc, cache_kind, cache_depth),
            .reader_proxies = .empty,
            .reader_entity_id = reader_entity_id,
            .mu = .{},
            .ack_cond = .{},
            .hb_count = 0,
            .tracer = trace.Tracer.noop(),
            .frag_size = frag_size,
            .replay_on_match = replay_on_match,
            .hb_stopping = std.atomic.Value(bool).init(false),
            .coherent_active = false,
            .coherent_pending_sns = .empty,
            .coherent_window_start = 0,
            .last_flushed_sn = 0,
            .group_seq_num_counter = 0,
            .pending_eoc_sn = null,
            .end_markers = .empty,
            .probe_result_fn = null,
            .probe_result_ctx = null,
            .protocol_ready_fn = null,
            .protocol_ready_ctx = null,
            .lifespan = null,
            .keyed = false,
        };
        return self;
    }

    /// Mark this writer's topic type as keyed. Call once, right after `init`,
    /// before any reader proxy is added.
    pub fn setKeyed(self: *Self, keyed: bool) void {
        self.keyed = keyed;
    }

    /// Runs the periodic HEARTBEAT as a timer on `rt`, on its clock, instead
    /// of a thread. Call once, right after `init`, before any reader matches.
    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime) void {
        self.runtime = rt;
        // Only timer fires run here, with internal credit.
        self.hb_ctx = runtime_mod.Context.init(rt, 0);
        self.hb_ctx.on_closed = self.hb_latch.hook();
        self.hb_timer = runtime_mod.Timer.init(&self.hb_ctx, onHeartbeatTimer);
        self.resume_timer = runtime_mod.Timer.init(&self.hb_ctx, onResumeTimer);
        self.resume_held = self.transport.canNotifyWritable();
    }

    /// Before matching two writers with one fixed route and lifetime.
    /// The owner must stop this writer before releasing the companion.
    pub fn pairHeartbeats(self: *Self, companion: *Self) void {
        companion.useSharedHeartbeat();
        self.heartbeat_companion = companion;
    }

    /// Combined discovery drives these writers together. The resume timer
    /// remains writer-local. Switch before discovery starts matching peers.
    pub fn useSharedHeartbeat(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.shared_heartbeat = true;
        if (self.hb_armed) self.runtime.?.cancelTimer(&self.hb_timer);
        self.hb_armed = false;
    }

    /// Arms the heartbeat timer if a reliable reader is matched and it is not
    /// armed already. Caller holds `mu`.
    fn armHeartbeatLocked(self: *Self, now_ns: i64) void {
        if (self.shared_heartbeat or self.hb_armed or self.hb_stopping.load(.acquire)) return;
        if (!self.hasReliableProxyLocked()) return;
        self.hb_armed = self.runtime.?.armTimer(&self.hb_timer, now_ns + HB_INTERVAL_NS);
    }

    fn hasReliableProxyLocked(self: *const Self) bool {
        for (self.reader_proxies.items) |rp| if (rp.reliable) return true;
        return false;
    }

    /// Advertises the range so readers can NACK and recover anything
    /// dropped, reports expired probes and repairs reconnected streams.
    /// Re-arms itself while a reliable reader remains; recurrence stops once
    /// the runtime retires.
    fn onHeartbeatTimer(t: *runtime_mod.Timer, turn: *runtime_mod.Turn) void {
        const self: *Self = @fieldParentPtr("hb_timer", t);
        if (self.heartbeat_companion) |other| {
            var slot: HeartbeatBatch.Single = .{};
            var batch = HeartbeatBatch{ .alloc = self.alloc, .transport = self.transport, .single = &slot };
            self.collectPeriodicHeartbeats(&batch);
            other.collectPeriodicHeartbeats(&batch);
            batch.flush();
            other.checkProbeDeadlines();
            other.checkConnectionGenerations();
        } else {
            self.sendPeriodicHeartbeat();
        }
        self.checkProbeDeadlines();
        self.checkConnectionGenerations();
        self.mu.lock();
        defer self.mu.unlock();
        self.hb_armed = false;
        self.armHeartbeatLocked(turn.now_ns);
    }

    /// Holds `rp`'s data from `sn` on, as a send of `sn` to it would block,
    /// and waits for the transport's output. With `resume_held` only. Caller
    /// holds `mu`.
    fn holdUnsentLocked(self: *Self, rp: *ReaderProxy, sn: SequenceNumber) void {
        std.debug.assert(self.resume_held);
        markUnsent(rp, sn);
        self.waitWritableLocked();
    }

    /// Lowers `rp`'s held start to `sn`. A new start begins at its first
    /// fragment.
    fn markUnsent(rp: *ReaderProxy, sn: SequenceNumber) void {
        const from = if (rp.unsent_from_sn) |cur| @min(cur, sn) else sn;
        if (rp.unsent_from_sn != from) rp.unsent_frag = 1;
        rp.unsent_from_sn = from;
    }

    /// Whether a send to `rp` is under way with `mu` released (`sending_sn`).
    /// Then `sn` is not sent to it now, which could overtake that send:
    /// `rp` is held from `sn`, and the sender resumes it once its send ends
    /// (endSendLocked). Caller holds `mu`.
    pub fn deferToSenderLocked(rp: *ReaderProxy, sn: SequenceNumber) bool {
        if (rp.sending_sn == null) return false;
        markUnsent(rp, sn);
        return true;
    }

    /// Ends a send of `sn` to `rp` made with `mu` released: holds it if the
    /// send would block, else resumes what was deferred to the send
    /// meanwhile. Caller holds `mu`.
    fn endSendLocked(self: *Self, rp: *ReaderProxy, sn: SequenceNumber, blocked: bool) void {
        rp.sending_sn = null;
        if (blocked) {
            self.holdUnsentLocked(rp, sn);
        } else if (rp.unsent_from_sn != null and !self.hb_stopping.load(.acquire)) {
            const rt = self.runtime.?;
            _ = rt.armTimerNoLater(&self.resume_timer, rt.clock.nowNs());
        }
    }

    /// Queues `writable_waiter`, unless stopping: stopHeartbeat cancels it
    /// once, under the same `mu`. Caller holds `mu`.
    fn waitWritableLocked(self: *Self) void {
        if (self.hb_stopping.load(.acquire)) return;
        self.transport.notifyWritable(&self.writable_waiter);
    }

    /// The transport may take output again: resume in this writer's context.
    /// Runs on whatever thread found the output ready, so it only arms the
    /// timer.
    fn onWritable(w: *WritableWaiter) void {
        const self: *Self = @fieldParentPtr("writable_waiter", w);
        const rt = self.runtime.?;
        _ = rt.armTimerNoLater(&self.resume_timer, rt.clock.nowNs());
    }

    fn onResumeTimer(t: *runtime_mod.Timer, turn: *runtime_mod.Turn) void {
        const self: *Self = @fieldParentPtr("resume_timer", t);
        self.mu.lock();
        defer self.mu.unlock();
        self.resumeHeldLocked(turn.now_ns);
    }

    /// Changes a resume turn sends before it yields to other work.
    const RESUME_BUDGET: usize = 64;

    /// Sends each held proxy what it was not sent, in SN order, and stops
    /// holding it once it has everything the live path has sent others. A
    /// proxy whose send would block again stays held, and the writer waits
    /// for output again. Past RESUME_BUDGET changes the turn ends and the
    /// timer runs again. Caller holds `mu`, which is released while sending.
    fn resumeHeldLocked(self: *Self, now_ns: i64) void {
        var budget = RESUME_BUDGET;
        var waiting = false;
        var i: usize = 0;
        while (i < self.reader_proxies.items.len) : (i += 1) {
            const m = self.reader_proxies.items[i].match();
            while (true) {
                // Re-found each batch: the send releases `mu`.
                const rp = self.findMatchLocked(m) orelse break;
                const from = rp.unsent_from_sn orelse {
                    // Not held, but asking it for its acknowledgment would
                    // have blocked: asked now.
                    if (rp.ask_owed) {
                        rp.ask_owed = false;
                        self.solicitAckLocked(rp);
                    }
                    break;
                };
                // A live send to it is under way: its end resumes it.
                if (rp.sending_sn != null) break;
                if (budget == 0) {
                    if (!self.hb_stopping.load(.acquire))
                        _ = self.runtime.?.armTimerNoLater(&self.resume_timer, now_ns);
                    self.trimAckedLocked();
                    return;
                }
                const batch = self.replayBatchUnlocked(rp, from - 1, budget) catch {
                    // Still held: the next heartbeat tick tries again.
                    if (!self.hb_stopping.load(.acquire))
                        _ = self.runtime.?.armTimerNoLater(&self.resume_timer, now_ns + HB_INTERVAL_NS);
                    log.rtps.warn("StatefulWriter({x}): OOM resuming a held reader -- retrying on the next heartbeat tick", .{
                        self.guid.entity_id.entity_key,
                    });
                    self.trimAckedLocked();
                    return;
                };
                const sent = batch orelse {
                    // Nothing left, and `mu` was not released. What would
                    // have asked it for its acknowledgment while it was
                    // held asks now.
                    rp.unsent_from_sn = null;
                    if (rp.ask_owed) {
                        rp.ask_owed = false;
                        self.solicitAckLocked(rp);
                    }
                    break;
                };
                const p = self.findMatchLocked(m) orelse break;
                budget -|= @max(1, sent.count);
                p.last_live_sn = @max(p.last_live_sn, sent.through);
                // A live send to it begun before it was held, which would
                // block too, may have lowered its start meanwhile.
                if (p.unsent_from_sn) |cur| {
                    if (cur == from) {
                        p.unsent_from_sn = sent.through + 1;
                        p.unsent_frag = sent.next_frag;
                    }
                }
                if (sent.blocked) {
                    self.waitWritableLocked();
                    waiting = true;
                    break;
                }
            }
        }
        // The list may have changed while `mu` was released, passing over a
        // held proxy. Output that becomes ready resumes every one; without
        // that wait, another turn does. One with a send under way is resumed
        // when that send ends (endSendLocked).
        if (!waiting and !self.hb_stopping.load(.acquire)) {
            for (self.reader_proxies.items) |rp| if (rp.unsent_from_sn != null and rp.sending_sn == null) {
                _ = self.runtime.?.armTimerNoLater(&self.resume_timer, now_ns);
                break;
            };
        }
        self.trimAckedLocked();
    }

    /// Payloads from now on come from `l` when it takes them, and go to
    /// same-host readers by reference when it lends them. Before any write
    /// or match.
    pub fn setLender(self: *Self, l: Lender) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.lender = l;
        self.cache.lender = l;
    }

    /// The reference to send `ch` to `rp` by, lent from the participant's
    /// segment; null to send its bytes. A reference goes to one shared-memory
    /// locator, and only for a sample. Under `mu`.
    fn lendLocked(self: *Self, rp: *const ReaderProxy, ch: *const CacheChange) ?PayloadRefParam {
        const l = self.lender orelse return null;
        if (ch.kind != .alive) return null;
        const locs = rp.effectiveLocators();
        if (locs.len != 1) return null;
        return l.lend(ch.payload(), &locs[0]);
    }

    /// Whether samples to `rp` may go by reference: it is reached through
    /// one shared-memory locator, and the writer has a segment. Then it
    /// needs no fragment layout primed. Under `mu`.
    fn byReferenceLocked(self: *const Self, rp: *const ReaderProxy) bool {
        if (self.lender == null) return false;
        const locs = rp.effectiveLocators();
        return locs.len == 1 and locs[0] == .shmem;
    }

    /// Sends `ch` to `rp` as a DATA carrying `ref`, under `mu`: a
    /// shared-memory send copies into a lane and never re-enters a reader.
    fn sendRefToProxyLocked(self: *Self, rp: *const ReaderProxy, ch: *const CacheChange, ref: PayloadRefParam, scratch: *[SCRATCH_SIZE]u8) bool {
        var b = MessageBuilder.init(scratch, self.guid.prefix);
        b.addInfoDst(rp.guid.prefix);
        b.addInfoTs(ch.source_timestamp);
        var params = changeDataParams(rp.guid.entity_id, self.guid.entity_id, self.keyed, self.lifespan, ch);
        params.payload_ref = ref;
        b.addData(params, &.{});
        return sendRefBuilder(self.transport, self.lender.?, &rp.effectiveLocators()[0], &b, ref);
    }

    pub fn setLifespan(self: *Self, ls: ?time_mod.RtpsDuration) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.lifespan = ls;
    }

    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
    }

    /// Register a callback that fires when a liveness probe resolves.
    /// Must be called before any reader proxies are added (before the HB thread starts).
    pub fn setProbeResult(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, GuidPrefix, bool) void,
    ) void {
        self.probe_result_fn = fn_ptr;
        self.probe_result_ctx = ctx;
    }

    /// Register a callback that fires when a reader proxy's protocol-ready
    /// state transitions. Safe to call concurrently with a live receive
    /// thread already dispatching into this writer (addMatchedReader/
    /// handleAckNack/removeMatchedReader capture protocol_ready_fn/ctx under
    /// self.mu before firing -- see their comments); no ordering requirement
    /// relative to when reader proxies are added.
    pub fn setProtocolReadyCallback(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, Guid, bool) void,
    ) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.protocol_ready_fn = fn_ptr;
        self.protocol_ready_ctx = ctx;
    }

    /// Start a liveness probe for all reader proxies matching `prefix`.
    /// The heartbeat thread will send periodic non-final HBs (as it already does)
    /// and report the probe failed if no ACKNACK arrives before `deadline_ns`
    /// (monotonic ns); see checkProbeDeadlines.
    pub fn beginProbe(self: *Self, prefix: GuidPrefix, deadline_ns: i64) void {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.reader_proxies.items) |*rp| {
            if (rp.guid.prefix.eql(prefix) and rp.reliable and !rp.is_local) {
                rp.probe_deadline_ns = deadline_ns;
            }
        }
    }

    /// Stop the periodic HEARTBEAT, without freeing anything else.
    /// Idempotent — safe to call more than once (e.g. once from a graceful
    /// `stop()` and again from `deinit()`).
    ///
    /// Callers that register `probe_result_fn`/`probe_result_ctx` pointing at
    /// an object they're about to tear down (e.g. a DomainParticipantImpl)
    /// MUST call this — or `deinit()` — before freeing that object: the
    /// heartbeat timer fires that callback on its own schedule and doesn't
    /// otherwise know the target is gone.
    pub fn stopHeartbeat(self: *Self) void {
        if (self.runtime) |rt| {
            // Under `mu`, so no arming site can re-arm after the cancel.
            self.mu.lock();
            const stopped = self.hb_stopping.swap(true, .acq_rel);
            self.hb_armed = false;
            self.mu.unlock();
            // A second call, from `deinit`, may come after the owner has
            // released the runtime, so it must not touch it.
            if (stopped) return;
            // Nothing queues the waiter again once stopping (waitWritableLocked),
            // and a resume it armed before this is cancelled with the timer.
            self.transport.cancelWritable(&self.writable_waiter);
            rt.cancelTimer(&self.resume_timer);
            rt.cancelTimer(&self.hb_timer);
            // A fire never runs code that deletes this writer.
            const closed = self.hb_latch.close(&self.hb_ctx, discardFire);
            std.debug.assert(closed);
            return;
        }
        self.hb_stopping.store(true, .release);
    }

    /// A queued fire is the timer's own embedded request: nothing to free.
    fn discardFire(_: *runtime_mod.Request) void {}

    pub fn deinit(self: *Self) void {
        self.stopHeartbeat();
        if (self.runtime != null) self.hb_ctx.deinit();
        for (self.reader_proxies.items) |*rp| rp.deinit(self.alloc);
        self.reader_proxies.deinit(self.alloc);
        std.debug.assert(self.ack_waits.items.len == 0);
        self.ack_waits.deinit(self.alloc);
        std.debug.assert(self.admissions.items.len == 0);
        self.admissions.deinit(self.alloc);
        self.coherent_pending_sns.deinit(self.alloc);
        self.end_markers.deinit(self.alloc);
        self.cache.deinit();
        self.mu.deinit();
        self.alloc.destroy(self);
    }

    /// Returns true when every RELIABLE reader proxy has cumulatively acked
    /// all changes up to and including `target_sn`.  BEST_EFFORT proxies are
    /// excluded since they never send AckNack.  Returns true immediately when
    /// there are no RELIABLE proxies or `target_sn` is 0.
    /// Caller must hold `mu`.
    fn allProxiesAckedLocked(self: *Self, target_sn: SequenceNumber) bool {
        if (target_sn == 0) return true;
        for (self.reader_proxies.items) |rp| {
            if (rp.reliable and rp.highest_acked_sn < target_sn) return false;
        }
        return true;
    }

    pub fn allProxiesAcked(self: *Self, target_sn: SequenceNumber) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.allProxiesAckedLocked(target_sn);
    }

    pub fn setWriteLimits(self: *Self, limits: WriteLimits) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.write_limits = limits;
    }

    /// Admits a write of a change of `adm.instance`: reserves room for it
    /// under the writer's RESOURCE_LIMITS, which `writeAdmitted` then uses
    /// or `releaseAdmission` gives back
    /// (docs/design/concurrency/architecture.md#resource-waits-and-reservations).
    /// With no room, a writer that `may_block` (RELIABLE) waits for up to
    /// `timeout_ns` (null: no limit) while readers acknowledge, the oldest
    /// waiter that has room going first; one that may not returns
    /// OutOfResources at once, as a RELIABLE one does when it cannot queue.
    /// Closed once `closeWrites` has run, before or during the wait. A write
    /// that has waited past its deadline times out rather than take room
    /// freed since; a zero timeout only checks. On a manual runtime, or a
    /// hosted one from one of its turns, the wait runs its internal work,
    /// on its clock.
    pub fn admitWrite(self: *Self, adm: *WriteAdmission, may_block: bool, timeout_ns: ?i64) error{ Timeout, OutOfResources, Closed }!void {
        const clock = self.admissionClock();
        const deadline_ns: ?i64 = if (timeout_ns) |t| clock.nowNs() +| t else null;
        self.mu.lock();
        defer self.mu.unlock();
        if (self.writes_closed) return error.Closed;
        self.admissions.ensureUnusedCapacity(self.alloc, 1) catch return error.OutOfResources;
        adm.held = false;
        adm.deadline_ns = if (may_block) deadline_ns else null;
        self.admissions.appendAssumeCapacity(adm);
        var waited = false;
        while (true) {
            if (self.writes_closed) {
                self.leaveLocked(adm);
                return error.Closed;
            }
            const now = clock.nowNs();
            const expired = if (deadline_ns) |dl| now >= dl else false;
            if ((!waited or !expired) and self.mayHoldLocked(adm, now)) {
                adm.held = true;
                return;
            }
            if (!may_block or expired) {
                self.leaveLocked(adm);
                return if (may_block) error.Timeout else error.OutOfResources;
            }
            waited = true;
            // Loss-reporting readers are asked for acknowledgments only when
            // the writer needs them, as it does now.
            self.solicitAcksLocked();
            if (self.runtime) |rt| if (rt.helpsHere()) {
                const Wait = struct {
                    writer: *Self,
                    adm: *const WriteAdmission,
                    fn done(w: *const @This()) bool {
                        w.writer.mu.lock();
                        defer w.writer.mu.unlock();
                        return w.writer.writes_closed or w.writer.mayHoldLocked(w.adm, w.writer.admissionClock().nowNs());
                    }
                };
                self.mu.unlock();
                _ = rt.helpUntil(deadline_ns, &Wait{ .writer = self, .adm = adm }, Wait.done);
                self.mu.lock();
                continue;
            };
            if (deadline_ns) |dl| {
                self.ack_cond.timedWaitNs(&self.mu, @intCast(dl - now)) catch {};
            } else {
                self.ack_cond.wait(&self.mu);
            }
        }
    }

    /// Gives back an admission `writeAdmitted` did not use.
    pub fn releaseAdmission(self: *Self, adm: *WriteAdmission) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.leaveLocked(adm);
    }

    /// Refuses every write from now on, and ends those waiting for room:
    /// the writer is closing. A write already admitted is refused when it
    /// commits (`writeAdmitted`).
    pub fn closeWrites(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.writes_closed = true;
        self.ack_cond.broadcast();
        if (self.runtime) |rt| rt.wakeHelpers();
    }

    /// Takes `adm` out of `admissions`; those behind it may now have room.
    fn leaveLocked(self: *Self, adm: *WriteAdmission) void {
        const i = std.mem.indexOfScalar(*WriteAdmission, self.admissions.items, adm).?;
        _ = self.admissions.orderedRemove(i);
        adm.held = false;
        self.ack_cond.broadcast();
        if (self.runtime) |rt| rt.wakeHelpers();
    }

    /// The clock admission deadlines are on: the runtime's, else monotonic.
    fn admissionClock(self: *const Self) time_mod.Clock {
        return if (self.runtime) |rt| rt.clock else time_mod.monotonicClock();
    }

    /// Whether `adm`, still waiting, may take room now (`now` on the
    /// writer's clock): there is room for it, and no waiter ahead of it
    /// both has room and is still within its deadline.
    fn mayHoldLocked(self: *Self, adm: *const WriteAdmission, now: i64) bool {
        for (self.admissions.items) |other| {
            if (other == adm) return self.hasRoomLocked(adm.instance);
            if (other.held) continue;
            if (other.deadline_ns) |dl| if (now >= dl) continue;
            if (self.hasRoomLocked(other.instance)) return false;
        }
        unreachable;
    }

    /// Whether a change of `instance` fits the RESOURCE_LIMITS, counting
    /// the room held for admitted writes. Under KEEP_LAST, a change that
    /// replaces its instance's oldest takes no room, whether it is this one
    /// or one held already.
    fn hasRoomLocked(self: *Self, instance: InstanceHandle) bool {
        const lim = self.write_limits;
        if (lim.max_samples == 0 and lim.max_samples_per_instance == 0) return true;
        const per_instance = self.instanceCountLocked(instance) + self.heldForLocked(instance);
        if (self.keepLastDepth()) |depth| if (per_instance >= depth) return true;
        if (lim.max_samples_per_instance > 0 and per_instance >= lim.max_samples_per_instance) return false;
        if (lim.max_samples > 0 and self.cache.len() + self.heldGrowthLocked() >= lim.max_samples) return false;
        return true;
    }

    fn keepLastDepth(self: *const Self) ?usize {
        return if (self.cache.kind == .keep_last and self.cache.depth > 0) self.cache.depth else null;
    }

    fn instanceCountLocked(self: *const Self, instance: InstanceHandle) usize {
        var n: usize = 0;
        for (self.cache.changes.items) |*ch| {
            if (std.mem.eql(u8, &ch.instance_handle, &instance)) n += 1;
        }
        return n;
    }

    fn heldForLocked(self: *const Self, instance: InstanceHandle) usize {
        var n: usize = 0;
        for (self.admissions.items) |a| {
            if (a.held and std.mem.eql(u8, &a.instance, &instance)) n += 1;
        }
        return n;
    }

    /// How much the held admissions will grow the history once they
    /// commit: under KEEP_LAST, each instance by no more than its room
    /// below the depth.
    fn heldGrowthLocked(self: *const Self) usize {
        const depth = self.keepLastDepth() orelse {
            var n: usize = 0;
            for (self.admissions.items) |a| n += @intFromBool(a.held);
            return n;
        };
        var growth: usize = 0;
        for (self.admissions.items, 0..) |a, i| {
            if (!a.held) continue;
            // Each instance once, at its first held admission.
            const seen = for (self.admissions.items[0..i]) |b| {
                if (b.held and std.mem.eql(u8, &b.instance, &a.instance)) break true;
            } else false;
            if (seen) continue;
            growth += @min(self.heldForLocked(a.instance), depth -| self.instanceCountLocked(a.instance));
        }
        return growth;
    }

    /// With `drop_acked`, drops the changes every reliable reader has
    /// acknowledged, never one not yet sent (the last flushed SN caps it: an
    /// open coherent set's changes; so does a held proxy, best effort too,
    /// which is still to be sent what it was not, and a send under way with
    /// `mu` released, which may yet hold its proxy). Caller must hold `mu`.
    fn trimAckedLocked(self: *Self) void {
        if (!self.drop_acked) return;
        var floor = self.last_flushed_sn;
        for (self.reader_proxies.items) |rp| {
            // A VOLATILE reader was owed nothing before it matched.
            if (rp.reliable) floor = @min(floor, @max(rp.highest_acked_sn, rp.start_sn - 1));
            if (rp.unsent_from_sn) |from| floor = @min(floor, from - 1);
            if (rp.sending_sn) |sn| floor = @min(floor, sn - 1);
        }
        if (floor <= self.trimmed_through) return;
        self.cache.removeWriterChangesUpTo(floor);
        self.trimmed_through = floor;
        // A write blocked on RESOURCE_LIMITS may proceed.
        self.ack_cond.broadcast();
        if (self.runtime) |rt| rt.wakeHelpers();
    }

    /// Begins `cap`, a writer's part of an acknowledgment wait: captures
    /// the last sequence number committed and the reliable readers that owe
    /// an acknowledgment of it, and keeps `cap` to settle once none does
    /// (docs/design/concurrency/operations.md#captured-acknowledgment-frontier).
    /// Settles it at once if none owes one, or if the writer has closed.
    /// `cap.waiter` must expect it; `endAckWait` ends it either way.
    pub fn beginAckWait(self: *Self, cap: *ack_wait.Capture) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.ack_waits_closed) return cap.waiter.settle(.part_failed);
        const target = self.last_committed_sn;
        var n: usize = 0;
        for (self.reader_proxies.items) |*rp| {
            if (owesAck(rp, target)) n += 1;
        }
        if (n == 0) return cap.waiter.satisfied();
        self.solicitAcksLocked();
        const readers = try self.alloc.alloc(ack_wait.Capture.Reader, n);
        errdefer self.alloc.free(readers);
        try self.ack_waits.append(self.alloc, cap);
        n = 0;
        for (self.reader_proxies.items) |*rp| {
            if (!owesAck(rp, target)) continue;
            readers[n] = .{ .guid = rp.guid, .match_id = rp.match_id };
            n += 1;
        }
        cap.target_sn = target;
        cap.readers = readers;
        cap.registered = true;
    }

    /// Ends `cap`, settled or not: the writer no longer settles it.
    pub fn endAckWait(self: *Self, cap: *ack_wait.Capture) void {
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (cap.registered) {
                const i = std.mem.indexOfScalar(*ack_wait.Capture, self.ack_waits.items, cap).?;
                _ = self.ack_waits.swapRemove(i);
                cap.registered = false;
            }
        }
        self.alloc.free(cap.readers);
        cap.readers = &.{};
    }

    /// Settles every acknowledgment wait not yet settled as the writer
    /// closes, before its readers go: none can then be acknowledged by
    /// their removal. A later `beginAckWait` settles at once.
    pub fn closeAckWaits(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.ack_waits_closed = true;
        for (self.ack_waits.items) |cap| {
            cap.registered = false;
            cap.waiter.settleFailure(.part_failed);
        }
        self.ack_waits.clearRetainingCapacity();
    }

    /// Whether `rp` owes an acknowledgment of the changes through `target`:
    /// a reliable reader that has not acknowledged them, and was matched in
    /// time to be sent them.
    fn owesAck(rp: *const ReaderProxy, target: SequenceNumber) bool {
        return rp.reliable and rp.highest_acked_sn < target and rp.start_sn <= target;
    }

    /// Settles the acknowledgment waits whose captured readers have each
    /// acknowledged, unmatched or matched again since: as acknowledged, or
    /// timed out once past their deadline. Caller must hold `mu`.
    fn settleAckWaitsLocked(self: *Self) void {
        var i = self.ack_waits.items.len;
        while (i > 0) {
            i -= 1;
            const cap = self.ack_waits.items[i];
            if (!self.capturedAckedLocked(cap)) continue;
            _ = self.ack_waits.swapRemove(i);
            cap.registered = false;
            if (cap.waiter.expired()) cap.waiter.settle(.timed_out) else cap.waiter.satisfied();
        }
    }

    /// Drops `rp`'s match from every acknowledgment wait, then settles
    /// those it was the last to owe. Caller must hold `mu`.
    fn retireFromAckWaitsLocked(self: *Self, rp: *const ReaderProxy) void {
        for (self.ack_waits.items) |cap| {
            for (cap.readers) |*r| {
                if (r.guid.eql(rp.guid) and r.match_id == rp.match_id) r.retired = true;
            }
        }
        self.settleAckWaitsLocked();
    }

    fn capturedAckedLocked(self: *Self, cap: *const ack_wait.Capture) bool {
        for (cap.readers) |r| {
            if (r.retired) continue;
            for (self.reader_proxies.items) |*rp| {
                if (!rp.guid.eql(r.guid)) continue;
                if (rp.match_id == r.match_id and owesAck(rp, cap.target_sn)) return false;
                break;
            }
        }
        return true;
    }

    /// Like addOrRefreshMatchedReader, for callers that don't need to know whether the
    /// match was new.
    pub fn addMatchedReader(self: *Self, proxy: ReaderProxy) !void {
        _ = try self.addOrRefreshMatchedReader(proxy);
    }

    /// addOrRefreshMatchedReaderWith, with nothing installed alongside: true
    /// when the reader is newly matched.
    pub fn addOrRefreshMatchedReader(self: *Self, proxy: ReaderProxy) !bool {
        return try self.addOrRefreshMatchedReaderWith(proxy, null) == .added;
    }

    /// Add a matched reader. When a proxy with the same GUID already exists,
    /// acts as a lease refresh: updates locators and metadata but preserves
    /// `highest_acked_sn` and `start_sn`.  History replay and heartbeats are
    /// skipped for re-matches; the periodic heartbeat thread will resync the
    /// reader at the next interval.
    ///
    /// For new readers: when `replay_on_match` is true (TRANSIENT_LOCAL+), the
    /// full history cache is replayed.  For VOLATILE writers `start_sn` is set to
    /// the first SN not yet sent so the reader only sees future data, and a
    /// Heartbeat is sent to communicate this range.
    ///
    /// With `commit`, the match is made only while `commit.is_current`, and
    /// `commit.install` runs with it, in the same critical section (see
    /// MatchCommit).
    pub fn addOrRefreshMatchedReaderWith(self: *Self, proxy: ReaderProxy, commit: ?MatchCommit) !MatchResult {
        self.mu.lock();
        if (commit) |c| if (!c.is_current(c.ctx)) {
            var discarded = proxy;
            discarded.deinit(self.alloc);
            self.mu.unlock();
            return .superseded;
        };
        for (self.reader_proxies.items) |*rp| {
            if (rp.guid.eql(proxy.guid)) {
                // Lease refresh: update locators/metadata, preserve ack state.
                // proxy.selected_locators was already computed against
                // proxy.unicast_locators/multicast_locators by ReaderProxy.init,
                // so it moves alongside them rather than being recomputed here.
                rp.unicast_locators.deinit(self.alloc);
                rp.multicast_locators.deinit(self.alloc);
                rp.selected_locators.deinit(self.alloc);
                rp.unicast_locators = proxy.unicast_locators;
                rp.multicast_locators = proxy.multicast_locators;
                rp.selected_locators = proxy.selected_locators;
                self.setPathLocked(rp);
                rp.reliable = proxy.reliable;
                // A reader no longer reliable owes no acknowledgment, even
                // made reliable again.
                if (!rp.reliable) self.retireFromAckWaitsLocked(rp);
                rp.expects_inline_qos = proxy.expects_inline_qos;
                rp.wants_replay = proxy.wants_replay;
                rp.final_ack_completes_replay = proxy.final_ack_completes_replay;
                rp.is_local = proxy.is_local;
                // Locators may have changed on this refresh, and — separately
                // — a reconnect may have happened since the last periodic
                // check. Route through the shared resync helper (not a plain
                // assignment): if the generation implied by the (possibly
                // new) locators differs from what we last recorded, this
                // replays before recording it, so a refresh landing between
                // two heartbeat-thread ticks can never silently "absorb" a
                // reconnect's generation bump without the corresponding
                // replay actually happening.
                self.resyncIfGenerationChangedLocked(rp);
                // Dispose the incoming proxy's empty locator lists.
                var discarded = proxy;
                discarded.unicast_locators = .empty;
                discarded.multicast_locators = .empty;
                discarded.selected_locators = .empty;
                discarded.deinit(self.alloc);
                if (commit) |c| c.install(c.ctx, false);
                self.mu.unlock();
                return .refreshed;
            }
        }
        if (self.max_matched_readers != 0 and self.reader_proxies.items.len >= self.max_matched_readers) {
            log.rtps.warn("StatefulWriter: matched reader cap ({d}) reached; ignoring new match", .{self.max_matched_readers});
            self.mu.unlock();
            return error.OutOfMemory;
        }
        self.reader_proxies.append(self.alloc, proxy) catch |err| {
            self.mu.unlock();
            return err;
        };
        if (commit) |c| c.install(c.ctx, true);
        const new_rp = &self.reader_proxies.items[self.reader_proxies.items.len - 1];
        self.last_match_id += 1;
        new_rp.match_id = self.last_match_id;
        new_rp.last_seen_connection_generation = self.connectionGenerationSumLocked(new_rp);
        self.setPathLocked(new_rp);
        // Live data to it carries on from here; history goes by replay.
        new_rp.last_live_sn = self.lastSentSnLocked();
        // Replay only applies when BOTH the writer offers TRANSIENT_LOCAL+ AND
        // this specific reader requested it. A VOLATILE-requesting reader has
        // no use for history and must not be held back waiting for an ACKNACK
        // it has no spec-driven reason to send.
        const should_replay = self.replay_on_match and new_rp.wants_replay;
        if (!should_replay) new_rp.start_sn = self.firstUnsentSnLocked();
        // Record the correlating floor for the RELIABLE readiness handshake,
        // matching whatever firstSN the HB sent below will actually carry (see
        // hbFirstSn). BEST_EFFORT proxies never ACKNACK, so there is no
        // handshake to wait for — they become ready immediately instead,
        // fired after mu is released below (never while holding it).
        new_rp.first_sent_hb_first_sn = hbFirstSn(self.firstAvailableSnLocked(), self.lastSentSnLocked(), new_rp.start_sn, null);
        const newly_ready_guid: ?Guid = blk: {
            if (!new_rp.reliable) {
                new_rp.protocol_ready = true;
                break :blk new_rp.guid;
            }
            break :blk null;
        };
        // Set suppress_live_data before replay so the flag is visible to any
        // write() that acquires mu after we release it.  The replay sends
        // directly to the proxy (not through sendChangeToAllLocked) so it is
        // unaffected by the flag itself.
        //
        // For a BEST_EFFORT reader, which never ACKNACKs, the replay itself
        // sets and clears the flag, holding live data only while the history
        // goes out (see replayHistoryToProxyUnlocked).
        //
        // History is what readers have already been sent.  A coherent set still
        // open now is not history: it reaches this reader at set end like any
        // live data (samples, end marker, HEARTBEAT), so the floor stops below
        // it, and with no committed sample below it there's nothing to protect.
        // Suppressing on it instead left this reader out of the set-end sends
        // and refused its NACKs (isCoherentPendingSn), so the set reached it
        // only through the periodic HEARTBEAT, a set late.
        const history_last = self.lastSentSnLocked();
        const cache_first = self.cache.minSn();
        if (new_rp.reliable and should_replay and cache_first > 0 and cache_first <= history_last) {
            new_rp.suppress_live_data = true;
            new_rp.history_floor_sn = history_last;
        }
        if (should_replay) self.replayHistoryToProxyUnlocked(new_rp) else if (new_rp.reliable) self.sendInitialHeartbeatUnlocked(new_rp);
        // Arm the periodic HEARTBEAT on the first matched reader so that
        // dropped DATA or HEARTBEAT packets can be recovered via NACK. A
        // writer without a runtime sends none: its owner drives it.
        if (self.runtime) |rt| self.armHeartbeatLocked(rt.clock.nowNs());
        // Captured under the lock, not re-read from self after unlocking --
        // setProtocolReadyCallback can run concurrently from another thread
        // (it takes the same lock), so self.protocol_ready_fn/ctx are only
        // well-defined to read while self.mu is held.
        const ready_fn = self.protocol_ready_fn;
        const ready_ctx = self.protocol_ready_ctx;
        self.mu.unlock();

        if (newly_ready_guid) |guid| {
            if (ready_fn) |f| f(ready_ctx.?, guid, true);
        }
        return .added;
    }

    /// Send all cached changes to a single reader proxy (called under mu).
    /// Sum of transport.connectionGeneration() across rp's effective locators.
    /// A sum rather than per-locator tracking: TCP proxies overwhelmingly have
    /// exactly one effective locator, and for the rare multi-homed case any
    /// single locator's generation changing is enough to want a resync — a sum
    /// detects that without needing a second per-locator array. UDP locators
    /// always report 0, so this is 0 (and never triggers a resync) whenever
    /// none of a proxy's locators are backed by a connection-oriented transport.
    fn connectionGenerationSumLocked(self: *Self, rp: *const ReaderProxy) u32 {
        var sum: u32 = 0;
        for (rp.effectiveLocators()) |loc| {
            sum +%= self.transport.connectionGeneration(&loc);
        }
        return sum;
    }

    /// Whether every locator selected for `rp` belongs to a transport that
    /// reports its losses (ReaderProxy.reports_loss).
    fn reportsLossLocked(self: *Self, rp: *const ReaderProxy) bool {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) return false;
        for (locs) |*loc| if (!self.transport.reportsLoss(loc)) return false;
        return true;
    }

    /// Room a message keeps beside a payload sent whole or a fragment: the
    /// RTPS header, INFO_DST, INFO_TS, the DATA or DATA_FRAG header and its
    /// inline QoS.
    const MESSAGE_HEADROOM: usize = 1024;
    /// The largest fragment on a loss-reporting path: a DATA_FRAG's length,
    /// 16 bits, still holds it with its header and inline QoS.
    const MAX_PATH_FRAGMENT: usize = 64 * 1024 - MESSAGE_HEADROOM;
    const MAX_PATH_ROOM = max_path_room;

    /// Sets what `rp`'s locators decide: whether its path reports its losses,
    /// and so the sizes it is sent samples at. A path whose transport's
    /// largest message leaves less room than the writer's `frag_size` (a
    /// UDP socket's send buffer, on some OSes) is sent fragments that fit
    /// it. Otherwise, a loss-reporting path takes samples whole up to that
    /// largest message; one that also holds back what it has no room for
    /// (ReaderProxy.bursts) takes fragments of up to MAX_PATH_FRAGMENT.
    /// Never less than the writer's `frag_size` but to fit
    /// (docs/design/reliability-over-reliable-transports.md, Fragments).
    fn setPathLocked(self: *Self, rp: *ReaderProxy) void {
        rp.reports_loss = self.reportsLossLocked(rp);
        rp.whole_max = null;
        rp.frag_size = null;
        rp.path_room = MAX_PATH_ROOM;
        rp.bursts = rp.reports_loss and for (rp.effectiveLocators()) |*loc| {
            if (!self.transport.blocksWhenFull(loc)) break false;
        } else true;
        var limit: usize = std.math.maxInt(usize);
        const bounded = for (rp.effectiveLocators()) |*loc| {
            limit = @min(limit, self.transport.maxMessage(loc) orelse break false);
        } else rp.effectiveLocators().len != 0;
        if (!bounded) return;
        const room = limit -| MESSAGE_HEADROOM;
        if (room == 0) return;
        rp.path_room = @min(room, MAX_PATH_ROOM);
        if (room < self.frag_size) {
            rp.whole_max = room;
            rp.frag_size = @intCast(room);
            return;
        }
        if (!rp.reports_loss or room == self.frag_size) return;
        rp.whole_max = room;
        // A path that drops what it has no room for keeps the writer's
        // fragments: a lane holds few larger ones, and each NACK_FRAG repairs
        // only what it holds.
        if (rp.bursts) rp.frag_size = @intCast(@min(room, MAX_PATH_FRAGMENT));
    }

    /// Whether `ch` goes to `rp` in DATA_FRAGs: an alive change past
    /// wholeMaxOf. A dispose or unregister goes whole while `rp`'s path
    /// holds it: its key-only payload is small, and a reader may keep only
    /// a DATA's PID_STATUS_INFO (as built-in readers keep only a DATA's
    /// origin version), though a zzdds reader keeps fragment 1's.
    fn fragmentsFor(self: *const Self, rp: *const ReaderProxy, ch: *const CacheChange) bool {
        if (ch.data.len <= self.wholeMaxOf(rp)) return false;
        return ch.kind == .alive or ch.data.len > rp.path_room;
    }

    /// The largest payload `rp` is sent as one DATA.
    fn wholeMaxOf(self: *const Self, rp: *const ReaderProxy) usize {
        return rp.whole_max orelse self.frag_size;
    }

    /// The fragment size of a payload `rp` is sent in DATA_FRAGs.
    fn fragSizeOf(self: *const Self, rp: *const ReaderProxy) usize {
        return rp.frag_size orelse self.frag_size;
    }

    /// Records a live send of `ch` to `rp`, and says whether a HEARTBEAT
    /// follows it: always, except to a loss-reporting reader when it
    /// follows the last SN it was sent. Caller holds `mu`.
    /// A send its transport reported lost at the reader wasn't sent: the
    /// next sample doesn't follow it (ReaderProxy.live_lost), so the reader
    /// NACKs what it lost at once rather than at the next tick.
    fn trailingHeartbeatLocked(rp: *ReaderProxy, ch: *const CacheChange) bool {
        const sn = ch.sequence_number;
        rp.unasked_bytes +|= ch.data.len;
        const follows = sn == rp.last_live_sn + 1 and !rp.live_lost;
        rp.last_live_sn = @max(rp.last_live_sn, sn);
        rp.live_lost = false;
        return !rp.reports_loss or !follows;
    }

    /// The changes `rp` has been sent and not acknowledged, counted from the
    /// first it was eligible for.
    fn unackedLocked(self: *Self, rp: *const ReaderProxy) SequenceNumber {
        const floor = @max(rp.highest_acked_sn, rp.start_sn - 1);
        return @max(0, self.lastSentSnLocked() - floor);
    }

    /// Sends `rp` a HEARTBEAT now, if the writer needs its acknowledgment
    /// sooner than the next periodic one would bring it: a loss-reporting
    /// reliable reader that owes one, not already sent such a HEARTBEAT
    /// still unanswered. Caller holds `mu`.
    fn solicitAckLocked(self: *Self, rp: *ReaderProxy) void {
        if (!rp.reliable or !rp.reports_loss or rp.solicited) return;
        if (rp.suppress_live_data or self.unackedLocked(rp) == 0) return;
        // Held: its socket was full a moment ago, and if it has acknowledged
        // all it was sent, the HEARTBEAT could announce nothing more and its
        // answer would draw another at once. The resume asks once the rest
        // is sent.
        if (rp.unsent_from_sn != null) return self.oweAskLocked(rp);
        rp.unasked_bytes = 0;
        if (!self.sendHeartbeatToProxyLocked(rp, false)) return self.oweAskLocked(rp);
        rp.solicited = true;
    }

    /// `rp` is asked for its acknowledgment once output is ready
    /// (ReaderProxy.ask_owed): by the resume, which runs then. Caller
    /// holds `mu`.
    fn oweAskLocked(self: *Self, rp: *ReaderProxy) void {
        rp.ask_owed = true;
        if (self.resume_held and rp.unsent_from_sn == null) self.waitWritableLocked();
    }

    /// solicitAckLocked for every reader: a write is waiting on
    /// acknowledgments. Caller holds `mu`.
    fn solicitAcksLocked(self: *Self) void {
        for (self.reader_proxies.items) |*rp| self.solicitAckLocked(rp);
    }

    /// Asks a loss-reporting reader for its acknowledgment once its
    /// unacknowledged changes reach half of what RESOURCE_LIMITS let the
    /// history hold, so a streaming writer is acknowledged before a write has
    /// to wait. A writer without limits never waits on acknowledgments, but
    /// holds what isn't acknowledged: it asks too once a reader has been sent
    /// ACK_SOLICIT_BYTES since it last acknowledged or was asked, so that
    /// what it holds stays small. Without that, a writer by reference holds
    /// a fresh segment chunk for every sample between ticks, and each write
    /// meets cold memory. Caller holds `mu`.
    fn solicitIfHalfFullLocked(self: *Self) void {
        const lim = self.write_limits;
        const limit: u32 = if (lim.max_samples == 0)
            lim.max_samples_per_instance
        else if (lim.max_samples_per_instance == 0)
            lim.max_samples
        else
            @min(lim.max_samples, lim.max_samples_per_instance);
        const half: SequenceNumber = if (limit == 0) std.math.maxInt(SequenceNumber) else @max(1, limit / 2);
        for (self.reader_proxies.items) |*rp| {
            if (rp.unasked_bytes >= ACK_SOLICIT_BYTES or self.unackedLocked(rp) >= half) self.solicitAckLocked(rp);
        }
    }

    /// Detect a transport-level reconnect (e.g. a TCP connection that dropped
    /// and re-established) for any matched reader proxy, and resync by
    /// replaying the current cache to it — the only correct fallback without
    /// AckNack-driven gap tracking, since the writer has no way to know
    /// exactly which samples (if any) were lost during the gap. Applies
    /// uniformly to RELIABLE and BEST_EFFORT proxies alike: RELIABLE proxies
    /// already self-heal via ordinary AckNack-driven retransmission (this
    /// just gets there faster), but BEST_EFFORT proxies have no other
    /// recovery path at all for data lost during a connection gap. Not gated
    /// on replay_on_match/wants_replay — those govern DURABILITY-driven
    /// late-join replay, a different concern from recovering an ongoing
    /// pairing's connection gap. Called periodically from the heartbeat timer
    /// (reuses that existing timer rather than adding a second one); a no-op
    /// for any proxy whose locators are all UDP, since connectionGeneration()
    /// is then always 0.
    ///
    /// Also retries any proxy's pending_replay_retry (set when
    /// replayHistoryToProxyUnlocked's BEST_EFFORT branch had to skip a
    /// newly-matched proxy's initial replay due to a transient allocation
    /// failure) — same periodic-timer reuse rationale, and clearing the
    /// flag optimistically before retrying (rather than requiring
    /// replayHistoryToProxyUnlocked's success path to do it) means a
    /// repeat failure simply re-sets it for the next tick.
    pub fn checkConnectionGenerations(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();

        // Collect the matches (not pointers) of proxies pending a replay retry
        // during this first, fully-locked pass -- resyncIfGenerationChangedLocked
        // never unlocks, so this loop itself is safe.
        var retry_buf: [16]ReaderMatch = undefined;
        var n_retry: usize = 0;
        for (self.reader_proxies.items) |*rp| {
            self.resyncIfGenerationChangedLocked(rp);
            if (rp.pending_replay_retry and n_retry < retry_buf.len) {
                rp.pending_replay_retry = false;
                retry_buf[n_retry] = rp.match();
                n_retry += 1;
            }
        }

        // Replay each pending-retry proxy by re-finding its match, not by
        // a pointer captured above: replayHistoryToProxyUnlocked releases
        // self.mu internally while sending, during which a concurrent
        // addMatchedReader could grow/reallocate self.reader_proxies and
        // invalidate any pointer taken before that window -- the same class
        // of stale-pointer-across-an-unlock hazard already fixed elsewhere
        // in this file (see sendChangeToAllLocked's matching comment on
        // ch_sn vs. re-dereferencing ch). Re-reading self.reader_proxies.items
        // fresh on every outer iteration (rather than once before the loop)
        // keeps each lookup valid against the array's current backing
        // storage; if a proxy disconnected during the unlocked window, it is
        // not found and is passed over, and a reader matched again since is
        // replayed to by its new match.
        for (retry_buf[0..n_retry]) |m| {
            if (self.findMatchLocked(m)) |rp| self.replayHistoryToProxyUnlocked(rp);
        }
    }

    /// If rp's connection generation has changed since we last recorded it,
    /// replay the cache to it and record the new value together, atomically
    /// from the caller's point of view. Shared by checkConnectionGenerations
    /// (the periodic heartbeat-thread check) and addMatchedReader's
    /// lease-refresh path — any code that touches last_seen_connection_generation
    /// must go through this, never assign it directly, or a refresh landing
    /// between two periodic checks could silently record a reconnect's new
    /// generation without ever having replayed for it (the gap this whole
    /// mechanism exists to close).
    fn resyncIfGenerationChangedLocked(self: *Self, rp: *ReaderProxy) void {
        const current = self.connectionGenerationSumLocked(rp);
        if (current != rp.last_seen_connection_generation) {
            rp.last_seen_connection_generation = current;
            self.replayHistoryToProxyLocked(rp);
        }
    }

    fn replayHistoryToProxyLocked(self: *Self, rp: *ReaderProxy) void {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) {
            log.rtps.debug("StatefulWriter({x}): replayHistory: no locator for proxy {x}", .{
                self.guid.entity_id.entity_key,
                rp.guid.entity_id.entity_key,
            });
            return;
        }
        log.rtps.debug("StatefulWriter({x}): replaying {} change(s) to {} locator(s) (proxy {x}|{x:0>2})", .{
            self.guid.entity_id.entity_key,
            self.cache.changes.items.len,
            locs.len,
            rp.guid.entity_id.entity_key,
            rp.guid.entity_id.entity_kind,
        });
        // Send HEARTBEAT before any DATA so the reader knows first_sn before
        // samples arrive. Without this, a reader that has not yet seen a heartbeat
        // from this writer may deliver the first DATA it receives immediately,
        // without knowing that earlier samples (e.g. SN=1) are expected.
        // BEST_EFFORT readers never AckNack; skip to avoid synchronous re-entry
        // deadlock when using in-process (MemoryTransport) delivery.
        if (rp.reliable) _ = self.sendHeartbeatToProxyLocked(rp, false);
        // Reliable readers use NACK-driven history delivery: the HB above
        // announces the range; the reader's NACK drives actual DATA sends.
        // Exception: for fragmented history, prime the reader with fragment 1
        // of the first fragmented change so it learns frag_size/data_size and
        // can immediately issue NACK_FRAG (~12ms) instead of waiting ~1.5s for
        // nackResponseDelay to fire a NON-FINAL ACKNACK with zero fragments.
        if (rp.reliable) {
            var scratch: [SCRATCH_SIZE]u8 = undefined;
            for (self.cache.changes.items) |*ch| {
                // A bursting path is repaired with every fragment.
                if (rp.bursts or !self.fragmentsFor(rp, ch) or self.byReferenceLocked(rp)) continue;
                self.hb_count += 1;
                _ = self.sendFrag1ToProxyLocked(rp, ch, self.hb_count, &scratch);
                break; // only the first fragmented change needs priming
            }
            return;
        }
        // While the writer holds readers, the history goes out as the
        // reader's resume, in SN order, so a send that would block (on a
        // connection still dialing, say) delays it rather than losing it.
        if (self.resume_held) {
            const first = self.firstAvailableSnLocked();
            if (first > 0) self.holdUnsentLocked(rp, first);
            return;
        }
        var scratch: [SCRATCH_SIZE]u8 = undefined;
        // Retained end markers go out in SN order with the samples, so a
        // replayed coherent set ends like a live one.
        var next_marker: usize = 0;
        for (self.cache.changes.items) |*ch| {
            while (next_marker < self.end_markers.items.len and
                self.end_markers.items[next_marker].sn < ch.sequence_number) : (next_marker += 1)
            {
                _ = self.sendEndMarkerToProxyLocked(rp, self.end_markers.items[next_marker], &scratch);
            }
            self.tracer.submit(.{ .send_data = .{
                .src_prefix = self.guid.prefix,
                .dst_prefix = rp.guid.prefix,
                .writer_eid = self.guid.entity_id,
                .reader_eid = rp.guid.entity_id,
                .sn = ch.sequence_number,
                .key_hash = ch.key_hash,
                .data_len = @intCast(ch.data.len),
            } });
            if (self.lendLocked(rp, ch)) |ref| {
                _ = self.sendRefToProxyLocked(rp, ch, ref, &scratch);
            } else if (self.fragmentsFor(rp, ch)) {
                self.hb_count += 1;
                _ = self.sendFragsToProxyLocked(rp, ch, self.hb_count, &scratch, 1);
            } else {
                var b = MessageBuilder.init(&scratch, self.guid.prefix);
                b.addInfoDst(rp.guid.prefix);
                b.addInfoTs(ch.source_timestamp);
                b.addData(.{
                    .reader_entity_id = rp.guid.entity_id,
                    .writer_entity_id = self.guid.entity_id,
                    .writer_sn = ch.sequence_number,
                    .key_hash = inlineKeyHash(self.keyed, ch.key_hash),
                    .is_key = ch.kind != .alive,
                    .status_info = statusInfoFromKind(ch.kind),
                    .coherent_set_sn = ch.coherent_set_sn,
                    .group_seq_num = ch.group_seq_num,
                    .group_coherent_sn = ch.group_coherent_sn,
                    .writer_group_info = ch.writer_group_info,
                    .inline_qos_params = ch.inline_qos,
                    .lifespan = if (ch.kind == .alive) self.lifespan else null,
                }, ch.data);
                for (locs) |loc| {
                    sendBuilder(self.transport, &loc, &b) catch |err| switch (err) {
                        error.UnsupportedLocatorKind => {},
                        else => log.rtps.warn("StatefulWriter.addMatchedReader: replay error: {}", .{err}),
                    };
                }
            }
        }
        for (self.end_markers.items[next_marker..]) |m| _ = self.sendEndMarkerToProxyLocked(rp, m, &scratch);
    }

    /// Like replayHistoryToProxyLocked, but for addMatchedReader's
    /// initial-match call specifically: for a RELIABLE proxy, behaves
    /// EXACTLY like replayHistoryToProxyLocked (heartbeat + optional
    /// fragmented-history priming, fully locked, unchanged) -- reliable
    /// readers get their actual history via NACK-driven retransmission
    /// later, not a direct push here, so there's nothing reentrant-into-the-
    /// transport-heavy about this branch and no reason to touch it.
    ///
    /// For a BEST_EFFORT proxy, this is where the real fix lives: releases
    /// self.mu before touching the transport for the direct-replay-all-
    /// cached-changes loop (BEST_EFFORT readers never AckNack, so this is
    /// their only history-delivery path), then reacquires it before
    /// returning. Safe because nothing in addMatchedReader after this call
    /// depends on `rp` remaining a live pointer or on self.mu having stayed
    /// continuously held.
    ///
    /// Why: MemoryTransport (used by IntraProcessDelivery, zzdds's own DCPS
    /// conformance-testing harness) delivers synchronously and can reenter
    /// the matched reader's own locked receive path from inside sendIovecs
    /// -- which, combined with the reader's own reader.mu -> writer.mu path
    /// (addMatchedWriter -> sendAckNackUnlocked), is a genuine
    /// writer.mu <-> reader.mu lock-order cycle (confirmed via TSan, at
    /// exactly this BEST_EFFORT direct-replay call site). This is the
    /// mirror-image trigger of the one sendChangeToAllLocked's
    /// non-fragmented branch closes for live writes; see that comment for
    /// the other half. Fragmented changes here are still sent under lock via
    /// sendFragsToProxyLocked, in their place in SN order -- same as
    /// sendChangeToAllLocked's fragmented branch.
    ///
    /// The BEST_EFFORT replay holds live data to the proxy until it is done,
    /// so the reader gets the history in SN order ahead of any live sample
    /// (see replayBatchUnlocked).
    fn replayHistoryToProxyUnlocked(self: *Self, rp: *ReaderProxy) void {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) return;

        if (rp.reliable) {
            _ = self.sendHeartbeatToProxyLockedWithLastSn(rp, false, self.lastSentSnLocked());
            var scratch: [SCRATCH_SIZE]u8 = undefined;
            for (self.cache.changes.items) |*ch| {
                // A bursting path is repaired with every fragment.
                if (rp.bursts or !self.fragmentsFor(rp, ch) or self.byReferenceLocked(rp)) continue;
                self.hb_count += 1;
                _ = self.sendFrag1ToProxyLocked(rp, ch, self.hb_count, &scratch);
                break; // only the first fragmented change needs priming
            }
            return;
        }

        // BEST_EFFORT: this push is the reader's only way to get the
        // history.  A best-effort reader discards any SN at or below the
        // highest it has received from this writer (RTPS 2.5 §8.4.12.1.4,
        // T2), so the history must reach it before any live sample does:
        // live data to this proxy is held (suppress_live_data, which every
        // live send path skips) until the history, and whatever was
        // published while it went out, has been sent in SN order.
        rp.suppress_live_data = true;
        const rp_match = rp.match();
        // The history retained when the replay starts always goes out whole,
        // however many batches it takes (each fragmented sample is one): the
        // cache bounds it, and every batch advances sent_through.
        const history_through = self.lastSentSnLocked();
        var sent_through: SequenceNumber = 0;
        var catch_up_rounds: usize = 0;
        while (true) {
            // Re-found each round: replayBatchUnlocked releases self.mu,
            // during which self.reader_proxies can be reallocated or the
            // proxy removed (and its reader matched again, replayed to by
            // that match).
            const cur = self.findMatchLocked(rp_match) orelse return;
            // Catch-up rounds, for what was published while the replay went
            // out, are bounded so a writer publishing faster than this
            // catches up can't hold the match here: past the bound, live
            // data resumes and what was not replayed is lost, as best-effort
            // allows.
            if (sent_through >= history_through) {
                if (catch_up_rounds == MAX_BEST_EFFORT_REPLAY_ROUNDS) {
                    cur.suppress_live_data = false;
                    return;
                }
                catch_up_rounds += 1;
            }
            const batch = self.replayBatchUnlocked(cur, sent_through, std.math.maxInt(usize)) catch {
                // Live data stays held, so the retry (the next
                // heartbeat-thread tick, see checkConnectionGenerations)
                // still reaches the reader ahead of it.
                if (self.findMatchLocked(rp_match)) |p| p.pending_replay_retry = true;
                log.rtps.warn("StatefulWriter({x}): OOM replaying history to a BEST_EFFORT proxy -- live data to it is held until the replay is retried on the next heartbeat tick", .{
                    self.guid.entity_id.entity_key,
                });
                return;
            };
            // null: nothing left, and self.mu was not released, so `cur`
            // is still valid.
            const sent = batch orelse {
                cur.suppress_live_data = false;
                return;
            };
            sent_through = sent.through;
            if (sent.blocked) {
                // The rest goes out as the proxy's resume once output is
                // ready, holding live data the same way.
                const p = self.findMatchLocked(rp_match) orelse return;
                p.suppress_live_data = false;
                self.holdUnsentLocked(p, sent.through + 1);
                if (p.unsent_from_sn == sent.through + 1) p.unsent_frag = sent.next_frag;
                return;
            }
        }
    }

    fn findReaderProxyLocked(self: *Self, guid: Guid) ?*ReaderProxy {
        for (self.reader_proxies.items) |*rp| {
            if (rp.guid.eql(guid)) return rp;
        }
        return null;
    }

    /// The proxy of match `m`; null once that match is removed, though its
    /// reader may have been matched again since.
    fn findMatchLocked(self: *Self, m: ReaderMatch) ?*ReaderProxy {
        const rp = self.findReaderProxyLocked(m.guid) orelse return null;
        return if (rp.match_id == m.id) rp else null;
    }

    /// What a replayBatchUnlocked step sent.
    const Batch = struct {
        /// Last SN the reader was sent: `after` when the first send would block.
        through: SequenceNumber,
        /// A send would block, so nothing after `through` was sent.
        blocked: bool,
        /// Samples and markers sent.
        count: usize = 0,
        /// With `blocked` at a fragmented sample sent to a best-effort
        /// reader: the first fragment of `through + 1` not sent. 1 otherwise.
        next_frag: u32 = 1,
    };

    /// One step of a BEST_EFFORT history replay or of a held proxy's resume
    /// (resumeHeldLocked): sends `rp`, in SN order, at most `max_changes` of
    /// the samples and retained end markers above `after`, up to
    /// lastSentSnLocked (a coherent set still open goes out when it ends,
    /// as live data), stopping at a send that would block. Returns null when
    /// there is nothing to send.  The run stops before a fragmented sample;
    /// one at the head of the run is sent on its own, under self.mu, as
    /// sendChangeToAllLocked's fragmented branch is.  Otherwise self.mu is
    /// released while sending (see replayHistoryToProxyUnlocked), so `rp` is
    /// invalid on return.
    fn replayBatchUnlocked(self: *Self, rp: *ReaderProxy, after: SequenceNumber, max_changes: usize) !?Batch {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) return null;
        const through = self.lastSentSnLocked();

        // A replayed sample, or (`marker` set, `data` empty) a retained end
        // marker: markers go out in SN order with the samples, so a replayed
        // coherent set ends like a live one.
        const ChangeSnapshot = struct {
            /// Retained: the change may leave the history once the lock is
            /// released.
            payload: PayloadRef,
            sn: SequenceNumber,
            key_hash: [16]u8,
            kind: ChangeKind,
            source_timestamp: RtpsTimestamp,
            coherent_set_sn: ?SequenceNumber,
            group_seq_num: ?SequenceNumber,
            group_coherent_sn: ?SequenceNumber,
            writer_group_info: ?[4]u8,
            /// Held by `payload`.
            inline_qos: []const u8 = &.{},
            marker: ?EndMarker = null,
            /// Lent: sent by reference, or taken back if it isn't sent.
            ref: ?PayloadRefParam = null,
        };
        var changes: std.ArrayListUnmanaged(ChangeSnapshot) = .empty;
        defer {
            for (changes.items) |c| c.payload.release();
            changes.deinit(self.alloc);
        }
        // A batch that can't be built sends nothing: what it lent goes back.
        errdefer for (changes.items) |c| if (c.ref) |r| self.lender.?.takeBack(&locs[0], r);
        const markers = self.end_markers.items;
        var next_marker: usize = 0;
        while (next_marker < markers.len and markers[next_marker].sn <= after) next_marker += 1;
        // At a fragmented sample, or at `max_changes`.
        var stopped = false;
        for (self.cache.changes.items) |*ch| {
            if (ch.sequence_number <= after) continue;
            if (ch.sequence_number > through) break;
            while (next_marker < markers.len and markers[next_marker].sn < ch.sequence_number) : (next_marker += 1) {
                if (changes.items.len == max_changes) break;
                try changes.append(self.alloc, markerSnapshot(ChangeSnapshot, markers[next_marker]));
            }
            if (changes.items.len == max_changes) {
                stopped = true;
                break;
            }
            const ref = self.lendLocked(rp, ch);
            if (ref == null and self.fragmentsFor(rp, ch)) {
                if (changes.items.len > 0) {
                    stopped = true;
                    break;
                }
                self.tracer.submit(.{ .send_data = .{
                    .src_prefix = self.guid.prefix,
                    .dst_prefix = rp.guid.prefix,
                    .writer_eid = self.guid.entity_id,
                    .reader_eid = rp.guid.entity_id,
                    .sn = ch.sequence_number,
                    .key_hash = ch.key_hash,
                    .data_len = @intCast(ch.data.len),
                } });
                var scratch: [SCRATCH_SIZE]u8 = undefined;
                self.hb_count += 1;
                // A reliable reader NACK_FRAGs the rest, as on the live path.
                // A best-effort one, or one on a bursting path, carries
                // on from the fragment a held resume stopped at, so a send
                // buffer that drains less than a whole sample at a time still
                // gets it all out.
                if (rp.reliable and !rp.bursts) {
                    const took = self.sendFrag1ToProxyLocked(rp, ch, self.hb_count, &scratch);
                    return .{ .through = if (took) ch.sequence_number else after, .blocked = !took, .count = @intFromBool(took) };
                }
                const first_frag = if (rp.unsent_from_sn == ch.sequence_number) rp.unsent_frag else 1;
                if (self.sendFragsToProxyLocked(rp, ch, self.hb_count, &scratch, first_frag)) |frag| {
                    return .{ .through = after, .blocked = true, .next_frag = frag };
                }
                return .{ .through = ch.sequence_number, .blocked = false, .count = 1 };
            }
            const held = ch.payload().retain();
            changes.append(self.alloc, .{
                .payload = held,
                .sn = ch.sequence_number,
                .key_hash = ch.key_hash,
                .kind = ch.kind,
                .source_timestamp = ch.source_timestamp,
                .coherent_set_sn = ch.coherent_set_sn,
                .group_seq_num = ch.group_seq_num,
                .group_coherent_sn = ch.group_coherent_sn,
                .writer_group_info = ch.writer_group_info,
                .inline_qos = ch.inline_qos,
                .ref = ref,
            }) catch |err| {
                held.release();
                if (ref) |r| self.lender.?.takeBack(&locs[0], r);
                return err;
            };
            self.tracer.submit(.{ .send_data = .{
                .src_prefix = self.guid.prefix,
                .dst_prefix = rp.guid.prefix,
                .writer_eid = self.guid.entity_id,
                .reader_eid = rp.guid.entity_id,
                .sn = ch.sequence_number,
                .key_hash = ch.key_hash,
                .data_len = @intCast(ch.data.len),
            } });
        }
        if (!stopped) {
            while (next_marker < markers.len and markers[next_marker].sn <= through and
                changes.items.len < max_changes) : (next_marker += 1)
            {
                try changes.append(self.alloc, markerSnapshot(ChangeSnapshot, markers[next_marker]));
            }
        }
        if (changes.items.len == 0) return null;

        var locs_buf: [8]Locator = undefined;
        const n_locs = @min(locs.len, locs_buf.len);
        @memcpy(locs_buf[0..n_locs], locs[0..n_locs]);
        const rp_guid = rp.guid;
        const rp_match = rp.match();
        const rp_needs_marker_pid = rp.needs_pid_coherent_set_marker;
        const self_guid = self.guid;
        const self_lifespan = self.lifespan;
        const self_lender = self.lender;
        const self_transport = self.transport;
        const self_keyed = self.keyed;
        const self_hold = self.resume_held;
        // Live sends to it wait for this one (deferToSenderLocked), and its
        // changes stay in the history in case it would block.
        if (self_hold) rp.sending_sn = changes.items[0].sn;

        self.mu.unlock();
        defer {
            self.mu.lock();
            if (self_hold) if (self.findMatchLocked(rp_match)) |p| {
                p.sending_sn = null;
            };
        }

        var sent: Batch = .{ .through = after, .blocked = false };
        for (changes.items, 0..) |c, ci| {
            var b_scratch: [SCRATCH_SIZE]u8 = undefined;
            var b = MessageBuilder.init(&b_scratch, self_guid.prefix);
            b.addInfoDst(rp_guid.prefix);
            if (c.marker) |m| {
                b.addData(m.dataParams(rp_guid.entity_id, self_guid.entity_id, rp_needs_marker_pid), &.{});
            } else {
                b.addInfoTs(c.source_timestamp);
                b.addData(.{
                    .reader_entity_id = rp_guid.entity_id,
                    .writer_entity_id = self_guid.entity_id,
                    .writer_sn = c.sn,
                    .key_hash = inlineKeyHash(self_keyed, c.key_hash),
                    .is_key = c.kind != .alive,
                    .status_info = statusInfoFromKind(c.kind),
                    .coherent_set_sn = c.coherent_set_sn,
                    .group_seq_num = c.group_seq_num,
                    .group_coherent_sn = c.group_coherent_sn,
                    .writer_group_info = c.writer_group_info,
                    .inline_qos_params = c.inline_qos,
                    .payload_ref = c.ref,
                    .lifespan = if (c.kind == .alive) self_lifespan else null,
                }, if (c.ref == null) c.payload.bytes else &.{});
            }
            if (c.ref) |r| {
                _ = sendRefBuilder(self_transport, self_lender.?, &locs_buf[0], &b, r);
            } else if (sendDataBuilder(self_transport, locs_buf[0..n_locs], &b, self_hold) == .blocked) {
                sent.blocked = true;
                // What was lent for the rest goes back: it is sent again
                // from the resume.
                for (changes.items[ci + 1 ..]) |rest| if (rest.ref) |r| self_lender.?.takeBack(&locs_buf[0], r);
                break;
            }
            sent.through = c.sn;
            sent.count += 1;
        }
        return sent;
    }

    /// Sends the initial HEARTBEAT to a newly-matched reader proxy that
    /// isn't getting a history replay (addMatchedReader's should_replay=false
    /// case). Same rationale/scope as replayHistoryToProxyUnlocked.
    fn sendInitialHeartbeatUnlocked(self: *Self, rp: *const ReaderProxy) void {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) return;
        var locs_buf: [8]Locator = undefined;
        const n_locs = @min(locs.len, locs_buf.len);
        @memcpy(locs_buf[0..n_locs], locs[0..n_locs]);
        const rp_guid = rp.guid;
        const rp_start_sn = rp.start_sn;
        const cache_last = self.lastSentSnLocked();
        const cache_first = self.firstAvailableSnLocked();
        self.hb_count += 1;
        const count = self.hb_count;

        self.mu.unlock();
        defer self.mu.lock();

        self.sendHeartbeatUnlocked(rp_guid, rp_start_sn, locs_buf[0..n_locs], false, cache_last, count, cache_first);
    }

    /// Send a Heartbeat to a single reader proxy (called under mu).
    /// Uses rp.start_sn as the floor for first_sn so VOLATILE readers see
    /// the correct range and do not NACK data written before they matched.
    /// `final=true` tells the reader it need not reply (used to signal
    /// history-delivery completion before live data begins flowing).
    /// Announces only what readers have been sent (lastSentSnLocked). False
    /// when it was not sent (sendHeartbeatIovecs), as for the variants
    /// below.
    fn sendHeartbeatToProxyLocked(self: *Self, rp: *const ReaderProxy, final: bool) bool {
        const cache_last = self.lastSentSnLocked();
        return self.sendHeartbeatToProxyLockedWithLastSn(rp, final, cache_last);
    }

    /// Like sendHeartbeatToProxyLocked but caps last_sn at `last_sn_cap`.
    /// Used while suppress_live_data to avoid revealing live SNs to a reader
    /// whose DataReader has not yet flushed the history replay.
    fn sendHeartbeatToProxyLockedCapped(self: *Self, rp: *const ReaderProxy, final: bool, last_sn_cap: SequenceNumber) bool {
        const cache_last = self.lastSentSnLocked();
        const capped = if (cache_last > 0) @min(cache_last, last_sn_cap) else cache_last;
        return self.sendHeartbeatToProxyLockedWithLastSn(rp, final, capped);
    }

    fn sendHeartbeatToProxyLockedWithLastSn(self: *Self, rp: *const ReaderProxy, final: bool, last_sn: SequenceNumber) bool {
        return self.sendHeartbeatToProxyLockedWithLastSnAndFirstSn(rp, final, last_sn, null);
    }

    /// firstSN a Heartbeat to `rp` would carry, given the writer's current
    /// cache bounds. When `last_sn=0` (empty-cache / coherent-write-in-progress
    /// convention), always 1 regardless of `start_sn` — an empty HB announces
    /// writer presence; using start_sn here poisons Connext's GROUP coherent
    /// set floor before any data arrives, causing it to reject GROUP
    /// deliveries whose coherent_set_sn < start_sn. `first_sn_override`, when
    /// set, wins unconditionally (GROUP EOC flush with a late-matching
    /// VOLATILE reader — see the GAP-emission callers below).
    fn hbFirstSn(cache_first: SequenceNumber, last_sn: SequenceNumber, start_sn: SequenceNumber, first_sn_override: ?SequenceNumber) SequenceNumber {
        return first_sn_override orelse
            if (last_sn == 0) @as(SequenceNumber, 1) else @max(if (cache_first == 0) 1 else cache_first, start_sn);
    }

    /// `last_sn`, short of what `rp` is held from or being sent: a
    /// HEARTBEAT announcing more would overtake it, and draw a NACK of
    /// what is on its way. Caller holds `mu`.
    fn sentToLocked(rp: *const ReaderProxy, last_sn: SequenceNumber) SequenceNumber {
        var last = last_sn;
        if (rp.unsent_from_sn) |from| last = @min(last, from - 1);
        if (rp.sending_sn) |sn| last = @min(last, sn - 1);
        return last;
    }

    fn sendHeartbeatToProxyLockedWithLastSnAndFirstSn(self: *Self, rp: *const ReaderProxy, final: bool, announced_sn: SequenceNumber, first_sn_override: ?SequenceNumber) bool {
        const last_sn = sentToLocked(rp, announced_sn);
        const locs = rp.effectiveLocators();
        const cache_first = self.firstAvailableSnLocked();
        const hb_first_sn = hbFirstSn(cache_first, last_sn, rp.start_sn, first_sn_override);
        if (locs.len == 0) return true;
        self.hb_count += 1;
        const first_sn = hb_first_sn;
        // Guard: RTPS requires first_sn <= last_sn + 1 (§8.3.7.5.3; matches
        // reader_sm.zig's own handleHeartbeat validity check) -- first_sn ==
        // last_sn + 1 is the *legal* empty-offer range ("nothing new for
        // you, but I'm alive"), not a malformed submessage. A capped last_sn
        // combined with KEEP_LAST eviction can still push cache_first more
        // than one past last_sn — skip the HB only in that genuinely
        // malformed case. Previously used `first_sn > last_sn`, which
        // silently dropped the legal empty-offer heartbeat for any freshly
        // matched non-replaying reader proxy whose start_sn sat exactly at
        // the cache's current frontier -- see
        // docs/design/discovery-association-race-testing.md.
        if (last_sn > 0 and first_sn > last_sn + 1) return true;
        var scratch: [SCRATCH_SIZE]u8 = undefined;
        var b = MessageBuilder.init(&scratch, self.guid.prefix);
        b.addInfoDst(rp.guid.prefix);
        // When first_sn is overridden below rp.start_sn (GROUP EOC flush with a
        // late-matching VOLATILE reader), send a GAP for the pre-match range
        // [first_sn_override, rp.start_sn) so the reader retires those SNs
        // rather than NACKing them indefinitely.  The writer cannot retransmit
        // them (start_sn guard), so the GAP is the only way to unblock delivery.
        if (first_sn_override) |fsn| {
            if (rp.start_sn > 0 and fsn < rp.start_sn) {
                const pre_start_gap = msg.submessage.SequenceNumberSet{
                    .base = rp.start_sn,
                    .num_bits = 0,
                    .bitmap = std.mem.zeroes([8]u32),
                };
                b.addGap(rp.guid.entity_id, self.guid.entity_id, fsn, pre_start_gap);
            }
        }
        // Send an explicit GAP for KEEP_LAST-evicted SNs alongside the HB so
        // readers permanently retire missing SNs and avoid accumulating state.
        if (cache_first > 0 and rp.start_sn > 0 and cache_first > rp.start_sn) {
            const gap_list = msg.submessage.SequenceNumberSet{
                .base = cache_first,
                .num_bits = 0,
                .bitmap = std.mem.zeroes([8]u32),
            };
            b.addGap(rp.guid.entity_id, self.guid.entity_id, rp.start_sn, gap_list);
        }
        b.addHeartbeat(
            rp.guid.entity_id,
            self.guid.entity_id,
            first_sn,
            last_sn,
            self.hb_count,
            final,
            false,
        );
        return sendHeartbeatIovecs(self.transport, locs, b.checkedIovecs() catch return true);
    }

    /// A pending on_reliable_reader_ready(false) transition, returned instead
    /// of fired immediately -- see removeMatchedReaderDeferred.
    pub const DeferredReady = struct {
        fn_ptr: *const fn (*anyopaque, Guid, bool) void,
        ctx: *anyopaque,
    };

    /// What removeMatchedReaderDeferred did.
    pub const Removed = struct {
        /// A proxy was removed.
        removed: bool = false,
        ready: ?DeferredReady = null,
    };

    /// Like removeMatchedReader, but performs the removal immediately (under
    /// self.mu, as normal) and returns the resulting ready=false transition
    /// instead of firing it -- for callers that need this removal kept
    /// serialized with their OWN external lock (e.g.
    /// DomainParticipantImpl.mu in onParticipantLost: without this, a
    /// concurrent rediscovery could re-add the same reader between that lock
    /// being released and a deferred plain removeMatchedReader call actually
    /// running, and the stale removal would wrongly undo the fresh match)
    /// while still firing the callback only once that external lock is
    /// released. Caller must fire the returned transition itself. When a
    /// proxy is removed, `unmatch` (if given) removes the caller's own state
    /// for the reader in the same critical section.
    pub fn removeMatchedReaderDeferred(self: *Self, guid: Guid, unmatch: ?UnmatchCommit) Removed {
        self.mu.lock();
        defer self.mu.unlock();
        var out: Removed = .{};
        var was_ready = false;
        var i: usize = self.reader_proxies.items.len;
        while (i > 0) {
            i -= 1;
            if (self.reader_proxies.items[i].guid.eql(guid)) {
                was_ready = was_ready or self.reader_proxies.items[i].protocol_ready;
                self.reader_proxies.items[i].deinit(self.alloc);
                _ = self.reader_proxies.swapRemove(i);
                out.removed = true;
            }
        }
        const will_notify_not_ready = was_ready and self.protocol_ready_fn != null;
        if (out.removed) if (unmatch) |u| u.remove(u.ctx, guid, will_notify_not_ready);
        // The removed reader may have been the last to acknowledge.
        if (out.removed) self.trimAckedLocked();
        // Removing a reliable reader may settle an acknowledgment wait even
        // without an ACKNACK, and free space for a blocked write.
        if (out.removed) self.settleAckWaitsLocked();
        // The removal may come from an application call rather than a turn.
        self.ack_cond.broadcast();
        if (self.runtime) |rt| rt.wakeHelpers();
        if (!was_ready) return out;
        const f = self.protocol_ready_fn orelse return out;
        out.ready = .{ .fn_ptr = f, .ctx = self.protocol_ready_ctx.? };
        return out;
    }

    pub fn removeMatchedReader(self: *Self, guid: Guid) void {
        if (self.removeMatchedReaderDeferred(guid, null).ready) |d| d.fn_ptr(d.ctx, guid, false);
    }

    /// Store a new change and send it immediately to all matched readers.
    /// When a coherent set is active (beginCoherentSet called), the DATA send
    /// is deferred until endCoherentSet().
    pub fn write(
        self: *Self,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: []const u8,
    ) !SequenceNumber {
        self.mu.lock();
        defer self.mu.unlock();
        return self.writeLocked(kind, source_timestamp, instance_handle, key_hash, .{ .copy = data });
    }

    /// Stores a change, copying or adopting its payload, and sends it (or
    /// holds it for its coherent set). A loan is the history's either way.
    fn writeLocked(
        self: *Self,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        payload: Payload,
    ) !SequenceNumber {
        const sn = switch (payload) {
            .copy => |data| try self.cache.addWriterChange(kind, self.guid, source_timestamp, instance_handle, key_hash, data),
            .loan => |l| try self.cache.addLoanedWriterChange(kind, self.guid, source_timestamp, instance_handle, key_hash, l.buf, l.len),
        };
        if (self.coherent_active) {
            self.coherent_pending_sns.append(self.alloc, sn) catch |err| {
                // Roll back the cache entry so the orphaned SN is never advertised
                // in heartbeats and cannot be retransmitted as plain DATA outside
                // the coherent window.
                self.cache.removeChange(sn);
                return err;
            };
        } else if (self.cache.getChange(sn)) |ch| {
            self.sendChangeToAllLocked(ch, true);
            // With no reliable reader to wait for, it is already acknowledged.
            self.trimAckedLocked();
            self.solicitIfHalfFullLocked();
        }
        self.last_committed_sn = sn;
        return sn;
    }

    /// `write`, for a change `admitWrite` admitted: uses its room, or gives
    /// it back if the write fails. Closed if the writer has closed since.
    /// A loaned payload is adopted, or freed if the write fails.
    pub fn writeAdmitted(
        self: *Self,
        adm: *WriteAdmission,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        key_hash: [16]u8,
        payload: Payload,
    ) !SequenceNumber {
        self.mu.lock();
        defer self.mu.unlock();
        std.debug.assert(adm.held);
        self.leaveLocked(adm);
        if (self.writes_closed) {
            self.cache.dropPayload(payload);
            return error.Closed;
        }
        return self.writeLocked(kind, source_timestamp, adm.instance, key_hash, payload);
    }

    /// A buffer for a payload to serialize in place, then hand to
    /// `writeAdmitted` as a loan, which adopts it, or to `returnPayload`.
    /// Needs no lock: it only allocates, from the history's allocator.
    /// A shared-memory segment that is full asks loss-reporting readers for
    /// their acknowledgments, which let the history free its chunks.
    pub fn loanPayload(self: *Self, size: usize) Lender.LoanError!PayloadLoan {
        return self.cache.loanPayload(size) catch |err| {
            if (err == error.OutOfResources) {
                self.mu.lock();
                defer self.mu.unlock();
                self.solicitAcksLocked();
            }
            return err;
        };
    }

    /// Frees a `loanPayload` buffer never written.
    pub fn returnPayload(self: *const Self, buf: PayloadLoan) void {
        self.cache.returnPayload(buf);
    }

    /// Makes room in the history for `n` changes, written later with
    /// `writeReserved`.
    pub fn reserveChanges(self: *Self, n: usize) !void {
        self.mu.lock();
        defer self.mu.unlock();
        try self.cache.reserve(n);
    }

    /// Gives back room for `n` reserved changes never written.
    pub fn releaseChanges(self: *Self, n: usize) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.cache.release(n);
    }

    /// `write`, without allocating: stores a change that takes the caller's
    /// hold on `data`, and sends it. With `uses_reservation`, the
    /// change takes a slot `reserveChanges` made; without, it must replace
    /// its instance's change under KEEP_LAST 1. Not for coherent sets.
    /// `inline_qos` is sent with it (`CacheChange.inline_qos`), held by
    /// `data`'s owner.
    pub fn writeReserved(
        self: *Self,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: PayloadRef,
        uses_reservation: bool,
        inline_qos: []const u8,
    ) SequenceNumber {
        self.mu.lock();
        defer self.mu.unlock();
        std.debug.assert(!self.coherent_active);
        const sn = self.cache.addReservedWriterChange(kind, self.guid, source_timestamp, instance_handle, key_hash, data, uses_reservation, inline_qos);
        self.last_committed_sn = sn;
        // An SEDP disposal replaces its announcement under KEEP_LAST 1.
        // Apply the ACKNACK handler's eviction rule before sending: the
        // participant may stop before another heartbeat or ACKNACK.
        // BEST_EFFORT holds protect a replay still sending outside mu.
        if (kind == .not_alive_disposed) {
            const first = self.cache.minSn();
            for (self.reader_proxies.items) |*rp| {
                if (rp.reliable and rp.suppress_live_data and first > rp.history_floor_sn)
                    rp.suppress_live_data = false;
            }
        }
        if (self.cache.getChange(sn)) |ch| {
            self.sendChangeToAllLocked(ch, true);
            self.trimAckedLocked();
            self.solicitIfHalfFullLocked();
        }
        return sn;
    }

    /// Send a Heartbeat to all matched readers.
    /// `final = true` means readers need not reply; `false` requires an ACKNACK.
    /// Uses per-proxy start_sn as the floor for first_sn so VOLATILE readers
    /// do not see or NACK data written before they matched.
    pub fn sendHeartbeat(self: *Self, final: bool, liveliness: bool) void {
        self.sendHeartbeats(final, liveliness, null);
    }

    fn sendPeriodicHeartbeat(self: *Self) void {
        self.sendHeartbeats(null, false, null);
    }

    pub fn collectPeriodicHeartbeats(self: *Self, batch: *HeartbeatBatch) void {
        self.sendHeartbeats(null, false, batch);
    }

    /// Only timer ticks (null) may choose Final independently for each reader.
    fn sendHeartbeats(self: *Self, explicit_final: ?bool, liveliness: bool, batch: ?*HeartbeatBatch) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.hb_count += 1;
        const cache_first = self.firstAvailableSnLocked();
        var scratch: [SCRATCH_SIZE]u8 = undefined;

        // When a coherent set is in progress, coherent_pending_sns holds SNs that
        // have been allocated and added to the cache but NOT yet sent to readers
        // (held until endCoherentSet).  Advertising those SNs in a background HB
        // would make readers NACK samples this writer will not send yet.
        //
        // Cap last_sn to last_flushed_sn — the highest SN actually delivered to
        // readers so far, so the background HB only describes data readers can
        // receive.  Otherwise advertise every SN this writer can still send,
        // retained end markers included, so a reader that missed one NACKs it.
        const adj_last = self.lastSentSnLocked();

        for (self.reader_proxies.items) |*rp| {
            // BEST_EFFORT readers don't participate in the reliable
            // ACK/NACK protocol, so a routine keepalive heartbeat is
            // pointless for them -- but a liveliness-flagged heartbeat
            // (RTPS §8.7.2.2.3's MANUAL_BY_TOPIC assert_liveliness() path)
            // is a different semantic: the reader still tracks and expires
            // this writer's finite lease regardless of its own reliability
            // kind, so it must still receive the assertion. Found via
            // Greptile review: BEST_EFFORT-matched readers were silently
            // dropped from every liveliness-flagged send, so an explicit
            // assert_liveliness() on a MANUAL_BY_TOPIC writer never reached
            // them, and their lease expired on schedule regardless.
            if (!rp.reliable and !liveliness) continue;
            // is_local proxies (see ReaderProxy.is_local) skip the periodic
            // keepalive/re-offer HB only once fully caught up: DATA delivery itself
            // (sendChangeToAllLocked, including its own per-write trailing HB) still
            // goes over the real transport unchanged, which CAN drop a packet under
            // load same as any other send (see docs/roadmap.md's discovery-latency
            // investigation for direct evidence this happens even on loopback) --
            // so while this proxy still has unacknowledged data outstanding, the
            // periodic HB remains the only recovery path for that loss and must keep
            // firing, same as for any other proxy. Once caught up there's nothing
            // left to recover, only a self-addressed HB to send every HB_INTERVAL_MS
            // forever, which is what this actually skips (found via Greptile review:
            // an earlier unconditional skip here could leave a same-participant
            // match hung forever if its one real send was lost, with no fallback).
            if (rp.is_local and rp.highest_acked_sn >= adj_last) continue;
            // A loss-reporting reader gets the periodic HEARTBEAT likewise only
            // while it owes an acknowledgment, which is also what repairs any
            // loss on its path, reported or not
            // (docs/design/reliability-over-reliable-transports.md). This
            // HEARTBEAT, sent, is its one unanswered ask (`solicited`).
            if (!liveliness) rp.solicited = false;
            if (rp.reports_loss and !liveliness and rp.heard and rp.highest_acked_sn >= adj_last) continue;
            const locs = rp.effectiveLocators();
            if (locs.len == 0) continue;
            const last_sn = sentToLocked(rp, adj_last);
            // When last_sn=0 (empty or coherent-write-in-progress), force firstSN=1
            // to avoid poisoning Connext's GROUP coherent set floor with rp.start_sn.
            const first_sn = if (last_sn == 0)
                @as(SequenceNumber, 1)
            else
                @max(if (cache_first == 0) 1 else cache_first, rp.start_sn);
            // RTPS requires first_sn <= last_sn + 1 (§8.3.7.5.3) -- first_sn ==
            // last_sn + 1 is the legal empty-offer range, not malformed; see
            // sendHeartbeatToProxyLockedWithLastSnAndFirstSn's matching
            // comment. The coherent cap can still push last_sn more than one
            // below the proxy's start_sn — skip only that genuinely
            // malformed case.
            if (last_sn > 0 and first_sn > last_sn + 1) continue;
            var b = MessageBuilder.init(&scratch, self.guid.prefix);
            b.addInfoDst(rp.guid.prefix);
            const header_len = b.totalLen();
            // When KEEP_LAST eviction has moved the cache floor above the reader's
            // start_sn, send an explicit GAP so the reader permanently retires the
            // missing SNs instead of accumulating unbounded pending-SN state that
            // can corrupt OpenDDS's reliability internals (SIGSEGV observed).
            if (cache_first > 0 and rp.start_sn > 0 and cache_first > rp.start_sn) {
                const gap_list = msg.submessage.SequenceNumberSet{
                    .base = cache_first,
                    .num_bits = 0,
                    .bitmap = std.mem.zeroes([8]u32),
                };
                b.addGap(rp.guid.entity_id, self.guid.entity_id, rp.start_sn, gap_list);
            }
            // Zero acknowledged samples alone cannot distinguish a new
            // match from an idle one. Keep asking through handshake, replay,
            // probes and any outstanding change, including the last repair.
            const final = explicit_final orelse (self.final_when_idle and
                rp.protocol_ready and !rp.suppress_live_data and rp.probe_deadline_ns == 0 and
                rp.highest_acked_sn >= adj_last);
            b.addHeartbeat(
                rp.guid.entity_id,
                self.guid.entity_id,
                first_sn,
                last_sn,
                self.hb_count,
                final,
                liveliness,
            );
            self.tracer.submit(.{ .send_heartbeat = .{
                .src_prefix = self.guid.prefix,
                .dst_prefix = rp.guid.prefix,
                .writer_eid = self.guid.entity_id,
                .reader_eid = rp.guid.entity_id,
                .first_sn = first_sn,
                .last_sn = last_sn,
                .count = self.hb_count,
                .flags = if (final) 2 else 0,
            } });
            const ios = b.checkedIovecs() catch continue;
            if (final and batch != null and ios.len == 1) {
                for (locs) |*loc| {
                    if (!batch.?.append(self, rp.guid.prefix, loc.*, ios[0].base[0..ios[0].len], header_len))
                        _ = sendHeartbeatIovecs(self.transport, loc[0..1], ios);
                }
                continue;
            }
            const sent = sendHeartbeatIovecs(self.transport, locs, ios);
            // Only a non-final heartbeat solicits a positive acknowledgment.
            if (!liveliness and !final) {
                rp.unasked_bytes = 0;
                if (sent) rp.solicited = true else if (rp.reports_loss) self.oweAskLocked(rp);
            }
        }
    }

    /// RTPS §8.7.2.2.3: assert a MANUAL_BY_TOPIC writer's liveliness on
    /// demand, without a real data write. Sends an unsolicited Heartbeat
    /// with the FINAL and LIVELINESS flags set to every matched reader
    /// proxy — reader.zig's onWriterAliveCb treats an incoming
    /// liveliness-flagged Heartbeat as valid evidence for MANUAL_BY_TOPIC
    /// writers specifically (see AliveEvidence.manual_heartbeat).
    pub fn sendLivelinessHeartbeat(self: *Self) void {
        self.sendHeartbeat(true, true);
    }

    /// Handle an incoming ACKNACK from a reader.
    /// Updates the proxy's ACK state and retransmits requested changes.
    ///
    /// Only the SNs set in the bitmap are resent: an ACKNACK acknowledges
    /// everything below its base and requests exactly the SNs in its bitmap
    /// (RTPS 2.5 §8.4.9.2, transition T8). A non-final ACKNACK that requests
    /// nothing draws a HEARTBEAT, so the reader can say which SNs it lacks.
    pub fn handleAckNack(
        self: *Self,
        reader_guid: Guid,
        highest_sn: SequenceNumber,
        nack_set: msg.submessage.SequenceNumberSet,
        count: i32,
        is_final: bool,
    ) void {
        // Validity checks (§8.3.7.1.3): drop ill-formed ACKNACKs silently.
        // Note: base=0 is non-conformant per spec (must be >= 1) but RTI Connext
        // uses it as a "I've received nothing" probe.  We accept it; SN=0 is never
        // in cache so it is harmless.  Negative base is definitively malformed.
        if (nack_set.base < 0) return;
        if (nack_set.num_bits > 256) return; // spec maximum bitmap size

        self.mu.lock();

        var probe_cleared: ?GuidPrefix = null;
        var newly_ready_guid: ?Guid = null;

        for (self.reader_proxies.items) |*rp| {
            if (!rp.guid.eql(reader_guid)) continue;
            // A BEST_EFFORT reader has no ACKNACK transition (RTPS 2.5
            // §8.4.9.1): an ACKNACK claiming to come from one is ignored.
            if (!rp.reliable) break;
            // Any ACKNACK confirms the reader is alive — clear the probe immediately
            // regardless of whether this ACKNACK is stale or duplicate.
            if (rp.probe_deadline_ns > 0) {
                probe_cleared = rp.guid.prefix;
                rp.probe_deadline_ns = 0;
            }
            // Stale / duplicate suppression — only while suppress_live_data is
            // inactive.  While suppress is set, allowing duplicate NACKs to trigger
            // retransmits gives the remote DataReader more time to flush history
            // before the first live sample arrives (empirically required for RTI
            // Connext TRANSIENT_LOCAL durability).  Once live data is unblocked,
            // dedup prevents the two-interface duplicate storm.
            if (!rp.suppress_live_data) {
                if (rp.last_ack_nack_count) |last| {
                    const diff: i32 = @bitCast(@as(u32, @bitCast(count)) -% @as(u32, @bitCast(last)));
                    if (diff <= 0) continue; // stale or duplicate
                }
            }
            // A reader that acknowledged more is no longer stuck where the
            // last repair found it.
            if (highest_sn > rp.highest_acked_sn) rp.last_repair = null;
            rp.highest_acked_sn = @max(rp.highest_acked_sn, highest_sn);
            rp.solicited = false;
            rp.unasked_bytes = 0;
            self.ack_cond.broadcast();
            self.settleAckWaitsLocked();
            self.trimAckedLocked();
            self.retireEndMarkersLocked();
            // RELIABLE protocol-ready handshake: the first AckNack whose base
            // (next-expected SN) reaches the firstSN of the Heartbeat we sent
            // this proxy at match time proves the reader processed that
            // Heartbeat (not just SEDP discovery). Sticky — never re-checked
            // once true. Deliberately compares against `nack_set.base`, not
            // `highest_sn` (cumulative ack): for an empty-cache writer the
            // floor is 1 (the empty-HB convention), which `highest_sn` can
            // never reach since nothing was ever written — but a caught-up
            // reader's ACKNACK still legitimately reports `base=1` ("I have
            // nothing, next expect SN 1"), which correctly satisfies the
            // handshake.
            if (!rp.protocol_ready) {
                if (rp.first_sent_hb_first_sn) |floor| {
                    if (nack_set.base >= floor) {
                        rp.protocol_ready = true;
                        newly_ready_guid = rp.guid;
                    }
                }
            }
            // A final ACKNACK from Connext can precede its durability
            // buffer flush. Only zzdds built-in readers opt into releasing
            // the hold on a final ACKNACK. Eviction still releases it for
            // everyone once no history remains to protect.
            if (rp.suppress_live_data) {
                const evicted_past_floor = self.cache.minSn() > rp.history_floor_sn;
                const replay_acked = highest_sn >= rp.history_floor_sn and (!is_final or rp.final_ack_completes_replay);
                if (evicted_past_floor or replay_acked) {
                    rp.suppress_live_data = false;
                }
            }

            self.tracer.submit(.{ .recv_acknack = .{
                .src_prefix = reader_guid.prefix,
                .dst_prefix = self.guid.prefix,
                .reader_eid = reader_guid.entity_id,
                .writer_eid = self.guid.entity_id,
                .base_sn = nack_set.base,
                .bitmap = nack_set,
                .count = count,
                .final = is_final,
            } });

            var scratch: [SCRATCH_SIZE]u8 = undefined;
            const locs = rp.effectiveLocators();
            if (locs.len == 0) break; // probe already cleared above; no locators to retransmit to

            var retransmit_count: usize = 0;
            // NACKed SNs this ACKNACK does not repair, as repaired too soon.
            var suppressed_count: usize = 0;
            // NACKed SNs it is held from (unsent_from_sn): their resume sends
            // them, and a repair now would only send them twice.
            var held_count: usize = 0;
            const now_ns = if (self.runtime) |rt| rt.clock.nowNs() else time_mod.monotonicClock().nowNs();
            // While live data is suppressed, duplicate NACKs are repaired on
            // purpose (see above).
            const recent: ?msg.submessage.SequenceNumberSet = if (rp.last_repair) |r|
                if (!rp.suppress_live_data and now_ns -| r.at_ns < NACK_SUPPRESSION_NS) r.sns else null
            else
                null;
            var repaired = msg.submessage.SequenceNumberSet{ .base = nack_set.base, .num_bits = nack_set.num_bits, .bitmap = std.mem.zeroes([8]u32) };

            // Helper: retransmit one change to this proxy (fragmented or not).
            //
            // `frag_budget` controls fragmented-sample retransmit behaviour:
            //   > 0 → send frag 1 + HEARTBEAT_FRAG (primes the reader's
            //         frag layout so it can issue NACK_FRAG immediately),
            //         then decrement budget.
            //   = 0 → send HEARTBEAT_FRAG only.
            //
            // Sending all DATA_FRAGs for every missing fragmented SN in one
            // ACKNACK response floods the reader's UDP receive buffer (default
            // ~208 KB; 500 × 7 × 16 KB = ~56 MB in one burst).  Limiting full
            // retransmits to one sample per ACKNACK cycle paces delivery:
            // each DATA_FRAG burst primes the reader with fragment layout so it
            // can NACK_FRAG the specific missing pieces, and the base advances
            // by one SN per cycle.  HEARTBEAT_FRAG for the rest lets the reader
            // request fragments it already has partial info for via NACK_FRAG.
            const retransmitChange = struct {
                fn call(w: *Self, proxy: *ReaderProxy, ch: *const CacheChange, s: *[SCRATCH_SIZE]u8, frag_budget: *usize) void {
                    w.tracer.submit(.{ .send_data = .{
                        .src_prefix = w.guid.prefix,
                        .dst_prefix = proxy.guid.prefix,
                        .writer_eid = w.guid.entity_id,
                        .reader_eid = proxy.guid.entity_id,
                        .sn = ch.sequence_number,
                        .key_hash = ch.key_hash,
                        .data_len = @intCast(ch.data.len),
                    } });
                    // A repair by reference is a new reference, with a hold
                    // of its own.
                    if (w.lendLocked(proxy, ch)) |ref| {
                        _ = w.sendRefToProxyLocked(proxy, ch, ref, s);
                        return;
                    }
                    if (w.fragmentsFor(proxy, ch)) {
                        const frag_size = w.fragSizeOf(proxy);
                        const num_frags: u32 = @intCast((ch.data.len + frag_size - 1) / frag_size);
                        if (proxy.bursts) {
                            // Every fragment: the path holds back what it can't take yet.
                            w.hb_count += 1;
                            _ = w.sendFragsToProxyLocked(proxy, ch, w.hb_count, s, 1);
                        } else if (frag_budget.* > 0) {
                            frag_budget.* -= 1;
                            w.hb_count += 1;
                            _ = w.sendFrag1ToProxyLocked(proxy, ch, w.hb_count, s);
                        } else {
                            w.hb_count += 1;
                            var b = MessageBuilder.init(s, w.guid.prefix);
                            b.addInfoDst(proxy.guid.prefix);
                            b.addHeartbeatFrag(proxy.guid.entity_id, w.guid.entity_id, ch.sequence_number, num_frags, w.hb_count);
                            for (proxy.effectiveLocators()) |loc| sendBuilder(w.transport, &loc, &b) catch {};
                        }
                    } else {
                        var b = MessageBuilder.init(s, w.guid.prefix);
                        b.addInfoDst(proxy.guid.prefix);
                        b.addInfoTs(ch.source_timestamp);
                        b.addData(.{
                            .reader_entity_id = proxy.guid.entity_id,
                            .writer_entity_id = w.guid.entity_id,
                            .writer_sn = ch.sequence_number,
                            .key_hash = inlineKeyHash(w.keyed, ch.key_hash),
                            .is_key = ch.kind != .alive,
                            .status_info = statusInfoFromKind(ch.kind),
                            .coherent_set_sn = ch.coherent_set_sn,
                            .group_seq_num = ch.group_seq_num,
                            .group_coherent_sn = ch.group_coherent_sn,
                            .writer_group_info = ch.writer_group_info,
                            .inline_qos_params = ch.inline_qos,
                            .lifespan = if (ch.kind == .alive) w.lifespan else null,
                        }, ch.data);
                        for (proxy.effectiveLocators()) |loc| sendBuilder(w.transport, &loc, &b) catch {};
                    }
                }
            }.call;

            // Retransmit explicitly NACKed changes (bitmap bits set to 1).
            // rp.start_sn guards against replaying pre-match data to VOLATILE readers.
            // Allow one full DATA_FRAG burst for the first fragmented SN the reader
            // has explicitly NACKed; this primes the reader with the fragment layout
            // it needs to construct NACK_FRAGs for any missing pieces.
            {
                var bitmap_frag_budget: usize = 1;
                var sn: SequenceNumber = nack_set.base;
                var bit: u32 = 0;
                while (bit < nack_set.num_bits) : ({
                    sn += 1;
                    bit += 1;
                }) {
                    if (!nack_set.contains(sn)) continue;
                    if (sn < rp.start_sn) continue;
                    // Don't retransmit changes that are still inside a coherent window.
                    if (self.isCoherentPendingSn(sn)) continue;
                    if (rp.unsent_from_sn) |from| if (sn >= from) {
                        held_count += 1;
                        continue;
                    };
                    if (recent) |r| if (r.contains(sn)) {
                        suppressed_count += 1;
                        // Still suppressed after this repair, until its own
                        // time is up.
                        repaired.set(sn);
                        continue;
                    };
                    const ch = self.cache.getChange(sn) orelse {
                        // Not a cached sample: resend it if it is a retained end
                        // marker, else GAP it so the reader stops asking.
                        if (sn < self.cache.next_sn) {
                            if (self.findEndMarkerLocked(sn)) |m| {
                                _ = self.sendEndMarkerToProxyLocked(rp, m, &scratch);
                            } else {
                                const gap_list = msg.submessage.SequenceNumberSet{
                                    .base = sn + 1,
                                    .num_bits = 0,
                                    .bitmap = std.mem.zeroes([8]u32),
                                };
                                var eg = MessageBuilder.init(&scratch, self.guid.prefix);
                                eg.addInfoDst(rp.guid.prefix);
                                eg.addGap(rp.guid.entity_id, self.guid.entity_id, sn, gap_list);
                                for (locs) |loc|
                                    sendBuilder(self.transport, &loc, &eg) catch {};
                            }
                            retransmit_count += 1;
                            repaired.set(sn);
                        }
                        continue;
                    };
                    retransmitChange(self, rp, ch, &scratch, &bitmap_frag_budget);
                    retransmit_count += 1;
                    repaired.set(sn);
                }
            }
            // A repair that left some SNs suppressed keeps their time: they
            // are not held back longer, and what it repaired now is
            // repaired again at most once before its own period ends.
            if (retransmit_count > 0) rp.last_repair = .{
                .at_ns = if (suppressed_count > 0) rp.last_repair.?.at_ns else now_ns,
                .sns = repaired,
            };

            // A non-final ACKNACK asks for a HEARTBEAT (§8.3.7.1.2 FinalFlag):
            // send one so the reader can NACK what it lacks by SN. Not when
            // all it NACKed was repaired too recently, or is still to be sent it
            // (held): that HEARTBEAT would draw the same NACK at once.
            if (!is_final and !(suppressed_count + held_count > 0 and retransmit_count == 0)) {
                // While suppress_live_data, the HB is capped at
                // history_floor_sn, and sent only if there is history left at
                // the base: announcing the live range would prompt the reader
                // to NACK for live data before its DataReader has flushed
                // history.  No HB either when all that's left at or above the
                // base is a coherent set still open: the reader would NACK SNs
                // this writer won't send until the set ends, and each NACK
                // would draw the same HEARTBEAT again.
                const effective_base = @max(nack_set.base, rp.start_sn);
                const announce_to = @min(self.cache.maxSn(), self.lastSentSnLocked());
                if (rp.reliable and !rp.suppress_live_data) {
                    if (announce_to >= effective_base) {
                        if (self.sendHeartbeatToProxyLocked(rp, false)) rp.heard = true;
                    }
                } else if (rp.reliable and @min(announce_to, rp.history_floor_sn) >= effective_base) {
                    if (self.sendHeartbeatToProxyLockedCapped(rp, false, rp.history_floor_sn)) rp.heard = true;
                }
            }
            // When data was retransmitted, follow with a Heartbeat so the reader
            // learns the current [first_sn, last_sn] range.  Required for KEEP_LAST
            // scenarios where first_sn > 1: the reader needs the Heartbeat to know
            // that early SNs are permanently evicted (virtual GAP unblocks buffered
            // pending changes).  Only sent when data was actually retransmitted to
            // avoid an AckNack ↔ Heartbeat busyloop when there is nothing to send.
            // While suppress_live_data, cap last_sn at history_floor_sn: the reader
            // needs the gap signal (first_sn for KEEP_LAST) but must not learn about
            // live SNs before the DataReader has flushed history.
            if (retransmit_count > 0) rp.last_ack_nack_count = count;
            if (retransmit_count > 0 and rp.reliable) {
                const sent = if (rp.suppress_live_data)
                    self.sendHeartbeatToProxyLockedCapped(rp, false, rp.history_floor_sn)
                else
                    self.sendHeartbeatToProxyLocked(rp, false);
                if (sent) rp.heard = true;
            }
            // A loss-reporting reader's first ACKNACK that drew no HEARTBEAT
            // above (an empty writer's, say) draws one now, so that it is
            // ready, the one sent at the match having perhaps come before it
            // had matched this writer. Its later ones need none: the reader
            // has had one it couldn't ignore.
            if (!rp.heard and rp.reports_loss and rp.reliable and !rp.suppress_live_data)
                rp.heard = self.sendHeartbeatToProxyLocked(rp, false);
            // A final answer that didn't cover what an acknowledgment wait
            // needs is followed by another request at once, not at the next
            // tick. Not after a repair, which was just followed by a
            // HEARTBEAT, nor while what was NACKed is held back as repaired
            // too recently: each request would draw the same NACK at once.
            // (A write blocked on RESOURCE_LIMITS asks again itself when the
            // answer wakes it: see admitWrite.)
            if (is_final and retransmit_count == 0 and suppressed_count == 0 and held_count == 0 and self.ack_waits.items.len > 0)
                self.solicitAckLocked(rp);
            break; // GUIDs are unique; no need to scan further
        }

        // See addMatchedReader's matching comment: capture under the lock.
        const ready_fn = self.protocol_ready_fn;
        const ready_ctx = self.protocol_ready_ctx;
        self.mu.unlock();

        if (probe_cleared) |prefix| {
            if (self.probe_result_fn) |f| f(self.probe_result_ctx.?, prefix, true);
        }
        if (newly_ready_guid) |guid| {
            if (ready_fn) |f| f(ready_ctx.?, guid, true);
        }
    }

    fn sendChangeToAllLocked(self: *Self, ch: *const CacheChange, send_trailing_hb: bool) void {
        log.rtps.debug("StatefulWriter({x}): sendChangeToAll sn={} to {} readers", .{
            self.guid.entity_id.entity_key, ch.sequence_number, self.reader_proxies.items.len,
        });
        // Each reader's path decides whether it gets the sample whole or in
        // fragments (setPathLocked): those fragmented go first, under the
        // lock, then those sent it whole.
        var any_fragmented = false;
        var any_whole = false;
        for (self.reader_proxies.items) |*rp| {
            if (self.fragmentsFor(rp, ch)) any_fragmented = true else any_whole = true;
        }
        if (any_fragmented) {
            // Increment once; all proxies share the same HEARTBEAT_FRAG count for
            // this send event (mirrors how sendHeartbeat works for HEARTBEAT).
            self.hb_count += 1;
        }
        const hb_count_snap = self.hb_count;

        if (any_fragmented) {
            var scratch: [SCRATCH_SIZE]u8 = undefined;
            for (self.reader_proxies.items) |*rp| {
                if (!self.fragmentsFor(rp, ch)) continue;
                // A held proxy gets this from its resume, in SN order.
                if (rp.suppress_live_data or rp.unsent_from_sn != null) continue;
                if (deferToSenderLocked(rp, ch.sequence_number)) continue;
                const locs = rp.effectiveLocators();
                if (locs.len == 0) continue;
                log.rtps.debug("StatefulWriter({x}): sending sn={} to {} locator(s) reader_eid={x}|{x:0>2}", .{
                    self.guid.entity_id.entity_key, ch.sequence_number,            locs.len,
                    rp.guid.entity_id.entity_key,   rp.guid.entity_id.entity_kind,
                });
                self.tracer.submit(.{ .send_data = .{
                    .src_prefix = self.guid.prefix,
                    .dst_prefix = rp.guid.prefix,
                    .writer_eid = self.guid.entity_id,
                    .reader_eid = rp.guid.entity_id,
                    .sn = ch.sequence_number,
                    .key_hash = ch.key_hash,
                    .data_len = @intCast(ch.data.len),
                } });
                // A same-host reader lent the payload gets one DATA, however
                // large the sample.
                if (self.lendLocked(rp, ch)) |ref| {
                    const trailing_hb = trailingHeartbeatLocked(rp, ch);
                    if (!self.sendRefToProxyLocked(rp, ch, ref, &scratch)) rp.live_lost = true;
                    if (trailing_hb and rp.reliable and send_trailing_hb) _ = self.sendHeartbeatToProxyLocked(rp, false);
                    continue;
                }
                const trailing_hb = trailingHeartbeatLocked(rp, ch);
                // Reliable readers: send only frag 1 + HEARTBEAT_FRAG.  The reader
                // NACK_FRAGs the remaining fragments on demand.  Sending all N frags
                // in the live path would saturate the reader's UDP recv buffer when
                // a NACK_FRAG recovery burst (N-1 frags) is still in flight; a
                // shared-memory lane likewise. A path that holds back what it
                // has no room for (ReaderProxy.bursts) gets every fragment.
                if (rp.reliable and !rp.bursts) {
                    if (!self.sendFrag1ToProxyLocked(rp, ch, hb_count_snap, &scratch))
                        self.holdUnsentLocked(rp, ch.sequence_number);
                } else if (self.sendFragsToProxyLocked(rp, ch, hb_count_snap, &scratch, 1)) |frag| {
                    // Its resume carries on from this fragment.
                    self.holdUnsentLocked(rp, ch.sequence_number);
                    rp.unsent_frag = frag;
                } else if (rp.bursts and trailing_hb and rp.reliable and send_trailing_hb) {
                    // Not the SN after its last: as for a sample sent whole.
                    _ = self.sendHeartbeatToProxyLocked(rp, false);
                }
            }
            // self.mu is held throughout this branch (no unlock above), so
            // ch is still valid here -- unlike the non-fragmented branch
            // below, which must use its own pre-captured ch_sn instead (see
            // its matching comment).
            if (ch.sequence_number > self.last_flushed_sn)
                self.last_flushed_sn = ch.sequence_number;
        }
        // With no reader at all, this marks the change flushed.
        if (any_whole or !any_fragmented) {
            // Snapshot everything this loop needs, then release self.mu before
            // touching the transport: MemoryTransport (used by
            // IntraProcessDelivery, zzdds's own DCPS conformance-testing
            // harness) delivers synchronously and can reenter a matched
            // reader's own locked code (StatefulReader.isWriterMatched/
            // handleData) from inside sendIovecs -- which, combined with the
            // reader's own reader.mu -> writer.mu path (addMatchedWriter ->
            // sendAckNackUnlocked), is a genuine writer.mu <-> reader.mu
            // lock-order cycle (confirmed via TSan). Only this non-fragmented
            // branch is covered -- the fragmented path above and the other
            // sendHeartbeatToProxyLocked* call sites are unchanged/still
            // locked; see reader_sm.zig's matching sendAckNackUnlocked
            // comment for the other half of the cycle this closes.
            const ProxySnapshot = struct {
                guid: Guid,
                match_id: u64,
                start_sn: SequenceNumber,
                locs: [8]Locator = undefined,
                n_locs: usize = 0,
                hb: ?struct { last_sn: SequenceNumber, cache_first: SequenceNumber, count: i32 } = null,
                /// The DATA would block: hold the proxy once relocked.
                blocked: bool = false,
                /// The DATA was lost at the reader (ReaderProxy.live_lost).
                lost: bool = false,
            };
            const cache_last = self.lastAvailableSnLocked();
            const cache_first = self.firstAvailableSnLocked();

            const snaps = self.alloc.alloc(ProxySnapshot, self.reader_proxies.items.len) catch {
                self.sendChangeToAllNonFragLockedFallback(ch);
                if (ch.sequence_number > self.last_flushed_sn) self.last_flushed_sn = ch.sequence_number;
                return;
            };
            defer self.alloc.free(snaps);
            // ch may become invalid once self.mu is released (e.g. a
            // concurrent write() or KEEP_LAST eviction) -- retain its payload
            // and copy its fixed fields out now while still locked.
            const held = ch.payload().retain();
            defer held.release();
            var n_snaps: usize = 0;

            for (self.reader_proxies.items) |*rp| {
                if (self.fragmentsFor(rp, ch)) continue;
                if (rp.suppress_live_data or rp.unsent_from_sn != null) continue;
                if (deferToSenderLocked(rp, ch.sequence_number)) continue;
                const locs = rp.effectiveLocators();
                if (locs.len == 0) continue;
                log.rtps.debug("StatefulWriter({x}): sending sn={} to {} locator(s) reader_eid={x}|{x:0>2}", .{
                    self.guid.entity_id.entity_key, ch.sequence_number,            locs.len,
                    rp.guid.entity_id.entity_key,   rp.guid.entity_id.entity_kind,
                });
                self.tracer.submit(.{ .send_data = .{
                    .src_prefix = self.guid.prefix,
                    .dst_prefix = rp.guid.prefix,
                    .writer_eid = self.guid.entity_id,
                    .reader_eid = rp.guid.entity_id,
                    .sn = ch.sequence_number,
                    .key_hash = ch.key_hash,
                    .data_len = @intCast(ch.data.len),
                } });
                // By reference, under the lock: a shared-memory send never
                // re-enters a reader.
                if (self.lendLocked(rp, ch)) |ref| {
                    var scratch: [SCRATCH_SIZE]u8 = undefined;
                    const trailing_hb = trailingHeartbeatLocked(rp, ch);
                    if (!self.sendRefToProxyLocked(rp, ch, ref, &scratch)) rp.live_lost = true;
                    if (trailing_hb and rp.reliable and send_trailing_hb) _ = self.sendHeartbeatToProxyLocked(rp, false);
                    continue;
                }
                var s = &snaps[n_snaps];
                s.* = .{ .guid = rp.guid, .match_id = rp.match_id, .start_sn = rp.start_sn };
                s.n_locs = @min(locs.len, s.locs.len);
                @memcpy(s.locs[0..s.n_locs], locs[0..s.n_locs]);
                // Follow each DATA with a non-final HEARTBEAT so the reader learns
                // the current [first_sn, last_sn] range and replies with ACKNACK.
                // Required for reliable delivery: implementations such as OpenDDS
                // gate sample delivery on receiving a confirming HEARTBEAT.
                // Skip for BEST_EFFORT proxies: they never send AckNack, and for
                // a loss-reporting reader sent the SN after its last
                // (trailingHeartbeatLocked). Callers that flush a whole coherent set at once pass false here and
                // send ONE heartbeat after all samples instead; this prevents the
                // per-DATA heartbeat from triggering a premature coherent WIP flush
                // on the subscriber side before all set samples have arrived.
                if (trailingHeartbeatLocked(rp, ch) and rp.reliable and send_trailing_hb) {
                    self.hb_count += 1;
                    s.hb = .{ .last_sn = cache_last, .cache_first = cache_first, .count = self.hb_count };
                }
                // Until relocked, sends to it wait for this one.
                if (self.resume_held) rp.sending_sn = ch.sequence_number;
                n_snaps += 1;
            }

            const ch_sn = ch.sequence_number;
            const ch_key_hash = ch.key_hash;
            const ch_kind = ch.kind;
            const ch_coherent_set_sn = ch.coherent_set_sn;
            const ch_group_seq_num = ch.group_seq_num;
            const ch_group_coherent_sn = ch.group_coherent_sn;
            const ch_writer_group_info = ch.writer_group_info;
            // Held, like the payload, by `held`.
            const ch_inline_qos = ch.inline_qos;
            const ch_source_timestamp = ch.source_timestamp;
            const self_guid = self.guid;
            const self_lifespan = self.lifespan;
            const self_transport = self.transport;
            const self_keyed = self.keyed;
            const self_hold = self.resume_held;

            self.mu.unlock();

            for (snaps[0..n_snaps]) |*s| {
                var scratch: [SCRATCH_SIZE]u8 = undefined;
                var b = MessageBuilder.init(&scratch, self_guid.prefix);
                b.addInfoDst(s.guid.prefix);
                b.addInfoTs(ch_source_timestamp);
                b.addData(.{
                    .reader_entity_id = s.guid.entity_id,
                    .writer_entity_id = self_guid.entity_id,
                    .writer_sn = ch_sn,
                    .key_hash = inlineKeyHash(self_keyed, ch_key_hash),
                    .is_key = ch_kind != .alive,
                    .status_info = statusInfoFromKind(ch_kind),
                    .coherent_set_sn = ch_coherent_set_sn,
                    .group_seq_num = ch_group_seq_num,
                    .group_coherent_sn = ch_group_coherent_sn,
                    .writer_group_info = ch_writer_group_info,
                    .inline_qos_params = ch_inline_qos,
                    .lifespan = if (ch_kind == .alive) self_lifespan else null,
                }, held.bytes);
                switch (sendDataBuilder(self_transport, s.locs[0..s.n_locs], &b, self_hold)) {
                    .sent => {},
                    .blocked => {
                        s.blocked = true;
                        continue;
                    },
                    .dropped => s.lost = true,
                }
                if (s.hb) |hb| {
                    self.sendHeartbeatUnlocked(s.guid, s.start_sn, s.locs[0..s.n_locs], false, hb.last_sn, hb.count, hb.cache_first);
                }
            }

            // Relock before touching self.last_flushed_sn (a plain field,
            // needs the same protection as any other self.* mutation) --
            // and use ch_sn (captured before the unlock above), not
            // ch.sequence_number: a concurrent write() during the unlocked
            // send loop above can evict/reallocate the cache's backing
            // storage, leaving `ch` a dangling pointer even after mu is
            // held again (Greptile PR #64 finding -- confirmed real).
            self.mu.lock();
            if (ch_sn > self.last_flushed_sn) self.last_flushed_sn = ch_sn;
            for (snaps[0..n_snaps]) |s| {
                if (!self_hold and !s.lost) continue;
                const rp = self.findMatchLocked(.{ .guid = s.guid, .id = s.match_id }) orelse continue;
                if (s.lost) rp.live_lost = true;
                if (self_hold) self.endSendLocked(rp, ch_sn, s.blocked);
            }
        }
    }

    /// Rare-path fallback for sendChangeToAllLocked's non-fragmented branch
    /// when the snapshot/payload-copy allocation fails.
    ///
    /// Does NOT send anything -- an earlier version of this function sent
    /// synchronously while still holding self.mu, exactly reintroducing the
    /// writer.mu/reader.mu lock-order-inversion the unlock-before-send
    /// restructuring above exists to close: MemoryTransport (used by
    /// IntraProcessDelivery, zzdds's own conformance-testing harness)
    /// delivers synchronously and can reenter a matched reader's own locked
    /// code from inside sendIovecs, which combined with the reader's own
    /// reader.mu -> writer.mu path is a genuine deadlock, not just a
    /// theoretical race (confirmed real: Greptile PR #64 review). There's
    /// no unlock/retry option here either -- we're already in the allocator
    /// failure path that would be needed to build a safe-to-unlock snapshot.
    ///
    /// Silently skipping this one live push is safe: this change (`ch`) is
    /// already durably in `self.cache` by the time sendChangeToAllLocked
    /// runs, so RELIABLE proxies still receive it via the writer's regular
    /// HEARTBEAT -> ACKNACK -> retransmission cycle, just not on this call.
    /// BEST_EFFORT proxies have no such recovery path, but BEST_EFFORT
    /// readers are spec-defined to tolerate exactly this kind of drop.
    fn sendChangeToAllNonFragLockedFallback(self: *Self, ch: *const CacheChange) void {
        log.rtps.warn("StatefulWriter({x}): OOM building the unlocked-send snapshot for sn={} -- skipping this live push; RELIABLE proxies will catch up via HEARTBEAT/ACKNACK retransmission, BEST_EFFORT proxies may miss this sample", .{
            self.guid.entity_id.entity_key, ch.sequence_number,
        });
    }

    /// Like sendHeartbeatToProxyLockedWithLastSnAndFirstSn, but for the case
    /// where self.mu has already been released (see sendChangeToAllLocked's
    /// non-fragmented branch): takes already-locked snapshots instead of a
    /// live *const ReaderProxy / self.hb_count / self.cache.minSn(), and
    /// only implements the first_sn_override=null subset
    /// of that function's GAP logic (the only branch reachable from this
    /// caller). Every other heartbeat call site is unaffected and still
    /// goes through the locked family unchanged.
    fn sendHeartbeatUnlocked(
        self: *Self,
        rp_guid: Guid,
        rp_start_sn: SequenceNumber,
        locs: []const Locator,
        final: bool,
        last_sn: SequenceNumber,
        hb_count: i32,
        cache_first: SequenceNumber,
    ) void {
        if (locs.len == 0) return;
        const hb_first_sn = hbFirstSn(cache_first, last_sn, rp_start_sn, null);
        // See sendHeartbeatToProxyLockedWithLastSnAndFirstSn's matching
        // comment: first_sn == last_sn + 1 is the legal empty-offer range,
        // not malformed.
        if (last_sn > 0 and hb_first_sn > last_sn + 1) return;
        var scratch: [SCRATCH_SIZE]u8 = undefined;
        var b = MessageBuilder.init(&scratch, self.guid.prefix);
        b.addInfoDst(rp_guid.prefix);
        if (cache_first > 0 and rp_start_sn > 0 and cache_first > rp_start_sn) {
            const gap_list = msg.submessage.SequenceNumberSet{
                .base = cache_first,
                .num_bits = 0,
                .bitmap = std.mem.zeroes([8]u32),
            };
            b.addGap(rp_guid.entity_id, self.guid.entity_id, rp_start_sn, gap_list);
        }
        b.addHeartbeat(rp_guid.entity_id, self.guid.entity_id, hb_first_sn, last_sn, hb_count, final, false);
        for (locs) |loc| {
            sendBuilder(self.transport, &loc, &b) catch |err| switch (err) {
                error.UnsupportedLocatorKind => {},
                else => log.rtps.warn("StatefulWriter.addMatchedReader: heartbeat error: {}", .{err}),
            };
        }
    }

    /// Send a fragmented change to a single reader proxy as DATA_FRAG
    /// datagrams, fragments `first_frag` to N, followed by one HEARTBEAT_FRAG
    /// (§8.4.14), except on a bursting path, which needs none. On a
    /// loss-reporting path it stops at a fragment lost.  Called under self.mu.  Returns the fragment that would
    /// block (sendDataIovecs), which the reader is to be sent from, with
    /// those after it; null once all are sent.
    fn sendFragsToProxyLocked(
        self: *Self,
        rp: *ReaderProxy,
        ch: *const CacheChange,
        hb_count: i32,
        scratch: *[SCRATCH_SIZE]u8,
        first_frag: u32,
    ) ?u32 {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) return null;

        const frag_size: usize = self.fragSizeOf(rp);
        const data_size: u32 = @intCast(ch.data.len);
        const num_frags: u32 = @intCast((ch.data.len + frag_size - 1) / frag_size);

        var frag_num: u32 = first_frag;
        var offset: usize = @as(usize, first_frag - 1) * frag_size;
        while (offset < ch.data.len) : ({
            frag_num += 1;
            offset += frag_size;
        }) {
            const this_len = @min(frag_size, ch.data.len - offset);
            var b = MessageBuilder.init(scratch, self.guid.prefix);
            b.addInfoDst(rp.guid.prefix);
            if (frag_num == 1) b.addInfoTs(ch.source_timestamp);
            // Inline QoS (RTPS §9.6.3) belongs only on fragment 1 — later fragments
            // are pure data continuation; the reassembled sample carries the QoS.
            b.addDataFrag(.{
                .reader_entity_id = rp.guid.entity_id,
                .writer_entity_id = self.guid.entity_id,
                .writer_sn = ch.sequence_number,
                .fragment_starting_num = frag_num,
                .fragments_in_submessage = 1,
                .fragment_size = @intCast(frag_size),
                .data_size = data_size,
                .key_hash = if (frag_num == 1) inlineKeyHash(self.keyed, ch.key_hash) else null,
                .status_info = if (frag_num == 1) statusInfoFromKind(ch.kind) else null,
                .coherent_set_sn = if (frag_num == 1) ch.coherent_set_sn else null,
                .group_seq_num = if (frag_num == 1) ch.group_seq_num else null,
                .group_coherent_sn = if (frag_num == 1) ch.group_coherent_sn else null,
                .writer_group_info = if (frag_num == 1) ch.writer_group_info else null,
                .lifespan = if (frag_num == 1 and ch.kind == .alive) self.lifespan else null,
            }, ch.data[offset..][0..this_len]);
            switch (sendDataBuilder(self.transport, locs, &b, self.resume_held)) {
                .sent => {},
                .blocked => return frag_num,
                // The reader can't complete the sample: the rest would only
                // fill its lane. A reliable one is repaired after the next
                // HEARTBEAT, as for a sample sent whole.
                .dropped => if (rp.reports_loss) {
                    rp.live_lost = true;
                    return null;
                },
            }
        }

        // A bursting path delivered every fragment, or said it didn't.
        if (rp.bursts) return null;
        // HEARTBEAT_FRAG tells the reader all fragments 1..num_frags are available.
        var b = MessageBuilder.init(scratch, self.guid.prefix);
        b.addInfoDst(rp.guid.prefix);
        b.addHeartbeatFrag(rp.guid.entity_id, self.guid.entity_id, ch.sequence_number, num_frags, hb_count);
        for (locs) |loc| sendBuilder(self.transport, &loc, &b) catch {};
        return null;
    }

    /// Send only fragment 1 of a fragmented change followed by a HEARTBEAT_FRAG.
    /// Used for reliable readers in the live write path so that a NACK_FRAG
    /// recovery burst (frags 2..N) already in flight cannot overlap with a fresh
    /// full-fragment burst and overflow the reader's UDP recv buffer.
    /// False when fragment 1 would block, as for sendFragsToProxyLocked.
    fn sendFrag1ToProxyLocked(
        self: *Self,
        rp: *ReaderProxy,
        ch: *const CacheChange,
        hb_count: i32,
        scratch: *[SCRATCH_SIZE]u8,
    ) bool {
        const locs = rp.effectiveLocators();
        if (locs.len == 0) return true;

        const frag_size: usize = self.fragSizeOf(rp);
        const num_frags: u32 = @intCast((ch.data.len + frag_size - 1) / frag_size);

        {
            var b = MessageBuilder.init(scratch, self.guid.prefix);
            b.addInfoDst(rp.guid.prefix);
            b.addInfoTs(ch.source_timestamp);
            b.addDataFrag(.{
                .reader_entity_id = rp.guid.entity_id,
                .writer_entity_id = self.guid.entity_id,
                .writer_sn = ch.sequence_number,
                .fragment_starting_num = 1,
                .fragments_in_submessage = 1,
                .fragment_size = @intCast(frag_size),
                .data_size = @intCast(ch.data.len),
                .key_hash = inlineKeyHash(self.keyed, ch.key_hash),
                .status_info = statusInfoFromKind(ch.kind),
                .coherent_set_sn = ch.coherent_set_sn,
                .group_seq_num = ch.group_seq_num,
                .group_coherent_sn = ch.group_coherent_sn,
                .writer_group_info = ch.writer_group_info,
                .lifespan = if (ch.kind == .alive) self.lifespan else null,
            }, ch.data[0..@min(frag_size, ch.data.len)]);
            switch (sendDataBuilder(self.transport, locs, &b, self.resume_held)) {
                .sent => {},
                .blocked => return false,
                // As for sendFragsToProxyLocked.
                .dropped => if (rp.reports_loss) {
                    rp.live_lost = true;
                },
            }
        }
        {
            var hb = MessageBuilder.init(scratch, self.guid.prefix);
            hb.addInfoDst(rp.guid.prefix);
            hb.addHeartbeatFrag(rp.guid.entity_id, self.guid.entity_id, ch.sequence_number, num_frags, hb_count);
            for (locs) |loc| sendBuilder(self.transport, &loc, &hb) catch {};
        }
        return true;
    }

    /// Handle an incoming NACK_FRAG from a matched reader.
    /// Retransmits the specific fragments requested by the bitmap.
    pub fn handleNackFrag(
        self: *Self,
        reader_guid: Guid,
        writer_sn: SequenceNumber,
        frag_set: msg.submessage.FragmentNumberSet,
        count: i32,
    ) void {
        self.mu.lock();
        defer self.mu.unlock();

        const ch = self.cache.getChange(writer_sn) orelse return;

        for (self.reader_proxies.items) |*rp| {
            if (!rp.guid.eql(reader_guid)) continue;
            // Fragmented for this reader's path, at its fragment size.
            const frag_size: usize = self.fragSizeOf(rp);
            if (!self.fragmentsFor(rp, ch)) return;

            // Stale NACK_FRAG suppression (§8.3.8.12): ignore if count is not
            // strictly greater than the last accepted count from this reader.
            if (rp.last_nack_frag_count) |last| {
                const diff: i32 = @bitCast(@as(u32, @bitCast(count)) -% @as(u32, @bitCast(last)));
                if (diff <= 0) return;
            }
            rp.last_nack_frag_count = count;
            const locs = rp.effectiveLocators();
            if (locs.len == 0) return;

            var scratch: [SCRATCH_SIZE]u8 = undefined;
            const data_size: u32 = @intCast(ch.data.len);
            const num_frags: u32 = @intCast((ch.data.len + frag_size - 1) / frag_size);

            var frag_num: u32 = frag_set.base;
            const end_frag = frag_set.base + frag_set.num_bits;
            while (frag_num < end_frag) : (frag_num += 1) {
                if (!frag_set.contains(frag_num)) continue;
                const offset: usize = @as(usize, frag_num - 1) * frag_size;
                if (offset >= ch.data.len) break;
                const this_len = @min(frag_size, ch.data.len - offset);
                var b = MessageBuilder.init(&scratch, self.guid.prefix);
                b.addInfoDst(rp.guid.prefix);
                b.addDataFrag(.{
                    .reader_entity_id = rp.guid.entity_id,
                    .writer_entity_id = self.guid.entity_id,
                    .writer_sn = writer_sn,
                    .fragment_starting_num = frag_num,
                    .fragments_in_submessage = 1,
                    .fragment_size = @intCast(frag_size),
                    .data_size = data_size,
                    .key_hash = if (frag_num == 1) inlineKeyHash(self.keyed, ch.key_hash) else null,
                    .status_info = if (frag_num == 1) statusInfoFromKind(ch.kind) else null,
                    .coherent_set_sn = if (frag_num == 1) ch.coherent_set_sn else null,
                    .group_seq_num = if (frag_num == 1) ch.group_seq_num else null,
                    .group_coherent_sn = if (frag_num == 1) ch.group_coherent_sn else null,
                    .writer_group_info = if (frag_num == 1) ch.writer_group_info else null,
                    .lifespan = if (frag_num == 1 and ch.kind == .alive) self.lifespan else null,
                }, ch.data[offset..][0..this_len]);
                // A loss-reporting path that drops one has no room for the
                // rest: the next sample's HEARTBEAT asks for them again.
                if (sendDataBuilder(self.transport, locs, &b, false) == .dropped and rp.reports_loss) {
                    rp.live_lost = true;
                    break;
                }
            }

            // Follow retransmit with a HEARTBEAT_FRAG.
            self.hb_count += 1;
            var b = MessageBuilder.init(&scratch, self.guid.prefix);
            b.addInfoDst(rp.guid.prefix);
            b.addHeartbeatFrag(rp.guid.entity_id, self.guid.entity_id, writer_sn, num_frags, self.hb_count);
            for (locs) |loc| sendBuilder(self.transport, &loc, &b) catch {};
            return;
        }
    }

    // ── End-of-coherent-set markers ───────────────────────────────────────────

    fn findEndMarkerLocked(self: *const Self, sn: SequenceNumber) ?EndMarker {
        for (self.end_markers.items) |m| {
            if (m.sn == sn) return m;
        }
        return null;
    }

    /// Drop markers whose set's samples are all gone from the cache and that
    /// every reliable reader has acknowledged; then enforce MAX_END_MARKERS.
    /// A marker still waiting for the publisher's combined send
    /// (pending_eoc_sn) stays: takeEOCProxyInfos reads its group fields, and a
    /// GROUP writer that wrote nothing in the set, with only best-effort
    /// readers, would otherwise lose it as soon as it was added. So does one
    /// a held proxy is still to be sent.
    fn retireEndMarkersLocked(self: *Self) void {
        var i: usize = 0;
        while (i < self.end_markers.items.len) {
            const m = self.end_markers.items[i];
            const set_cached = self.cache.hasWriterChangeIn(m.first_sn, m.last_sn);
            if (!set_cached and m.sn != self.pending_eoc_sn and self.allProxiesAckedLocked(m.sn) and
                !self.holdsLocked(m.sn))
            {
                _ = self.end_markers.orderedRemove(i);
            } else {
                i += 1;
            }
        }
        // Over the cap, drop the oldest markers whose sets have left the cache.
        var excess = self.end_markers.items.len -| MAX_END_MARKERS;
        i = 0;
        while (excess > 0 and i < self.end_markers.items.len) {
            const m = self.end_markers.items[i];
            if (self.cache.hasWriterChangeIn(m.first_sn, m.last_sn) or m.sn == self.pending_eoc_sn) {
                i += 1;
            } else {
                _ = self.end_markers.orderedRemove(i);
                excess -= 1;
            }
        }
    }

    /// Whether a held proxy is still to be sent `sn`, or a send under way may
    /// hold one from `sn` or earlier. Caller holds `mu`.
    fn holdsLocked(self: *const Self, sn: SequenceNumber) bool {
        for (self.reader_proxies.items) |rp| {
            if (rp.unsent_from_sn) |from| if (from <= sn) return true;
            if (rp.sending_sn) |from| if (from <= sn) return true;
        }
        return false;
    }

    /// Lowest SN this writer can still send: its oldest cached sample or
    /// retained end marker.  With neither, one past the last change dropped
    /// as acknowledged, or else 0.
    fn firstAvailableSnLocked(self: *const Self) SequenceNumber {
        const min = self.cache.minSn();
        const cache_first = if (min == 0 and self.trimmed_through > 0) self.trimmed_through + 1 else min;
        if (self.end_markers.items.len == 0) return cache_first;
        const marker_first = self.end_markers.items[0].sn;
        return if (cache_first == 0) marker_first else @min(cache_first, marker_first);
    }

    /// Highest SN this writer can still send, or has dropped as acknowledged:
    /// its newest cached sample or retained end marker.  0 when it has neither.
    fn lastAvailableSnLocked(self: *const Self) SequenceNumber {
        const cache_last = @max(self.cache.maxSn(), self.trimmed_through);
        if (self.end_markers.items.len == 0) return cache_last;
        return @max(cache_last, self.end_markers.items[self.end_markers.items.len - 1].sn);
    }

    /// First SN readers have not been sent: the start of a coherent set still
    /// open (its SNs, and any written while publications were suspended, go
    /// out when it ends), else the next SN to be written.  A VOLATILE reader
    /// matching now starts here, so it gets an open set whole: the set is
    /// published when it ends, after the match.  Starting it at the next SN
    /// instead put its floor inside the set, whose samples it then received
    /// below that floor.
    fn firstUnsentSnLocked(self: *const Self) SequenceNumber {
        if (self.coherent_active and self.coherent_pending_sns.items.len > 0)
            return self.coherent_pending_sns.items[0];
        return self.cache.next_sn;
    }

    /// Highest SN readers have been sent: lastAvailableSnLocked, short of a
    /// coherent set still open, whose SNs go out only when it ends.  What a
    /// HEARTBEAT may announce without drawing NACKs the writer must refuse.
    fn lastSentSnLocked(self: *const Self) SequenceNumber {
        const last = self.lastAvailableSnLocked();
        return if (self.coherent_active) @min(last, self.last_flushed_sn) else last;
    }

    /// Sends `m` to `rp`. False when it would block and the writer holds
    /// readers, as sendDataIovecs: the caller holds `rp` from `m.sn` where it
    /// can, since a best-effort reader that misses a marker cannot have it
    /// repaired.
    fn sendEndMarkerToProxyLocked(self: *Self, rp: *const ReaderProxy, m: EndMarker, scratch: *[SCRATCH_SIZE]u8) bool {
        var b = MessageBuilder.init(scratch, self.guid.prefix);
        b.addInfoDst(rp.guid.prefix);
        b.addData(m.dataParams(rp.guid.entity_id, self.guid.entity_id, rp.needs_pid_coherent_set_marker), &.{});
        return sendDataBuilder(self.transport, rp.effectiveLocators(), &b, self.resume_held) != .blocked;
    }

    /// Returns true if `sn` is inside the current coherent window and should
    /// not be sent or retransmitted until endCoherentSet() is called.
    fn isCoherentPendingSn(self: *const Self, sn: SequenceNumber) bool {
        if (!self.coherent_active) return false;
        for (self.coherent_pending_sns.items) |pending| {
            if (pending == sn) return true;
        }
        return false;
    }

    /// Start a coherent set window.
    /// `is_coherent_window`: true when called from begin_coherent_changes (marks the
    /// current buffer depth as the coherent window start so that pre-suspension writes
    /// are not incorrectly tagged as part of the coherent set on endCoherentSet).
    /// false when called from suspend_publications (activates buffering only).
    pub fn beginCoherentSet(self: *Self, is_coherent_window: bool) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (is_coherent_window and self.coherent_active) {
            // Already buffering from suspend_publications — record where the actual
            // coherent window begins so pre-window writes flush without coherent QoS.
            self.coherent_window_start = self.coherent_pending_sns.items.len;
        } else {
            self.coherent_active = true;
        }
    }

    /// Returns the number of samples buffered in the coherent window (i.e. those that
    /// will be tagged with coherent-set inline QoS on the next endCoherentSet).
    /// Used by the publisher to pre-compute the group-wide last GSN before flushing.
    pub fn coherentWindowPendingCount(self: *Self) usize {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.coherent_pending_sns.items.len < self.coherent_window_start) return 0;
        return self.coherent_pending_sns.items.len - self.coherent_window_start;
    }

    /// Flush a deferred coherent/ordered batch.
    ///   .full           — PID_COHERENT_SET + PID_GROUP_SEQ_NUM + PID_GROUP_COHERENT_SET
    ///                     + PID_WRITER_GROUP_INFO (GROUP scope)
    ///   .coherent_only  — PID_COHERENT_SET only (INSTANCE/TOPIC scope coherent_access)
    ///   .group_seq_only — PID_GROUP_SEQ_NUM only (ordered_access without coherent_access)
    ///   .none           — no inline QoS (resume_publications)
    /// `resuspend`: if true, re-arms coherent_active=true before releasing the lock so
    /// that concurrent write() calls never observe a window where suspension is inactive.
    ///
    /// When coherent_window_start > 0, items [0..coherent_window_start) were written
    /// during suspension before begin_coherent_changes and are flushed without coherent
    /// QoS; only items [coherent_window_start..) belong to the coherent set.
    /// `publisher_gsn`: when non-null, points to the publisher's shared GSN counter.
    /// All writers in the same publisher flush with sequentially assigned GSNs drawn
    /// from this shared counter, ensuring global write-order across writers in a
    /// GROUP_PRESENTATION coherent set.  When null, the writer uses its own per-writer
    /// counter (standalone writer usage — single-writer publishers or direct tests).
    /// `group_set`: mode .full only — the publisher's group coherent set, shared by
    /// all its writers (RTPS 2.5 §8.7.6).  Every writer, including one that wrote
    /// nothing in the set, ends it with an End Coherent Set marker.  Null = a
    /// standalone writer, whose set is its own samples.
    ///
    /// The coherent modes end the set with an end marker (EndMarker).  With
    /// `defer_eoc`, its DATA and HEARTBEATs are left for the publisher's
    /// takeEOCProxyInfos/sendCombinedEOCData/flushGroupEOCHBOnly.
    pub fn endCoherentSet(self: *Self, mode: history_mod.CoherentFlushMode, resuspend: bool, publisher_gsn: ?*i64, group_set: ?history_mod.GroupCoherentSet, defer_eoc: bool) void {
        self.mu.lock();
        defer self.mu.unlock();
        // Last before unlocking: what the set sent may already be acknowledged.
        defer self.trimAckedLocked();
        self.coherent_active = false;
        defer if (resuspend) {
            self.coherent_active = true;
        };
        defer self.coherent_pending_sns.clearRetainingCapacity();

        const window_start = self.coherent_window_start;
        self.coherent_window_start = 0;

        const all_sns = self.coherent_pending_sns.items;
        const ends_group_set = mode == .full and group_set != null;
        if (all_sns.len == 0 and !ends_group_set) return;

        // Flush pre-window writes (from suspension before begin_coherent_changes)
        // without coherent QoS — they are not part of the coherent set.
        for (all_sns[0..window_start]) |sn| {
            if (self.cache.getChange(sn)) |ch| self.sendChangeToAllLocked(ch, true);
        }

        const coherent_sns = all_sns[window_start..];
        if (coherent_sns.len == 0 and !ends_group_set) return;

        const n: i64 = @intCast(coherent_sns.len);
        // Standalone GROUP writer: its set is its own samples.
        var group: ?history_mod.GroupCoherentSet = group_set;
        if (mode != .none and coherent_sns.len > 0) {
            const first_sn = coherent_sns[0];
            // PID_COHERENT_SET: the first SN of the set, on every sample.
            if (mode == .full or mode == .coherent_only) {
                for (coherent_sns) |sn| {
                    for (self.cache.changes.items) |*ch| {
                        if (ch.sequence_number == sn) {
                            ch.coherent_set_sn = first_sn;
                            break;
                        }
                    }
                }
            }
            // PID_GROUP_SEQ_NUM, and for GROUP coherent sets PID_GROUP_COHERENT_SET
            // and PID_WRITER_GROUP_INFO, on every sample (RTPS 2.5 §8.7.6).  Always
            // assigned, even with no reader matched: late-joining readers get them
            // through NACK repair.
            if (mode == .full or mode == .group_seq_only) {
                const base_gsn = if (publisher_gsn) |pg| pg.* else self.group_seq_num_counter;
                if (mode == .full and group == null) {
                    var own = [_]EntityId{self.guid.entity_id};
                    group = .{
                        .first_gsn = base_gsn + 1,
                        .end_gsn = base_gsn + n + 1,
                        .writer_group_info = guid_mod.groupDigest(&own),
                    };
                }
                for (coherent_sns, 1..) |sn, i| {
                    for (self.cache.changes.items) |*ch| {
                        if (ch.sequence_number == sn) {
                            ch.group_seq_num = base_gsn + @as(i64, @intCast(i));
                            if (group) |g| {
                                ch.group_coherent_sn = g.first_gsn;
                                ch.writer_group_info = g.writer_group_info;
                            }
                            break;
                        }
                    }
                }
                if (publisher_gsn) |pg| {
                    pg.* += n;
                } else {
                    self.group_seq_num_counter += n;
                    // The End Coherent Set marker takes the next group sequence
                    // number (a publisher accounts for its writers' markers itself).
                    if (group != null) self.group_seq_num_counter += 1;
                }
            }
        }
        for (coherent_sns) |sn| {
            if (self.cache.getChange(sn)) |ch| {
                // No per-DATA heartbeat: one HB follows the whole set.
                self.sendChangeToAllLocked(ch, false);
            }
        }
        if (mode != .coherent_only and mode != .full) {
            // Non-coherent modes (.none, .group_seq_only): no end marker, but still send HB.
            const cache_last = self.lastAvailableSnLocked();
            for (self.reader_proxies.items) |*rp| {
                if (!rp.reliable) continue;
                _ = self.sendHeartbeatToProxyLockedWithLastSn(rp, false, cache_last);
            }
            return;
        }

        // End the set with an end marker.  Kept (see EndMarker) so readers that
        // miss it get it again rather than a GAP.
        const eoc_sn = self.cache.allocSn();
        const marker = EndMarker{
            .sn = eoc_sn,
            .first_sn = if (coherent_sns.len > 0) coherent_sns[0] else eoc_sn,
            .last_sn = if (coherent_sns.len > 0) coherent_sns[coherent_sns.len - 1] else eoc_sn - 1,
            .group = if (mode == .full) group else null,
        };
        // On OOM the marker is still sent once below; a reader that misses it
        // gets a GAP and discards the set.
        self.end_markers.append(self.alloc, marker) catch {};
        // Phase 1 of a two-phase flush: the publisher sends every writer's
        // markers together (sendCombinedEOCData) so one receive completes all
        // of a subscriber's per-reader sets at once.  Set before retiring, which
        // keeps the pending marker.
        if (defer_eoc) self.pending_eoc_sn = eoc_sn;
        self.retireEndMarkersLocked();
        if (defer_eoc) return;
        var eoc_scratch: [SCRATCH_SIZE]u8 = undefined;
        for (self.reader_proxies.items) |*rp| {
            // A held proxy gets the retained marker from its resume, after
            // the set.
            if (rp.suppress_live_data or rp.unsent_from_sn != null) continue;
            if (deferToSenderLocked(rp, eoc_sn)) continue;
            if (rp.effectiveLocators().len == 0) continue;
            if (!self.sendEndMarkerToProxyLocked(rp, marker, &eoc_scratch))
                self.holdUnsentLocked(rp, eoc_sn);
        }
        if (eoc_sn > self.last_flushed_sn) self.last_flushed_sn = eoc_sn;
        // One heartbeat after the whole set, announcing the marker too, so a
        // reliable reader that missed any of it NACKs.
        for (self.reader_proxies.items) |*rp| {
            if (!rp.reliable) continue;
            _ = self.sendHeartbeatToProxyLockedWithLastSn(rp, false, self.lastAvailableSnLocked());
        }
    }

    /// Phase 3 of a publisher-level combined end-marker flush (all coherent-access
    /// scopes).  Called after the publisher sent the markers' DATA through
    /// sendCombinedEOCData(): sends each reader a HEARTBEAT announcing the marker,
    /// so one that missed it NACKs and gets it again.  `unsent` are the matches
    /// of the readers the combined send could not send it to on any locator,
    /// as the send would block (one matched again since is left alone): while the writer holds readers, each is held from the
    /// marker, which its resume sends, as for a live marker; otherwise a
    /// best-effort one has lost it.  No-op if none is pending.
    pub fn flushGroupEOCHBOnly(self: *Self, unsent: []const ReaderMatch) void {
        self.mu.lock();
        defer self.mu.unlock();
        const eoc_sn = self.pending_eoc_sn orelse return;
        self.pending_eoc_sn = null;
        if (self.resume_held) for (unsent) |m| {
            if (self.findMatchLocked(m)) |rp| self.holdUnsentLocked(rp, eoc_sn);
        };
        if (eoc_sn > self.last_flushed_sn) self.last_flushed_sn = eoc_sn;
        const last_sn = self.lastAvailableSnLocked();
        const first_available = self.firstAvailableSnLocked();
        // Override first_sn to the first available SN rather than
        // max(first available, rp.start_sn): all coherent SNs are sent to readers
        // regardless of start_sn (sendChangeToAllLocked has no start_sn guard), so
        // advertising firstSN=start_sn would make a reader think the coherent set
        // started after its coherent_set_sn, and reject it as incomplete.
        const first_sn_override: ?SequenceNumber = if (first_available > 0) first_available else 1;
        for (self.reader_proxies.items) |*rp| {
            if (!rp.reliable) continue;
            // History-replaying proxies (suppress_live_data) were sent neither the
            // set nor its marker, but get this HEARTBEAT too, as they do from a
            // non-deferred endCoherentSet: it announces the set, and the NACK it
            // draws is non-final, so it clears the suppression once the reader
            // holds its history and repairs the set now, not at the next
            // periodic HEARTBEAT.
            _ = self.sendHeartbeatToProxyLockedWithLastSnAndFirstSn(rp, false, last_sn, first_sn_override);
        }
    }

    /// Reports each reader proxy whose liveness-probe deadline has passed to
    /// probe_result_fn (alive=false), once, and ends its probe. The proxy
    /// stays: whether the participant is lost is the callback's decision (a
    /// re-announcement may already have answered the probe), and losing it
    /// removes the proxy (see BuiltinPair.unmatchRemote).
    /// Called under no lock; acquires and releases self.mu internally.
    pub fn checkProbeDeadlines(self: *Self) void {
        // Deadlines come from discovery's clock, which is the runtime's when
        // the writer has one.
        const now_ns = if (self.runtime) |rt| rt.clock.nowNs() else time_mod.monotonicClock().nowNs();

        var expired: std.ArrayListUnmanaged(GuidPrefix) = .empty;
        defer expired.deinit(self.alloc);

        self.mu.lock();
        for (self.reader_proxies.items) |*rp| {
            if (rp.probe_deadline_ns > 0 and now_ns >= rp.probe_deadline_ns) {
                // Left set on OOM, so the next tick reports it instead.
                expired.append(self.alloc, rp.guid.prefix) catch continue;
                rp.probe_deadline_ns = 0;
            }
        }
        self.mu.unlock();

        for (expired.items) |prefix| {
            if (self.probe_result_fn) |f| f(self.probe_result_ctx.?, prefix, false);
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn makeGuid(b: u8, ek: u8) Guid {
    return .{
        .prefix = .{ .bytes = @as([12]u8, @splat(b)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = ek },
    };
}

const ZERO_TS: RtpsTimestamp = .{ .seconds = 0, .fraction = 0 };
const NIL_IH = history_mod.INSTANCE_HANDLE_NIL;
const NIL_KH = std.mem.zeroes([16]u8);

// Minimal no-op transport for testing.
const NullCtx = struct {
    fn canReach(_: *anyopaque, _: *const Locator) bool {
        return true;
    }
    fn send(_: *anyopaque, _: *const Locator, _: []const u8) anyerror!void {}
    fn listen(_: *anyopaque, _: *const Locator, _: iface.ReceiveHandler) anyerror!void {}
    fn joinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {}
    fn leaveMulticast(_: *anyopaque, _: *const Locator) void {}
    fn unlisten(_: *anyopaque, _: *const Locator, _: iface.ReceiveHandler) void {}
    fn unicastLocators(_: *anyopaque, out: *std.ArrayListUnmanaged(Locator), _: std.mem.Allocator) anyerror!void {
        out.clearRetainingCapacity();
    }
    fn setLocatorChangeHandler(_: *anyopaque, _: ?iface.LocatorChangeHandler) void {}
    fn close(_: *anyopaque) void {}
};

pub const test_null_vtable = Transport.Vtable{
    .capabilities = .{},
    .can_reach = NullCtx.canReach,
    .send = NullCtx.send,
    .listen = NullCtx.listen,
    .join_multicast = NullCtx.joinMulticast,
    .leave_multicast = NullCtx.leaveMulticast,
    .unlisten = NullCtx.unlisten,
    .unicast_locators = NullCtx.unicastLocators,
    .set_locator_change_handler = NullCtx.setLocatorChangeHandler,
    .close = NullCtx.close,
};

var null_ctx: NullCtx = .{};
const null_transport = Transport{ .ctx = &null_ctx, .vtable = &test_null_vtable };

test "StatelessWriter init/deinit" {
    const guid = makeGuid(1, 0xC3);
    const reid = guid_mod.EntityIds.spdp_builtin_participant_reader;
    const w = try StatelessWriter.init(testing.allocator, guid, null_transport, 1, reid);
    defer w.deinit();
    try testing.expectEqual(@as(usize, 0), w.reader_locators.items.len);
}

test "StatelessWriter write stores change" {
    const guid = makeGuid(2, 0xC3);
    const reid = guid_mod.EntityIds.spdp_builtin_participant_reader;
    const w = try StatelessWriter.init(testing.allocator, guid, null_transport, 10, reid);
    defer w.deinit();
    const sn = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "payload");
    try testing.expectEqual(@as(SequenceNumber, 1), sn);
    w.mu.lock();
    const found = w.cache.getChange(1) != null;
    w.mu.unlock();
    try testing.expect(found);
}

test "StatefulWriter init/deinit" {
    const guid = makeGuid(3, 0xC2);
    const reid = guid_mod.EntityIds.sedp_builtin_publications_reader;
    const w = try StatefulWriter.init(testing.allocator, guid, null_transport, .keep_all, 0, reid, DEFAULT_FRAG_SIZE, true);
    defer w.deinit();
    try testing.expectEqual(@as(usize, 0), w.reader_proxies.items.len);
}

test "StatefulWriter addMatchedReader and removeMatchedReader" {
    const guid = makeGuid(4, 0xC2);
    const reid = guid_mod.EntityIds.sedp_builtin_publications_reader;
    const w = try StatefulWriter.init(testing.allocator, guid, null_transport, .keep_all, 0, reid, DEFAULT_FRAG_SIZE, true);
    defer w.deinit();

    const rg = makeGuid(9, 0xC7);
    const rp = try ReaderProxy.init(testing.allocator, rg, &.{}, &.{}, false, true);
    try w.addMatchedReader(rp);
    try testing.expectEqual(@as(usize, 1), w.reader_proxies.items.len);
    w.removeMatchedReader(rg);
    try testing.expectEqual(@as(usize, 0), w.reader_proxies.items.len);
}

test "ReaderProxy primaryLocator" {
    const rg = makeGuid(5, 0xC7);
    const loc = Locator.udp4(.{ 192, 168, 1, 1 }, 7412);
    var rp = try ReaderProxy.init(testing.allocator, rg, &.{loc}, &.{}, false, true);
    defer rp.deinit(testing.allocator);
    const primary = rp.primaryLocator().?;
    try testing.expect(loc.eql(primary));
}

/// A transport that records what each send carried, and answers with
/// `outcome`.
const Capture = struct {
    alloc: std.mem.Allocator,
    outcome: iface.SendOutcome = .completed,
    /// The largest UDP datagram, as a UDP transport answers; 0 is none.
    udp_max: usize = 0,
    /// Per send: the locator and the message's bytes.
    sends: std.ArrayListUnmanaged(struct { loc: Locator, bytes: []u8 }) = .empty,

    fn deinit(self: *Capture) void {
        for (self.sends.items) |s| self.alloc.free(s.bytes);
        self.sends.deinit(self.alloc);
    }

    fn canReach(_: *anyopaque, _: *const Locator) bool {
        return true;
    }
    fn sendGather(ctx: *anyopaque, loc: *const Locator, iovecs: []const IoVec) anyerror!iface.SendOutcome {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        var n: usize = 0;
        for (iovecs) |io| n += io.len;
        const bytes = try self.alloc.alloc(u8, n);
        n = 0;
        for (iovecs) |io| {
            @memcpy(bytes[n..][0..io.len], io.base[0..io.len]);
            n += io.len;
        }
        try self.sends.append(self.alloc, .{ .loc = loc.*, .bytes = bytes });
        return self.outcome;
    }
    fn send(ctx: *anyopaque, loc: *const Locator, data: []const u8) anyerror!void {
        _ = try sendGather(ctx, loc, &.{.{ .base = data.ptr, .len = data.len }});
    }
    /// As the real transports answer: shared memory and TCP report their
    /// losses, UDP doesn't.
    fn reportsLoss(_: *anyopaque, loc: *const Locator) bool {
        return switch (loc.*) {
            .shmem, .tcp_v4, .tcp_v6 => true,
            else => false,
        };
    }
    /// As TCP answers: a full connection blocks.
    fn blocksWhenFull(_: *anyopaque, loc: *const Locator) bool {
        return switch (loc.*) {
            .tcp_v4, .tcp_v6 => true,
            else => false,
        };
    }
    /// As the real transports answer: a shared-memory lane's record limit,
    /// TCP's max_message, and `udp_max` for UDP.
    fn maxMessage(ctx: *anyopaque, loc: *const Locator) usize {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        return switch (loc.*) {
            .shmem => 64 * 1024,
            .tcp_v4, .tcp_v6 => 1024 * 1024,
            .udp_v4, .udp_v6 => self.udp_max,
            else => 0,
        };
    }

    const vtable = Transport.Vtable{
        .capabilities = .{},
        .can_reach = canReach,
        .send = send,
        .send_gather = sendGather,
        .reports_loss = reportsLoss,
        .max_message = maxMessage,
        .blocks_when_full = blocksWhenFull,
        .listen = NullCtx.listen,
        .join_multicast = NullCtx.joinMulticast,
        .leave_multicast = NullCtx.leaveMulticast,
        .unlisten = NullCtx.unlisten,
        .unicast_locators = NullCtx.unicastLocators,
        .set_locator_change_handler = NullCtx.setLocatorChangeHandler,
        .close = NullCtx.close,
    };

    fn transport(self: *Capture) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The DATA, DATA_FRAG, HEARTBEAT and HEARTBEAT_FRAG submessages sent to
    /// `loc`, the DATAs among them that carried a reference, and the largest
    /// DATA payload and fragment size.
    fn countTo(self: *const Capture, loc: Locator) struct { data: usize = 0, frags: usize = 0, refs: usize = 0, heartbeats: usize = 0, final_heartbeats: usize = 0, heartbeat_frags: usize = 0, largest_data: usize = 0, frag_size: u16 = 0 } {
        var out: @TypeOf(self.countTo(loc)) = .{};
        for (self.sends.items) |s| {
            if (!s.loc.eql(loc)) continue;
            var it = msg.parser.MessageIterator.init(s.bytes) catch continue;
            var params: [16]msg.submessage.InlineQosParam = undefined;
            while (it.next(&params) catch null) |sm| switch (sm) {
                .data => |d| {
                    out.data += 1;
                    if (d.payloadRef() != null) out.refs += 1;
                    out.largest_data = @max(out.largest_data, d.serialized_payload.len);
                },
                .data_frag => |f| {
                    out.frags += 1;
                    out.frag_size = @max(out.frag_size, f.fragment_size);
                },
                .heartbeat => |hb| {
                    out.heartbeats += 1;
                    if (hb.isFinal()) out.final_heartbeats += 1;
                },
                .heartbeat_frag => out.heartbeat_frags += 1,
                else => {},
            };
        }
        return out;
    }
};

/// An ACKNACK from `reader` acknowledging everything through `sn`.
fn ackThrough(w: *StatefulWriter, reader: Guid, sn: SequenceNumber, count: i32) void {
    w.handleAckNack(reader, sn, .{ .base = sn + 1, .num_bits = 0, .bitmap = std.mem.zeroes([8]u32) }, count, false);
}

/// As ackThrough, final: the reader lacks nothing, and asks for no HEARTBEAT.
fn finalAckThrough(w: *StatefulWriter, reader: Guid, sn: SequenceNumber, count: i32) void {
    w.handleAckNack(reader, sn, .{ .base = sn + 1, .num_bits = 0, .bitmap = std.mem.zeroes([8]u32) }, count, true);
}

test "periodic final heartbeats share only the same UDP destination and retain GAPs and sequence ranges" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    var batch = HeartbeatBatch{ .alloc = testing.allocator, .transport = cap.transport() };
    defer batch.deinit();
    const ids = guid_mod.EntityIds;
    const publications = ids.sedp_builtin_publications_writer;
    const sub = ids.sedp_builtin_subscriptions_writer;
    const src = makeGuid(1, 0xc2).prefix;
    const first = try StatefulWriter.init(testing.allocator, .{ .prefix = src, .entity_id = publications }, cap.transport(), .keep_last, 1, ids.sedp_builtin_publications_reader, 1024, true);
    defer first.deinit();
    const second = try StatefulWriter.init(testing.allocator, .{ .prefix = src, .entity_id = sub }, cap.transport(), .keep_last, 1, ids.sedp_builtin_subscriptions_reader, 1024, true);
    defer second.deinit();
    const loc = Locator.udp4(.{ 10, 0, 0, 2 }, 7410);
    const other = Locator.udp4(.{ 10, 0, 0, 2 }, 7412);
    const remote = makeGuid(2, 0xc7).prefix;
    const a = Guid{ .prefix = remote, .entity_id = first.reader_entity_id };
    const b = Guid{ .prefix = remote, .entity_id = second.reader_entity_id };
    for ([_]*StatefulWriter{ first, second }, [_]Guid{ a, b }) |w, reader| {
        w.final_when_idle = true;
        try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{loc}, &.{}, false, true));
    }
    _ = try first.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "old");
    _ = try first.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "new");
    finalAckThrough(first, a, 2, 1);
    finalAckThrough(second, b, 0, 1);
    // A second prefix at the same address needs its own INFO_DST.
    const c = makeGuid(3, 0xc7);
    try first.addMatchedReader(try ReaderProxy.init(testing.allocator, c, &.{loc}, &.{}, false, true));
    ackThrough(first, c, 2, 1);
    // Same prefix, different UDP address.
    const d = Guid{ .prefix = remote, .entity_id = ids.p2p_builtin_participant_message_reader };
    try second.addMatchedReader(try ReaderProxy.init(testing.allocator, d, &.{other}, &.{}, false, true));
    finalAckThrough(second, d, 0, 1);
    const before = cap.sends.items.len;
    first.collectPeriodicHeartbeats(&batch);
    second.collectPeriodicHeartbeats(&batch);
    try testing.expectEqual(before, cap.sends.items.len);
    batch.flush();
    try testing.expectEqual(before + 3, cap.sends.items.len);
    var found = false;
    for (cap.sends.items[before..]) |packet| {
        if (!packet.loc.eql(loc)) continue;
        var it = try msg.parser.MessageIterator.init(packet.bytes);
        var params: [16]msg.submessage.InlineQosParam = undefined;
        const dst = (try it.next(&params)).?.info_dst;
        if (!dst.guid_prefix.eql(remote)) continue;
        found = true;
        try testing.expect((try it.next(&params)).?.gap.writer_entity_id.eql(publications));
        const hb = (try it.next(&params)).?.heartbeat;
        try testing.expect(hb.isFinal() and hb.writer_entity_id.eql(publications) and hb.reader_entity_id.eql(a.entity_id));
        try testing.expectEqual(2, hb.first_sn);
        try testing.expectEqual(2, hb.last_sn);
        try testing.expectEqual(first.hb_count, hb.count);
        const empty = (try it.next(&params)).?.heartbeat;
        try testing.expect(empty.isFinal() and empty.writer_entity_id.eql(sub) and empty.reader_entity_id.eql(b.entity_id));
        try testing.expectEqual(0, empty.last_sn);
        try testing.expectEqual(second.hb_count, empty.count);
        try testing.expect(try it.next(&params) == null);
    }
    try testing.expect(found);

    // Each message fits separately but adding the second heartbeat would
    // exceed the transport's bound. The batch starts empty each tick.
    cap.udp_max = 100;
    first.collectPeriodicHeartbeats(&batch);
    second.collectPeriodicHeartbeats(&batch);
    batch.flush();
    try testing.expectEqual(before + 7, cap.sends.items.len);
}

test "a failed heartbeat batch allocation falls back to a standalone final heartbeat" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var batch = HeartbeatBatch{ .alloc = failing.allocator(), .transport = cap.transport() };
    defer batch.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0xc2), cap.transport(), .keep_last, 1, guid_mod.EntityIds.unknown, 1024, true);
    defer w.deinit();
    w.final_when_idle = true;
    const reader = makeGuid(2, 0xc7);
    const loc = Locator.udp4(.{ 10, 0, 0, 2 }, 7410);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{loc}, &.{}, false, true));
    finalAckThrough(w, reader, 0, 1);
    w.collectPeriodicHeartbeats(&batch);
    try testing.expectEqual(1, cap.countTo(loc).final_heartbeats);
    try testing.expectEqual(0, batch.packets.count());
}

test "StatefulWriter: only opted-in periodic heartbeats are final for individually ready and caught-up readers" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    const a = makeGuid(2, 0x07);
    const b = makeGuid(3, 0x07);
    const first = Locator.udp4(.{ 10, 0, 0, 2 }, 7411);
    const second = Locator.udp4(.{ 10, 0, 0, 3 }, 7411);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, a, &.{first}, &.{}, false, true));
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, b, &.{second}, &.{}, false, true));
    finalAckThrough(w, a, 0, 1);
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(0, cap.countTo(first).final_heartbeats);

    // A lost opening heartbeat must still be retried even on an empty writer.
    w.final_when_idle = true;
    const before = cap.countTo(second).heartbeats;
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(1, cap.countTo(first).final_heartbeats);
    try testing.expectEqual(before + 1, cap.countTo(second).heartbeats);
    try testing.expectEqual(0, cap.countTo(second).final_heartbeats);
    try testing.expect(!w.reader_proxies.items[0].solicited);
    finalAckThrough(w, b, 0, 1);

    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "sample");
    finalAckThrough(w, a, 1, 2);
    const sent = cap.countTo(second).heartbeats;
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(2, cap.countTo(first).final_heartbeats);
    try testing.expectEqual(sent + 1, cap.countTo(second).heartbeats);
    try testing.expectEqual(0, cap.countTo(second).final_heartbeats);

    // Repair a lost sample. Keep soliciting until its acknowledgment arrives.
    var missing: msg.submessage.SequenceNumberSet = .{ .base = 1, .num_bits = 1, .bitmap = @splat(0) };
    missing.set(1);
    w.handleAckNack(b, 0, missing, 2, false);
    try testing.expectEqual(2, cap.countTo(second).data);
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(0, cap.countTo(second).final_heartbeats);
    finalAckThrough(w, b, 1, 3);
    w.beginProbe(a.prefix, 123);
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(3, cap.countTo(first).final_heartbeats);
    try testing.expectEqual(1, cap.countTo(second).final_heartbeats);
    w.sendHeartbeat(false, false);
    try testing.expectEqual(1, cap.countTo(second).final_heartbeats);
}

test "StatefulWriter: an acknowledged history floor alone does not finish replay" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0xc2), cap.transport(), .keep_last, 1, guid_mod.EntityIds.unknown, 1024, true);
    defer w.deinit();
    w.final_when_idle = true;
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "history");
    const loc = Locator.udp4(.{ 10, 0, 0, 2 }, 7411);
    const reader = makeGuid(2, 0xc7);
    var rp = try ReaderProxy.init(testing.allocator, reader, &.{loc}, &.{}, false, true);
    rp.wants_replay = true;
    try w.addMatchedReader(rp);
    finalAckThrough(w, reader, 1, 1);
    const before = cap.countTo(loc);
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(before.heartbeats + 1, cap.countTo(loc).heartbeats);
    try testing.expectEqual(before.final_heartbeats, cap.countTo(loc).final_heartbeats);
    ackThrough(w, reader, 1, 2);
    w.sendPeriodicHeartbeat();
    try testing.expectEqual(before.final_heartbeats + 1, cap.countTo(loc).final_heartbeats);
}

test "StatefulWriter: an empty writer heartbeats a loss-reporting reader until its ACKNACK, which it answers with one" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const reader = makeGuid(2, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{tcp}, &.{}, false, true));
    const hb0 = cap.countTo(tcp).heartbeats;

    // The HEARTBEAT at the match may have come before the reader matched
    // this writer, and been ignored: the periodic one repeats it.
    w.sendHeartbeat(false, false);
    w.sendHeartbeat(false, false);
    try testing.expectEqual(hb0 + 2, cap.countTo(tcp).heartbeats);
    // The reader's ACKNACK at its match: answered, though there is nothing
    // to announce, and with that the periodic one stops.
    ackThrough(w, reader, 0, 1);
    try testing.expectEqual(hb0 + 3, cap.countTo(tcp).heartbeats);
    w.sendHeartbeat(false, false);
    try testing.expectEqual(hb0 + 3, cap.countTo(tcp).heartbeats);
    // Later ACKNACKs with nothing to announce draw none.
    ackThrough(w, reader, 0, 2);
    try testing.expectEqual(hb0 + 3, cap.countTo(tcp).heartbeats);
}

test "StatefulWriter: a loss-reporting reader gets no HEARTBEAT after each sample, and the periodic one only while it owes an acknowledgment" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const udp = Locator.udp4(.{ 10, 0, 0, 3 }, 7411);
    const tcp_reader = makeGuid(2, 0x07);
    const udp_reader = makeGuid(3, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, tcp_reader, &.{tcp}, &.{}, false, true));
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, udp_reader, &.{udp}, &.{}, false, true));
    // Its ACKNACK at the match.
    ackThrough(w, tcp_reader, 0, 0);
    try testing.expect(w.reader_proxies.items[0].reports_loss);
    try testing.expect(!w.reader_proxies.items[1].reports_loss);
    // Each got the HEARTBEAT that opens the match.
    const tcp0 = cap.countTo(tcp).heartbeats;
    const udp0 = cap.countTo(udp).heartbeats;

    for (0..3) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "sample");
    try testing.expectEqual(@as(usize, 3), cap.countTo(tcp).data);
    try testing.expectEqual(tcp0, cap.countTo(tcp).heartbeats);
    try testing.expectEqual(udp0 + 3, cap.countTo(udp).heartbeats);

    // Owing all three, it gets the periodic one.
    w.sendHeartbeat(false, false);
    try testing.expectEqual(tcp0 + 1, cap.countTo(tcp).heartbeats);
    try testing.expectEqual(udp0 + 4, cap.countTo(udp).heartbeats);
    // Caught up, it gets none.
    ackThrough(w, tcp_reader, 3, 1);
    ackThrough(w, udp_reader, 3, 1);
    w.sendHeartbeat(false, false);
    try testing.expectEqual(tcp0 + 1, cap.countTo(tcp).heartbeats);
    try testing.expectEqual(udp0 + 5, cap.countTo(udp).heartbeats);

    // A sample after a gap in what it was sent gets one, so it learns of the gap.
    w.reader_proxies.items[0].last_live_sn = 2;
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "after a gap");
    try testing.expectEqual(tcp0 + 2, cap.countTo(tcp).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "in order");
    try testing.expectEqual(tcp0 + 2, cap.countTo(tcp).heartbeats);
}

test "StatefulWriter: a sample dropped on a loss-reporting path is repaired at the next periodic HEARTBEAT" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const reader = makeGuid(2, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{tcp}, &.{}, false, true));
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "one");
    ackThrough(w, reader, 1, 1);
    const hb0 = cap.countTo(tcp).heartbeats;
    // Lost at the reader: nothing follows it at once.
    cap.outcome = .dropped;
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "two");
    cap.outcome = .completed;
    try testing.expectEqual(hb0, cap.countTo(tcp).heartbeats);
    const data0 = cap.countTo(tcp).data;
    // The tick asks; the reader NACKs SN 2; the writer resends it.
    w.sendHeartbeat(false, false);
    try testing.expectEqual(hb0 + 1, cap.countTo(tcp).heartbeats);
    w.handleAckNack(reader, 1, .{ .base = 2, .num_bits = 1, .bitmap = .{ 0x8000_0000, 0, 0, 0, 0, 0, 0, 0 } }, 2, false);
    try testing.expectEqual(data0 + 1, cap.countTo(tcp).data);
}

test "StatefulWriter: each reader's path sets whether a sample goes whole or in fragments, and their size" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 16384, false);
    defer w.deinit();
    const udp = Locator.udp4(.{ 10, 0, 0, 3 }, 7411);
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const shm: Locator = .{ .shmem = .{ .host = 7, .key = 9, .version = 2 } };
    const shm_reader = makeGuid(4, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(3, 0x07), &.{udp}, &.{}, false, true));
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(2, 0x07), &.{tcp}, &.{}, false, true));
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, shm_reader, &.{shm}, &.{}, false, true));
    const path_frag: u16 = 64 * 1024 - 1024;

    const big = try testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 0x5A);

    // 100,000 bytes: whole over TCP. Over shared memory, whose lane drops
    // what it has no room for, and UDP, fragment 1 and a HEARTBEAT_FRAG, the
    // rest when NACK_FRAGed, at the writer's size: a lane holds few larger.
    const sn1 = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, big[0..100_000]);
    try testing.expectEqual(@as(usize, 1), cap.countTo(tcp).data);
    try testing.expectEqual(@as(usize, 100_000), cap.countTo(tcp).largest_data);
    try testing.expectEqual(@as(usize, 0), cap.countTo(tcp).frags);
    try testing.expectEqual(@as(usize, 1), cap.countTo(shm).frags);
    try testing.expectEqual(@as(u16, 16384), cap.countTo(shm).frag_size);
    try testing.expectEqual(@as(usize, 1), cap.countTo(shm).heartbeat_frags);
    try testing.expectEqual(@as(usize, 1), cap.countTo(udp).frags);
    try testing.expectEqual(@as(u16, 16384), cap.countTo(udp).frag_size);
    try testing.expectEqual(@as(usize, 1), cap.countTo(udp).heartbeat_frags);

    // Past TCP's limit, every fragment at once, at the path's size.
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, big);
    try testing.expectEqual(@as(usize, 33), cap.countTo(tcp).frags);
    try testing.expectEqual(path_frag, cap.countTo(tcp).frag_size);
    try testing.expectEqual(@as(usize, 0), cap.countTo(tcp).heartbeat_frags);

    // A fragment NACK_FRAGed is resent at the size it was sent at.
    var frag_set: msg.submessage.FragmentNumberSet = .{ .base = 2, .num_bits = 1, .bitmap = std.mem.zeroes([8]u32) };
    frag_set.bitmap[0] = 0x8000_0000;
    const shm_frags = cap.countTo(shm).frags;
    w.handleNackFrag(shm_reader, sn1, frag_set, 1);
    try testing.expectEqual(shm_frags + 1, cap.countTo(shm).frags);
    try testing.expectEqual(@as(u16, 16384), cap.countTo(shm).frag_size);

    // A fragment lost at the reader ends the sample's fragments there, and
    // the next sample brings a HEARTBEAT, for the reader to NACK the rest.
    cap.outcome = .dropped;
    const before = cap.countTo(tcp);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, big);
    try testing.expectEqual(before.frags + 1, cap.countTo(tcp).frags);
    cap.outcome = .completed;
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "after");
    try testing.expectEqual(before.heartbeats + 1, cap.countTo(tcp).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "and after");
    try testing.expectEqual(before.heartbeats + 1, cap.countTo(tcp).heartbeats);
}

test "StatefulWriter: SEDP disposal sends immediately only past each reliable reader's replay floor" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0xc2), cap.transport(), .keep_last, 1, guid_mod.EntityIds.unknown, 16384, true);
    defer w.deinit();
    const a: [16]u8 = @splat(1);
    const b: [16]u8 = @splat(2);
    const first = Locator.udp4(.{ 10, 0, 0, 2 }, 7411);
    const second = Locator.udp4(.{ 10, 0, 0, 3 }, 7411);

    // Two announcements, with a late reader after each. Neither has ACKed.
    try w.reserveChanges(2);
    _ = w.writeReserved(.alive, ZERO_TS, a, a, .borrowed(&a), true, &.{});
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(2, 0xc7), &.{first}, &.{}, false, true));
    _ = w.writeReserved(.alive, ZERO_TS, b, b, .borrowed(&b), true, &.{});
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(3, 0xc7), &.{second}, &.{}, false, true));
    try testing.expectEqual(0, cap.countTo(first).data);

    // Replacing A evicts the first reader's entire history. The second
    // reader still has B to replay. No timer or ACKNACK drives these sends.
    _ = w.writeReserved(.not_alive_disposed, ZERO_TS, a, a, .borrowed(&a), false, &.{});
    try testing.expectEqual(1, cap.countTo(first).data);
    try testing.expectEqual(0, cap.countTo(second).data);
    _ = w.writeReserved(.not_alive_disposed, ZERO_TS, b, b, .borrowed(&b), false, &.{});
    try testing.expectEqual(2, cap.countTo(first).data);
    try testing.expectEqual(1, cap.countTo(second).data);
}

test "StatefulWriter: a dispose or unregister goes whole past the writer's fragment size, while its path holds it" {
    var cap: Capture = .{ .alloc = testing.allocator, .udp_max = 8192 };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 16, false);
    defer w.deinit();
    const udp = Locator.udp4(.{ 10, 0, 0, 3 }, 7411);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(3, 0x07), &.{udp}, &.{}, false, true));

    const key_only: [28]u8 = @splat(0x11);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, &key_only);
    try testing.expectEqual(@as(usize, 0), cap.countTo(udp).data);
    try testing.expect(cap.countTo(udp).frags >= 1);
    for ([_]ChangeKind{ .not_alive_disposed, .not_alive_unregistered, .not_alive_disposed_unregistered }, 1..) |kind, n| {
        _ = try w.write(kind, ZERO_TS, NIL_IH, NIL_KH, &key_only);
        try testing.expectEqual(n, cap.countTo(udp).data);
    }
    // Past what the path holds, it is fragmented still.
    const frags = cap.countTo(udp).frags;
    const big: [8192]u8 = @splat(0x11);
    _ = try w.write(.not_alive_disposed, ZERO_TS, NIL_IH, NIL_KH, &big);
    try testing.expectEqual(@as(usize, 3), cap.countTo(udp).data);
    try testing.expect(cap.countTo(udp).frags > frags);
}

test "StatefulWriter: a path whose datagrams can't hold the writer's fragments is sent fragments that fit" {
    var cap: Capture = .{ .alloc = testing.allocator, .udp_max = 8192 };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 16384, false);
    defer w.deinit();
    const udp = Locator.udp4(.{ 10, 0, 0, 3 }, 7411);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(3, 0x07), &.{udp}, &.{}, false, true));
    const room: u16 = 8192 - 1024;

    const big: [10_000]u8 = @splat(0x5A);
    // Whole up to the room a datagram leaves, in fragments that fit past it;
    // every message within the limit.
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, big[0..room]);
    try testing.expectEqual(@as(usize, 1), cap.countTo(udp).data);
    try testing.expectEqual(@as(usize, room), cap.countTo(udp).largest_data);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, big[0 .. room + 1]);
    try testing.expectEqual(@as(usize, 1), cap.countTo(udp).data);
    try testing.expect(cap.countTo(udp).frags >= 1);
    try testing.expectEqual(room, cap.countTo(udp).frag_size);
    for (cap.sends.items) |sent| try testing.expect(sent.bytes.len <= cap.udp_max);

    // A datagram roomier than the writer's fragments changes nothing.
    var roomy: Capture = .{ .alloc = testing.allocator, .udp_max = 65507 };
    defer roomy.deinit();
    const w2 = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x03), roomy.transport(), .keep_last, 16, guid_mod.EntityIds.unknown, 16384, false);
    defer w2.deinit();
    try w2.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(3, 0x08), &.{udp}, &.{}, false, true));
    _ = try w2.write(.alive, ZERO_TS, NIL_IH, NIL_KH, &big);
    try testing.expectEqual(@as(usize, 1), roomy.countTo(udp).data);
    try testing.expectEqual(@as(usize, 10_000), roomy.countTo(udp).largest_data);
}

test "StatefulWriter: a writer without resource limits asks a loss-reporting reader once it has been sent ACK_SOLICIT_BYTES unasked" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_all, 0, guid_mod.EntityIds.unknown, 16384, false);
    defer w.deinit();
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const reader = makeGuid(2, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{tcp}, &.{}, false, true));
    // Its ACKNACK at the match.
    ackThrough(w, reader, 0, 0);
    const hb0 = cap.countTo(tcp).heartbeats;
    const sample = try testing.allocator.alloc(u8, ACK_SOLICIT_BYTES / 4);
    defer testing.allocator.free(sample);
    @memset(sample, 0x33);

    for (0..3) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, sample);
    try testing.expectEqual(hb0, cap.countTo(tcp).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, sample);
    try testing.expectEqual(hb0 + 1, cap.countTo(tcp).heartbeats);
    // Once, until answered.
    for (0..4) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, sample);
    try testing.expectEqual(hb0 + 1, cap.countTo(tcp).heartbeats);
    // Counted afresh from the answer.
    ackThrough(w, reader, 8, 1);
    for (0..3) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, sample);
    try testing.expectEqual(hb0 + 1, cap.countTo(tcp).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, sample);
    try testing.expectEqual(hb0 + 2, cap.countTo(tcp).heartbeats);
}

test "StatefulWriter: an answer that leaves an acknowledgment wait short is followed by another request at once" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_all, 0, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const reader = makeGuid(2, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{tcp}, &.{}, false, true));
    // Its ACKNACK at the match.
    ackThrough(w, reader, 0, 0);
    for (0..3) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "x");
    const hb0 = cap.countTo(tcp).heartbeats;

    // Final ACKNACKs, as a reader that lacks nothing answers. With nothing
    // waiting, a partial answer asks nothing more.
    finalAckThrough(w, reader, 1, 1);
    try testing.expectEqual(hb0, cap.countTo(tcp).heartbeats);

    var waiter = ack_wait.Waiter.init(null, null);
    defer waiter.deinit();
    var wait: ack_wait.Capture = .{ .waiter = &waiter };
    waiter.expect();
    try w.beginAckWait(&wait);
    defer w.endAckWait(&wait);
    try testing.expectEqual(hb0 + 1, cap.countTo(tcp).heartbeats);
    // Short of 3: asked again.
    finalAckThrough(w, reader, 2, 2);
    try testing.expectEqual(hb0 + 2, cap.countTo(tcp).heartbeats);
    // Through 3: the wait is satisfied, and nothing more is asked.
    finalAckThrough(w, reader, 3, 3);
    try testing.expectEqual(ack_wait.Outcome.satisfied, waiter.wait());
    try testing.expectEqual(hb0 + 2, cap.countTo(tcp).heartbeats);
}

test "StatefulWriter: while an acknowledgment wait is short, a NACK whose repair is held back draws no request" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_all, 0, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    const tcp: Locator = .{ .tcp_v4 = .{ .addr = .{ 10, 0, 0, 2 }, .port = 7410 } };
    const reader = makeGuid(2, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{tcp}, &.{}, false, true));
    for (0..3) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "x");

    var waiter = ack_wait.Waiter.init(null, null);
    defer waiter.deinit();
    var wait: ack_wait.Capture = .{ .waiter = &waiter };
    waiter.expect();
    try w.beginAckWait(&wait);
    defer w.endAckWait(&wait);

    // Final NACKs of SN 2, as a reader whose copy was lost answers.
    var missing = msg.submessage.SequenceNumberSet{ .base = 2, .num_bits = 1, .bitmap = std.mem.zeroes([8]u32) };
    missing.set(2);
    // The first is repaired, and the repair followed by one HEARTBEAT.
    const before = cap.countTo(tcp);
    w.handleAckNack(reader, 1, missing, 1, true);
    try testing.expectEqual(before.data + 1, cap.countTo(tcp).data);
    try testing.expectEqual(before.heartbeats + 1, cap.countTo(tcp).heartbeats);
    // The next, too soon after, is held back, and asks nothing.
    w.handleAckNack(reader, 1, missing, 2, true);
    try testing.expectEqual(before.data + 1, cap.countTo(tcp).data);
    try testing.expectEqual(before.heartbeats + 1, cap.countTo(tcp).heartbeats);
}

test "StatefulWriter: a writer that needs acknowledgments asks a loss-reporting reader once, until it answers" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_all, 0, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    w.setWriteLimits(.{ .max_samples = 4 });
    const shm: Locator = .{ .shmem = .{ .host = 7, .key = 9, .version = 2 } };
    const reader = makeGuid(2, 0x07);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, reader, &.{shm}, &.{}, false, true));
    // Its ACKNACK at the match.
    ackThrough(w, reader, 0, 0);
    const hb0 = cap.countTo(shm).heartbeats;

    // Half of four unacknowledged asks.
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "1");
    try testing.expectEqual(hb0, cap.countTo(shm).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "2");
    try testing.expectEqual(hb0 + 1, cap.countTo(shm).heartbeats);
    // Once, until answered.
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "3");
    try testing.expectEqual(hb0 + 1, cap.countTo(shm).heartbeats);
    ackThrough(w, reader, 3, 1);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "4");
    try testing.expectEqual(hb0 + 1, cap.countTo(shm).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "5");
    try testing.expectEqual(hb0 + 2, cap.countTo(shm).heartbeats);
    // The periodic one asks too, and stands for the next.
    w.sendHeartbeat(false, false);
    try testing.expectEqual(hb0 + 3, cap.countTo(shm).heartbeats);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "6");
    try testing.expectEqual(hb0 + 3, cap.countTo(shm).heartbeats);
    ackThrough(w, reader, 6, 2);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "7");
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "8");
    try testing.expectEqual(hb0 + 4, cap.countTo(shm).heartbeats);
}

/// Lends any payload to a shared-memory locator, and counts what it lends
/// and takes back; loans stay on the heap.
const FakeLender = struct {
    lent: usize = 0,
    taken_back: usize = 0,

    fn loan(_: *anyopaque, _: usize) Lender.LoanError!?[]align(Lender.chunk_alignment) u8 {
        return null;
    }
    fn adopt(_: *anyopaque, _: []u8, _: usize) error{OutOfMemory}!?PayloadRef {
        return null;
    }
    fn unloan(_: *anyopaque, _: []u8) bool {
        return false;
    }
    fn lend(ctx: *anyopaque, p: PayloadRef, loc: *const Locator) ?PayloadRefParam {
        const self: *FakeLender = @ptrCast(@alignCast(ctx));
        if (loc.* != .shmem) return null;
        self.lent += 1;
        return .{ .segment = loc.shmem.key, .extent = 0, .offset = 0, .length = @intCast(p.bytes.len), .generation = 0, .charge = 4096 };
    }
    fn takeBack(ctx: *anyopaque, _: *const Locator, _: PayloadRefParam) void {
        const self: *FakeLender = @ptrCast(@alignCast(ctx));
        self.taken_back += 1;
    }

    const vtable: Lender.VTable = .{ .loan = loan, .adopt = adopt, .unloan = unloan, .lend = lend, .take_back = takeBack };

    fn lender(self: *FakeLender) Lender {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "StatefulWriter: a same-host reader gets one DATA by reference, a remote one fragments, and a dropped reference is taken back" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    var fake: FakeLender = .{};
    const w = try StatefulWriter.init(testing.allocator, makeGuid(1, 0x02), cap.transport(), .keep_last, 4, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    w.setLender(fake.lender());
    const shm: Locator = .{ .shmem = .{ .host = 7, .key = 9, .version = 2 } };
    const udp = Locator.udp4(.{ 10, 0, 0, 2 }, 7411);
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(2, 0x07), &.{shm}, &.{}, false, false));
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(3, 0x07), &.{udp}, &.{}, false, false));

    var big: [5000]u8 = undefined;
    @memset(&big, 0xAB);
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, &big);
    const to_shm = cap.countTo(shm);
    try testing.expectEqual(@as(usize, 1), to_shm.data);
    try testing.expectEqual(@as(usize, 1), to_shm.refs);
    try testing.expectEqual(@as(usize, 0), to_shm.frags);
    const to_udp = cap.countTo(udp);
    try testing.expectEqual(@as(usize, 0), to_udp.data);
    try testing.expectEqual(@as(usize, 5), to_udp.frags);
    // A small sample goes by reference too, under the lock.
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "small");
    try testing.expectEqual(@as(usize, 2), cap.countTo(shm).refs);
    try testing.expectEqual(@as(usize, 1), cap.countTo(udp).data);
    try testing.expectEqual(@as(usize, 0), fake.taken_back);

    // Dropped at the reader: what lending took goes back.
    cap.outcome = .dropped;
    _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, &big);
    try testing.expectEqual(@as(usize, 3), fake.lent);
    try testing.expectEqual(@as(usize, 1), fake.taken_back);
    // A disposal never goes by reference.
    cap.outcome = .completed;
    _ = try w.write(.not_alive_disposed, ZERO_TS, NIL_IH, NIL_KH, &.{});
    try testing.expectEqual(@as(usize, 3), fake.lent);
}

test "StatefulWriter: a replay batch that runs out of memory takes back every reference it lent" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    var fake: FakeLender = .{};
    var fa = std.testing.FailingAllocator.init(testing.allocator, .{});
    const w = try StatefulWriter.init(fa.allocator(), makeGuid(1, 0x02), cap.transport(), .keep_last, 4, guid_mod.EntityIds.unknown, 1024, false);
    defer w.deinit();
    w.setLender(fake.lender());
    const shm: Locator = .{ .shmem = .{ .host = 7, .key = 9, .version = 2 } };
    try w.addMatchedReader(try ReaderProxy.init(testing.allocator, makeGuid(2, 0x07), &.{shm}, &.{}, false, false));
    for (0..3) |_| _ = try w.write(.alive, ZERO_TS, NIL_IH, NIL_KH, "sample");
    const lent = fake.lent;
    const taken_back = fake.taken_back;

    // Growing the batch past its first allocation fails.
    fa.fail_index = fa.alloc_index + 1;
    fa.resize_fail_index = fa.resize_index;
    w.mu.lock();
    const result = w.replayBatchUnlocked(&w.reader_proxies.items[0], 0, std.math.maxInt(usize));
    w.mu.unlock();
    fa.fail_index = std.math.maxInt(usize);
    fa.resize_fail_index = std.math.maxInt(usize);
    try testing.expectError(error.OutOfMemory, result);
    // Earlier entries were lent too, not only the one that failed.
    try testing.expect(fake.lent - lent > 1);
    try testing.expectEqual(fake.lent - lent, fake.taken_back - taken_back);
}

test "sendBuilder, sendDataBuilder, and sendRefBuilder drop overflowed builders and return lent refs" {
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();
    var fake: FakeLender = .{};
    const loc = Locator.udp4(.{ 127, 0, 0, 1 }, 7411);

    // Scratch too small even for a 20-byte RTPS header + submessage -> overflowed.
    var tiny: [16]u8 = undefined;
    var b = msg.MessageBuilder.init(&tiny, makeGuid(1, 0x02).prefix);
    b.addInfoTs(ZERO_TS);
    try testing.expect(b.overflowed or b.scratch.overflowed);

    try testing.expectError(error.MessageTooLarge, sendBuilder(cap.transport(), &loc, &b));
    try testing.expectEqual(DataSend.sent, sendDataBuilder(cap.transport(), &.{loc}, &b, false));
    const ref: PayloadRefParam = .{ .segment = 1, .extent = 0, .offset = 0, .length = 4, .generation = 1, .charge = 4 };
    try testing.expect(!sendRefBuilder(cap.transport(), fake.lender(), &loc, &b, ref));
    try testing.expectEqual(@as(usize, 1), fake.taken_back);
}
