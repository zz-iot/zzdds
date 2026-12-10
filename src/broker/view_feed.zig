//! The broker's view side for one admitted session (docs/design/broker/
//! protocol.md "Snapshot installation and bounded convergence", "View
//! request correlation and recovery"): VIEW_REQUEST generations, the
//! snapshot of the store at a cut, then a DELTA for each later change, in
//! contiguous delivery sequence, until APPLIED acknowledges them.
//!
//! The view is VIEW_ALL without resume: every live record of every other
//! origin. The session's own origin is left out; its participant knows its
//! own state (api.md "Broker-independent local discovery"). The snapshot
//! goes in one turn, so no change falls between its cut and its END: the
//! ready-through target is the baseline itself, delivery sequence zero.
//!
//! Deltas not yet APPLIED are bounded in count and bytes; past either, the
//! view is invalidated with RESYNC_REQUIRED and the client requests a
//! newer one. Frames are appended to the caller's lists: STATE ones for the
//! view's ordered stream, CONTROL ones for replies and invalidations.
//!
//! Not thread-safe: the owner serializes calls.

const std = @import("std");
const wire = @import("wire.zig");
const record = @import("origin_record.zig");
const origin_store = @import("origin_store.zig");
const freshness = @import("freshness.zig");

const schema = wire.schema;
const Key = record.Key;

pub const Frames = std.ArrayList([]u8);

pub fn freeFrames(alloc: std.mem.Allocator, frames: *Frames) void {
    for (frames.items) |f| alloc.free(f);
    frames.deinit(alloc);
}

/// Where a call's frames go, each owned by the list.
pub const Out = struct {
    state: *Frames,
    control: *Frames,
};

pub const Limits = struct {
    /// The client's receive limits: a view past them is refused.
    max_records: u64,
    max_view_bytes: u64,
    max_record_bytes: u64,
    max_frame_bytes: u64,
    /// Deltas sent and not yet APPLIED; past either, the view is resynced.
    max_pending_deltas: u32,
    max_pending_bytes: u64,
};

/// The client's request, as VIEW_REQUEST carries it.
pub const Request = struct {
    view_mode: u16,
    request_resume: bool,
    /// All zero, as it must be without resume.
    cursor: schema.ResumeCursor.View = .{},
    view_generation: u64,
};

/// How long a client waits before requesting a view again after the broker
/// invalidated one for capacity.
pub const resync_retry_ns: u64 = 250 * std.time.ns_per_ms;

/// The least time between the freshness queries a view answers: one
/// sooner is refused with LIMIT, so a client cannot make the broker
/// capture its view without bound.
pub const min_query_gap_ns: u64 = 100 * std.time.ns_per_ms;

pub const Feed = struct {
    alloc: std.mem.Allocator,
    /// The session's own participant: its origin's records are left out.
    owner: [16]u8,
    limits: Limits,
    /// Request IDs of the broker's own frames: this prefix, then a counter.
    request_prefix: [8]u8,
    next_request: u64 = 1,
    /// The highest view generation requested; an older one starts nothing.
    high_water: u64 = 0,
    /// The request that set `high_water`, which a retransmission repeats,
    /// under its request ID.
    last_request: schema.Id128 = @splat(0),
    last_body: ?Request = null,
    view: ?View = null,
    /// When the view last admitted a freshness query to capture, marker or
    /// not.
    last_query_at: ?u64 = null,

    const View = struct {
        generation: u64,
        cut: u64,
        /// The next DELTA's delivery sequence; the snapshot is zero.
        next_seq: u64 = 1,
        /// The highest delivery sequence APPLIED.
        applied: u64 = 0,
        /// The bytes of each delta sent past `applied`, oldest first.
        pending: std.ArrayList(u64) = .empty,
        pending_bytes: u64 = 0,
    };

    pub fn init(alloc: std.mem.Allocator, owner: [16]u8, limits: Limits, request_prefix: [8]u8) Feed {
        return .{ .alloc = alloc, .owner = owner, .limits = limits, .request_prefix = request_prefix };
    }

    pub fn deinit(self: *Feed) void {
        self.drop();
    }

    fn drop(self: *Feed) void {
        if (self.view) |*v| v.pending.deinit(self.alloc);
        self.view = null;
    }

    fn request(self: *Feed) schema.Id128 {
        var id: schema.Id128 = undefined;
        id[0..8].* = self.request_prefix;
        std.mem.writeInt(u64, id[8..16], self.next_request, .big);
        self.next_request += 1;
        return id;
    }

    /// The current view's generation, if one is being delivered.
    pub fn generation(self: *const Feed) ?u64 {
        return if (self.view) |v| v.generation else null;
    }

    /// VIEW_REQUEST: a newer generation replaces the current view with a
    /// snapshot of `store` at its cut; a retransmission of the current one
    /// does nothing; anything else is answered with ERROR.
    pub fn onRequest(self: *Feed, store: *const origin_store.Store, request_id: schema.Id128, req: Request, out: Out) error{OutOfMemory}!void {
        if (req.view_generation == 0) return self.fail(request_id, schema.ERROR_MALFORMED, schema.RECOVERY_NEW_VIEW, out);
        if (req.view_generation == self.high_water) {
            // A retransmission; under another request ID, or changed, a
            // conflict.
            if (std.mem.eql(u8, &request_id, &self.last_request) and std.meta.eql(self.last_body, @as(?Request, req))) return;
            return self.fail(request_id, schema.ERROR_MALFORMED, schema.RECOVERY_NEW_VIEW, out);
        }
        // An older generation cannot start work again.
        if (req.view_generation < self.high_water) return;
        self.high_water = req.view_generation;
        self.last_request = request_id;
        self.last_body = req;
        // The newer request retires the current view, whatever comes of it.
        self.drop();
        if (req.view_mode != schema.VIEW_ALL or req.request_resume or !std.meta.eql(req.cursor, schema.ResumeCursor.View{}))
            return self.fail(request_id, schema.ERROR_UNSUPPORTED, schema.RECOVERY_TERMINAL, out);
        try self.snapshot(store, request_id, req.view_generation, out);
    }

    fn snapshot(self: *Feed, store: *const origin_store.Store, request_id: schema.Id128, gen: u64, out: Out) error{OutOfMemory}!void {
        var keys: std.ArrayList(Key) = .empty;
        defer keys.deinit(self.alloc);
        var total: u64 = 0;
        var it = store.entries.iterator();
        while (it.next()) |e| {
            if (!self.shows(e.key_ptr.*) or e.value_ptr.change != .upsert) continue;
            try keys.append(self.alloc, e.key_ptr.*);
            total += e.value_ptr.bytes.len;
            if (e.value_ptr.bytes.len > self.limits.max_record_bytes or recordFrameLen(e.value_ptr.bytes.len) > self.limits.max_frame_bytes)
                return self.fail(request_id, schema.ERROR_LIMIT, schema.RECOVERY_NEW_VIEW, out);
        }
        if (keys.items.len > self.limits.max_records or total > self.limits.max_view_bytes)
            return self.fail(request_id, schema.ERROR_LIMIT, schema.RECOVERY_NEW_VIEW, out);
        // Inventory order: each participant before its endpoints.
        std.mem.sort(Key, keys.items, {}, struct {
            fn lt(_: void, a: Key, b: Key) bool {
                return a.lessThan(b);
            }
        }.lt);

        const start = out.state.items.len;
        errdefer {
            for (out.state.items[start..]) |f| self.alloc.free(f);
            out.state.shrinkRetainingCapacity(start);
        }
        try out.state.ensureUnusedCapacity(self.alloc, keys.items.len + 2);
        out.state.appendAssumeCapacity(try self.fixed(.snapshot_begin, schema.ViewBegin{
            .view_generation = gen,
            .store_cut = store.cut,
            .record_count = keys.items.len,
            .total_record_bytes = total,
        }));
        for (keys.items, 0..) |k, i| {
            var head: [28]u8 = undefined;
            std.mem.writeInt(u64, head[0..8], gen, .little);
            std.mem.writeInt(u64, head[8..16], store.cut, .little);
            std.mem.writeInt(u64, head[16..24], i, .little);
            const bytes = store.get(k).?;
            std.mem.writeInt(u32, head[24..28], @intCast(bytes.len), .little);
            out.state.appendAssumeCapacity(wire.allocEnvelope(self.alloc, .snapshot_record, self.request(), &.{ &head, bytes }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FrameTooLarge => unreachable, // Checked against the client's frame limit.
            });
        }
        out.state.appendAssumeCapacity(try self.fixed(.snapshot_end, schema.ViewEnd{
            .view_generation = gen,
            .store_cut = store.cut,
            .record_count = keys.items.len,
            .ready_through_delivery_seq = 0,
        }));
        self.view = .{ .generation = gen, .cut = store.cut };
        // A new view's first query is not held to the old one's gap.
        self.last_query_at = null;
    }

    /// Whether the view shows `key`: every origin but the session's own.
    pub fn shows(self: *const Feed, key: Key) bool {
        return !std.mem.eql(u8, &key.participant_guid, &self.owner);
    }

    /// A committed store change: the next DELTA, if the view shows it. Past
    /// the bounds of deltas not yet APPLIED, the view is invalidated instead.
    pub fn onChange(self: *Feed, change: origin_store.Change, out: Out) error{OutOfMemory}!void {
        const v = &(self.view orelse return);
        if (!self.shows(change.key)) return;
        const kind: u16, const reason: u16 = switch (change.kind) {
            .upsert => .{ schema.DELTA_UPSERT, 0 },
            .remove => .{ schema.DELTA_REMOVE, schema.REASON_ORIGIN_REMOVE },
            .omitted => .{ schema.DELTA_VIEW_WITHDRAW, schema.REASON_ORIGIN_REMOVE },
            .withdrawn => .{ schema.DELTA_VIEW_WITHDRAW, schema.REASON_PARTICIPANT_CLOSE },
        };
        const len = deltaFrameLen(change.bytes.len);
        if (change.bytes.len > self.limits.max_record_bytes or len > self.limits.max_frame_bytes or v.pending.items.len >= self.limits.max_pending_deltas or
            v.pending_bytes + len > self.limits.max_pending_bytes)
            return self.invalidate(schema.ERROR_LIMIT, resync_retry_ns, out);

        var head: [88]u8 = undefined;
        std.mem.writeInt(u64, head[0..8], v.generation, .little);
        std.mem.writeInt(u64, head[8..16], v.next_seq, .little);
        std.mem.writeInt(u16, head[16..18], kind, .little);
        head[18..68].* = entityKey(change.key);
        std.mem.writeInt(u64, head[68..76], change.revision, .little);
        std.mem.writeInt(u64, head[76..84], 0, .little); // freshness generation
        std.mem.writeInt(u32, head[84..88], @intCast(change.bytes.len), .little);
        // The removal reason, aligned to two after the record bytes.
        var tail: [3]u8 = .{ 0, 0, 0 };
        const pad: usize = change.bytes.len & 1;
        std.mem.writeInt(u16, tail[pad..][0..2], reason, .little);
        try out.state.ensureUnusedCapacity(self.alloc, 1);
        try v.pending.ensureUnusedCapacity(self.alloc, 1);
        const frame = wire.allocEnvelope(self.alloc, .delta, self.request(), &.{ &head, change.bytes, tail[0 .. pad + 2] }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FrameTooLarge => unreachable, // Within the client's frame limit.
        };
        out.state.appendAssumeCapacity(frame);
        v.pending.appendAssumeCapacity(len);
        v.pending_bytes += len;
        v.next_seq += 1;
    }

    /// The view can no longer be delivered (the stream refused it, or its
    /// bounds were passed): it is dropped, and RESYNC_REQUIRED tells the
    /// client to request anew. Without memory for that, the caller closes
    /// the session: the client would wait on a view that is gone.
    pub fn invalidate(self: *Feed, reason: u16, retry_after_ns: u64, out: Out) error{OutOfMemory}!void {
        const v = self.view orelse return;
        self.drop();
        try out.control.ensureUnusedCapacity(self.alloc, 1);
        out.control.appendAssumeCapacity(try self.fixed(.resync_required, schema.ResyncRequired{
            .view_generation = v.generation,
            .reason = reason,
            .retry_after_ns = retry_after_ns,
        }));
    }

    /// APPLIED: the client installed the view through `seq`. A claim for
    /// another baseline, or past what was sent, is an ERROR; one for an
    /// older generation, or behind what it applied, changes nothing.
    pub fn onApplied(self: *Feed, request_id: schema.Id128, applied: schema.Applied, out: Out) error{OutOfMemory}!void {
        const v = &(self.view orelse return);
        if (applied.view_generation != v.generation) return;
        if (applied.snapshot_cut != v.cut or applied.applied_delivery_seq >= v.next_seq)
            return self.fail(request_id, schema.ERROR_MALFORMED, schema.RECOVERY_NEW_VIEW, out);
        if (applied.applied_delivery_seq <= v.applied) return;
        const n: usize = @intCast(applied.applied_delivery_seq - v.applied);
        for (v.pending.items[0..n]) |b| v.pending_bytes -= b;
        v.pending.replaceRangeAssumeCapacity(0, n, &.{});
        v.applied = applied.applied_delivery_seq;
    }

    /// Whether a FRESHNESS_QUERY for the current view at `now` would be
    /// answered with a marker, so is worth the caller's capture.
    pub fn takesQuery(self: *const Feed, query: schema.FreshnessQuery, now: u64) bool {
        const v = self.view orelse return false;
        if (query.view_generation != v.generation) return false;
        const last = self.last_query_at orelse return true;
        return now -| last >= min_query_gap_ns;
    }

    /// FRESHNESS_QUERY at `now`: a marker of `members`, the view's
    /// participants as the caller captured them with expiries already
    /// applied, goes on STATE after every delta sent so far. A query for
    /// another generation, or before any view, is ignored: the client's
    /// times out. One within `min_query_gap_ns` of the last admitted is
    /// refused with LIMIT, to retry later; a zero nonce, or a marker the
    /// client's bounds cannot hold, is refused for good. `members` is
    /// sorted in place.
    pub fn onFreshnessQuery(self: *Feed, request_id: schema.Id128, query: schema.FreshnessQuery, now: u64, members: []freshness.Member, bounds: freshness.Bounds, out: Out) error{OutOfMemory}!void {
        const v = self.view orelse return;
        if (query.view_generation != v.generation) return;
        if (!self.takesQuery(query, now)) return self.fail(request_id, schema.ERROR_LIMIT, schema.RECOVERY_RETRY_SAME, out);
        // Admitted: whatever comes of it counts against the gap.
        self.last_query_at = now;
        if (std.mem.allEqual(u8, &query.challenge_nonce, 0)) return self.fail(request_id, schema.ERROR_MALFORMED, schema.RECOVERY_TERMINAL, out);
        const c = freshness.capture(members, bounds) catch return self.fail(request_id, schema.ERROR_LIMIT, schema.RECOVERY_TERMINAL, out);
        var marker: schema.FreshnessMarker = .{
            .view_generation = v.generation,
            .challenge_nonce = query.challenge_nonce,
            .view_delivery_seq = v.next_seq - 1,
            .common_remaining_lease_ns = c.horizon_ns,
        };
        for (c.exceptions) |m| marker.exceptions.appendAssumeCapacity(.{
            .participant_guid = m.origin.participant_guid,
            .incarnation_id = m.origin.incarnation,
            .remaining_lease_ns = m.remaining_ns,
        });
        try out.state.ensureUnusedCapacity(self.alloc, 1);
        const buf = try self.alloc.alloc(u8, @intCast(freshness.markerFrameLen(c.exceptions.len)));
        errdefer self.alloc.free(buf);
        const frame = wire.writeEnvelope(buf, .freshness_marker, self.request(), &.{}, marker) catch unreachable; // Sized for it.
        std.debug.assert(frame.len == buf.len);
        out.state.appendAssumeCapacity(buf);
    }

    /// The client's RESYNC_REQUIRED: it abandoned the view, whose work is
    /// released. Never answered.
    pub fn onResync(self: *Feed, view_generation: u64) void {
        const v = self.view orelse return;
        if (v.generation == view_generation) self.drop();
    }

    fn fail(self: *Feed, related: schema.Id128, code: u16, recovery: u16, out: Out) error{OutOfMemory}!void {
        try out.control.ensureUnusedCapacity(self.alloc, 1);
        out.control.appendAssumeCapacity(try self.fixed(.@"error", schema.ErrorBody{
            .error_code = code,
            .recovery_action = recovery,
            .related_request = related,
        }));
    }

    fn fixed(self: *Feed, operation: wire.Operation, body: anytype) error{OutOfMemory}![]u8 {
        var buf: [256]u8 = undefined;
        const frame = wire.writeEnvelope(&buf, operation, self.request(), &.{}, body) catch unreachable;
        return self.alloc.dupe(u8, frame);
    }
};

/// The established Frame a SNAPSHOT_RECORD of `n` record bytes takes.
fn recordFrameLen(n: usize) u64 {
    return wire.frameLen(24 + 28 + n) catch std.math.maxInt(u64);
}

/// The established Frame a DELTA of `n` record bytes takes.
fn deltaFrameLen(n: usize) u64 {
    return wire.frameLen(24 + 88 + n + (n & 1) + 2) catch std.math.maxInt(u64);
}

/// The wire EntityKey of `k`.
pub fn entityKey(k: Key) [50]u8 {
    var out: [50]u8 = undefined;
    out[0..16].* = k.participant_guid;
    out[16..32].* = k.incarnation;
    std.mem.writeInt(u16, out[32..34], @backingInt(k.kind), .little);
    out[34..50].* = k.entity_guid;
    return out;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const origin = @import("../discovery/origin.zig");

const incarnation: [16]u8 = @splat(0x2e);

fn participantOf(n: u8) [16]u8 {
    var g: [16]u8 = @splat(n);
    g[12..16].* = .{ 0, 0, 1, 0xc1 };
    return g;
}

fn endpointOf(owner: [16]u8, n: u8) [16]u8 {
    var g = owner;
    g[12..16].* = .{ 0, 0, n, 2 };
    return g;
}

/// An origin's session on a store, and records it makes.
const Origin = struct {
    session: origin_store.Session,
    owner: [16]u8,
    made: std.ArrayList([]u8) = .empty,
    next_request: u8 = 1,

    fn init(owner: [16]u8) Origin {
        return .{
            .owner = owner,
            .session = .init(testing.allocator, .{ .participant_guid = owner, .incarnation = incarnation }, .{ .domain_id = 0, .domain_tag = "" }, .{
                .max_records = 16,
                .max_record_bytes = 1024,
                .max_inventory_bytes = 16384,
            }),
        };
    }

    fn deinit(self: *Origin) void {
        self.session.deinit();
        for (self.made.items) |m| testing.allocator.free(m);
        self.made.deinit(testing.allocator);
    }

    fn make(self: *Origin, kind: record.RecordKind, guid: [16]u8, revision: u64, change: record.ChangeKind, tag: u8) ![]u8 {
        var buf: [72]u8 = undefined;
        buf[0..4].* = .{ 0, 0x03, 0, 0 };
        std.mem.writeInt(u16, buf[4..6], if (kind == .participant) 0x0050 else 0x005a, .little);
        std.mem.writeInt(u16, buf[6..8], 16, .little);
        buf[8..24].* = guid;
        buf[24..52].* = (origin.Version{ .incarnation = incarnation, .revision = revision }).encode(.little);
        buf[52..60].* = .{ 0x20, 0x80, 4, 0, tag, 0, 0, 0 };
        buf[60..68].* = .{ 0x0f, 0, 4, 0, 0, 0, 0, 0 };
        buf[68..72].* = .{ 1, 0, 0, 0 };
        const bytes = try record.encode(testing.allocator, .{
            .key = .{ .participant_guid = self.owner, .incarnation = incarnation, .kind = kind, .entity_guid = guid },
            .revision = revision,
            .change = change,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = if (change == .upsert) &record.metadata_full_data else &record.metadata_empty,
            .payload = if (change == .upsert) &buf else &.{},
        });
        try self.made.append(testing.allocator, bytes);
        return bytes;
    }

    fn inventory(self: *Origin, store: *origin_store.Store, generation: u64, items: []const []const u8) !void {
        var total: u64 = 0;
        for (items) |it| total += it.len;
        _ = self.session.onBegin(@splat(1), .{ .inventory_generation = generation, .local_cut = generation, .record_count = items.len, .total_record_bytes = total });
        for (items, 0..) |it, i| _ = self.session.onRecord(@splat(2), generation, i, it);
        _ = (self.session.onEnd(store, @splat(3), .{ .inventory_generation = generation, .record_count = items.len })).commit;
    }

    fn mutate(self: *Origin, store: *origin_store.Store, bytes: []const u8) !void {
        self.next_request += 1;
        _ = (self.session.onMutate(store, @splat(self.next_request), bytes)).commit;
    }
};

/// What a feed sent, decoded.
const Sent = struct {
    state: Frames = .empty,
    control: Frames = .empty,

    fn out(self: *Sent) Out {
        return .{ .state = &self.state, .control = &self.control };
    }

    fn deinit(self: *Sent) void {
        freeFrames(testing.allocator, &self.state);
        freeFrames(testing.allocator, &self.control);
    }

    fn clear(self: *Sent) void {
        self.deinit();
        self.* = .{};
    }

    fn op(frame: []const u8) !wire.Operation {
        return (try wire.preflight(frame, 1 << 21)).operation;
    }

    fn decode(comptime T: type, frame: []const u8, view: *T.View) !void {
        const env = try wire.decodeEnvelope(try wire.preflight(frame, 1 << 21));
        try env.decodeBody(T, view, testing.allocator);
    }
};

/// Feeds the store's changes to a feed.
const Relay = struct {
    feed: *Feed,
    sent: *Sent,
    fn changed(ctx: *anyopaque, change: origin_store.Change) void {
        const self: *Relay = @ptrCast(@alignCast(ctx));
        self.feed.onChange(change, self.sent.out()) catch unreachable;
    }
};

const roomy: Limits = .{ .max_records = 16, .max_view_bytes = 1 << 16, .max_record_bytes = 4096, .max_frame_bytes = 8192, .max_pending_deltas = 8, .max_pending_bytes = 1 << 16 };

fn viewAll(generation: u64) Request {
    return .{ .view_mode = schema.VIEW_ALL, .request_resume = false, .view_generation = generation };
}

test "a store change reports only what views see change: no lost and found for identical records" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const Log = struct {
        kinds: std.ArrayList(origin_store.Change.Kind) = .empty,
        fn changed(ctx: *anyopaque, change: origin_store.Change) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.kinds.append(testing.allocator, change.kind) catch unreachable;
        }
    };
    var log: Log = .{};
    defer log.kinds.deinit(testing.allocator);
    store.observer = .{ .ctx = &log, .changed = Log.changed };
    const a = participantOf(1);
    var o = Origin.init(a);
    defer o.deinit();
    const p = try o.make(.participant, a, 1, .upsert, 0);
    const w = try o.make(.writer, endpointOf(a, 1), 2, .upsert, 0);
    const r = try o.make(.reader, endpointOf(a, 2), 3, .upsert, 0);
    try o.inventory(&store, 1, &.{ p, w, r });
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .upsert, .upsert, .upsert }, log.kinds.items);
    log.kinds.clearRetainingCapacity();
    // The participant unchanged, the writer left out, the reader newer.
    try o.inventory(&store, 2, &.{ p, try o.make(.reader, endpointOf(a, 2), 4, .upsert, 1) });
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .omitted, .upsert }, log.kinds.items);
    log.kinds.clearRetainingCapacity();
    try o.mutate(&store, try o.make(.writer, endpointOf(a, 3), 5, .upsert, 0));
    try o.mutate(&store, try o.make(.writer, endpointOf(a, 3), 6, .remove, 0));
    // A removal of what was never live: nothing.
    try o.mutate(&store, try o.make(.writer, endpointOf(a, 4), 7, .remove, 0));
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .upsert, .remove }, log.kinds.items);
    log.kinds.clearRetainingCapacity();
    // Withdrawn, its live records go; its removals were never live.
    store.withdraw(o.session.identity);
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .withdrawn, .withdrawn }, log.kinds.items);
}

test "a view is the snapshot of other origins' live records at a cut, then a DELTA per change, in sequence" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    try oa.inventory(&store, 1, &.{ try oa.make(.participant, a, 1, .upsert, 0), try oa.make(.writer, endpointOf(a, 1), 2, .upsert, 0) });
    // B's own records are not in B's view.
    try ob.inventory(&store, 1, &.{try ob.make(.participant, b, 1, .upsert, 0)});

    var feed = Feed.init(testing.allocator, b, roomy, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    try testing.expectEqual(@as(usize, 0), sent.control.items.len);
    try testing.expectEqual(@as(usize, 4), sent.state.items.len);
    var begin: schema.ViewBegin.View = .{};
    try Sent.decode(schema.ViewBegin, sent.state.items[0], &begin);
    try testing.expectEqual(@as(u64, 1), begin.view_generation);
    try testing.expectEqual(store.cut, begin.store_cut);
    try testing.expectEqual(@as(u64, 2), begin.record_count);
    // The generated decoder reads the records, participant first.
    var total: u64 = 0;
    for (sent.state.items[1..3], 0..) |f, i| {
        var rec: schema.ViewRecord.View = .{};
        try Sent.decode(schema.ViewRecord, f, &rec);
        defer rec.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, i), rec.item.item_index);
        const r = try record.decode(rec.item.record_bytes.bytes);
        try testing.expectEqual(if (i == 0) record.RecordKind.participant else .writer, r.key.kind);
        total += rec.item.record_bytes.bytes.len;
    }
    try testing.expectEqual(begin.total_record_bytes, total);
    var end: schema.ViewEnd.View = .{};
    try Sent.decode(schema.ViewEnd, sent.state.items[3], &end);
    try testing.expectEqual(@as(u64, 2), end.record_count);
    try testing.expectEqual(@as(u64, 0), end.ready_through_delivery_seq);
    sent.clear();

    // A's changes follow as deltas 1, 2, 3; B's own, not at all.
    const w2 = try oa.make(.writer, endpointOf(a, 1), 3, .upsert, 7);
    try oa.mutate(&store, w2);
    try oa.mutate(&store, try oa.make(.writer, endpointOf(a, 1), 4, .remove, 0));
    try ob.mutate(&store, try ob.make(.writer, endpointOf(b, 1), 2, .upsert, 0));
    store.withdraw(oa.session.identity);
    try testing.expectEqual(@as(usize, 3), sent.state.items.len);
    const expected = [_]struct { u16, u64, u16, usize }{
        .{ schema.DELTA_UPSERT, 3, 0, w2.len },
        .{ schema.DELTA_REMOVE, 4, schema.REASON_ORIGIN_REMOVE, 0 },
        .{ schema.DELTA_VIEW_WITHDRAW, 1, schema.REASON_PARTICIPANT_CLOSE, 0 },
    };
    for (sent.state.items, expected, 1..) |f, e, seq| {
        try testing.expectEqual(wire.Operation.delta, try Sent.op(f));
        var d: schema.Delta.View = .{};
        try Sent.decode(schema.Delta, f, &d);
        defer d.deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 1), d.view_generation);
        try testing.expectEqual(@as(u64, seq), d.delivery_seq);
        try testing.expectEqual(e[0], d.delta_kind);
        try testing.expectEqual(e[1], d.origin_revision);
        try testing.expectEqual(e[2], d.removal_reason);
        try testing.expectEqual(e[3], d.record_bytes.bytes.len);
        try testing.expectEqualSlices(u8, &a, &d.entity.participant_guid);
    }
    store.observer = null;
}

test "VIEW_REQUEST generations increase; a retransmission repeats nothing, a conflict or an unsupported view is an ERROR" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    var feed = Feed.init(testing.allocator, participantOf(2), roomy, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    // Generation zero is malformed.
    try feed.onRequest(&store, @splat(1), viewAll(0), sent.out());
    try testing.expectEqual(wire.Operation.@"error", try Sent.op(sent.control.items[0]));
    sent.clear();
    // An empty view is a BEGIN and an END.
    try feed.onRequest(&store, @splat(2), viewAll(3), sent.out());
    try testing.expectEqual(@as(usize, 2), sent.state.items.len);
    try testing.expectEqual(@as(?u64, 3), feed.generation());
    sent.clear();
    // The same request again: nothing. Another under its generation: ERROR.
    try feed.onRequest(&store, @splat(2), viewAll(3), sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
    try feed.onRequest(&store, @splat(4), viewAll(3), sent.out());
    try testing.expectEqual(@as(usize, 1), sent.control.items.len);
    sent.clear();
    // An older generation starts nothing.
    try feed.onRequest(&store, @splat(5), viewAll(2), sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
    try testing.expectEqual(@as(?u64, 3), feed.generation());
    // A newer one for another mode retires the view, and is refused.
    var topic = viewAll(4);
    topic.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    try feed.onRequest(&store, @splat(6), topic, sent.out());
    var err: schema.ErrorBody.View = .{};
    try Sent.decode(schema.ErrorBody, sent.control.items[0], &err);
    try testing.expectEqual(schema.ERROR_UNSUPPORTED, err.error_code);
    try testing.expectEqualSlices(u8, &@as(schema.Id128, @splat(6)), &err.related_request);
    try testing.expectEqual(@as(?u64, null), feed.generation());
}

test "APPLIED releases deltas; past the bounds of those not applied, the view is invalidated" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    var oa = Origin.init(a);
    defer oa.deinit();
    try oa.inventory(&store, 1, &.{try oa.make(.participant, a, 1, .upsert, 0)});
    var limits = roomy;
    limits.max_pending_deltas = 2;
    var feed = Feed.init(testing.allocator, participantOf(2), limits, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    const cut = store.cut;
    sent.clear();
    try oa.mutate(&store, try oa.make(.writer, endpointOf(a, 1), 2, .upsert, 0));
    try oa.mutate(&store, try oa.make(.writer, endpointOf(a, 2), 3, .upsert, 0));
    try testing.expectEqual(@as(usize, 2), sent.state.items.len);

    // Past what was sent, or for another cut: ERROR. Another generation's,
    // or behind: nothing.
    try feed.onApplied(@splat(7), .{ .view_generation = 1, .snapshot_cut = cut, .applied_delivery_seq = 3 }, sent.out());
    try feed.onApplied(@splat(7), .{ .view_generation = 1, .snapshot_cut = cut + 1, .applied_delivery_seq = 1 }, sent.out());
    try testing.expectEqual(@as(usize, 2), sent.control.items.len);
    try feed.onApplied(@splat(7), .{ .view_generation = 9, .snapshot_cut = cut, .applied_delivery_seq = 1 }, sent.out());
    try feed.onApplied(@splat(7), .{ .view_generation = 1, .snapshot_cut = cut, .applied_delivery_seq = 0 }, sent.out());
    try testing.expectEqual(@as(usize, 2), sent.control.items.len);
    try testing.expectEqual(@as(usize, 2), feed.view.?.pending.items.len);

    // One applied makes room for one more.
    try feed.onApplied(@splat(7), .{ .view_generation = 1, .snapshot_cut = cut, .applied_delivery_seq = 1 }, sent.out());
    try testing.expectEqual(@as(usize, 1), feed.view.?.pending.items.len);
    try oa.mutate(&store, try oa.make(.writer, endpointOf(a, 3), 4, .upsert, 0));
    try testing.expectEqual(@as(usize, 3), sent.state.items.len);
    // The next is past the bound: RESYNC_REQUIRED, and no view.
    try oa.mutate(&store, try oa.make(.writer, endpointOf(a, 4), 5, .upsert, 0));
    try testing.expectEqual(@as(usize, 3), sent.state.items.len);
    try testing.expectEqual(@as(usize, 3), sent.control.items.len);
    var resync: schema.ResyncRequired.View = .{};
    try Sent.decode(schema.ResyncRequired, sent.control.items[2], &resync);
    try testing.expectEqual(@as(u64, 1), resync.view_generation);
    try testing.expectEqual(schema.ERROR_LIMIT, resync.reason);
    try testing.expect(resync.retry_after_ns > 0);
    try testing.expectEqual(@as(?u64, null), feed.generation());
    // The client's newer request starts over.
    sent.clear();
    try feed.onRequest(&store, @splat(2), viewAll(2), sent.out());
    try testing.expectEqual(@as(?u64, 2), feed.generation());
    // Its RESYNC_REQUIRED for an older generation does not touch it; for
    // this one, releases it.
    feed.onResync(1);
    try testing.expectEqual(@as(?u64, 2), feed.generation());
    feed.onResync(2);
    try testing.expectEqual(@as(?u64, null), feed.generation());
}

test "a view past the client's limits is refused" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    var oa = Origin.init(a);
    defer oa.deinit();
    try oa.inventory(&store, 1, &.{ try oa.make(.participant, a, 1, .upsert, 0), try oa.make(.writer, endpointOf(a, 1), 2, .upsert, 0) });
    var sent: Sent = .{};
    defer sent.deinit();
    for ([_]Limits{
        .{ .max_records = 1, .max_view_bytes = 1 << 16, .max_record_bytes = 4096, .max_frame_bytes = 8192, .max_pending_deltas = 8, .max_pending_bytes = 1 << 16 },
        .{ .max_records = 16, .max_view_bytes = 64, .max_record_bytes = 4096, .max_frame_bytes = 8192, .max_pending_deltas = 8, .max_pending_bytes = 1 << 16 },
        .{ .max_records = 16, .max_view_bytes = 1 << 16, .max_record_bytes = 4096, .max_frame_bytes = 96, .max_pending_deltas = 8, .max_pending_bytes = 1 << 16 },
    }) |limits| {
        var feed = Feed.init(testing.allocator, participantOf(2), limits, @splat(9));
        defer feed.deinit();
        sent.clear();
        try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
        try testing.expectEqual(@as(usize, 0), sent.state.items.len);
        var err: schema.ErrorBody.View = .{};
        try Sent.decode(schema.ErrorBody, sent.control.items[0], &err);
        try testing.expectEqual(schema.ERROR_LIMIT, err.error_code);
        try testing.expectEqual(@as(?u64, null), feed.generation());
    }
}

test "a DELTA reads as the generated Delta whatever its record's length" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    var feed = Feed.init(testing.allocator, participantOf(2), roomy, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    const key: Key = .{ .participant_guid = participantOf(1), .incarnation = incarnation, .kind = .reader, .entity_guid = endpointOf(participantOf(1), 7) };
    for ([_][]const u8{ "a", "ab", "abc", "abcd", "abcde" }, 0..) |bytes, i| {
        sent.clear();
        try feed.onChange(.{ .key = key, .kind = .upsert, .revision = 40 + i, .bytes = bytes }, sent.out());
        var d: schema.Delta.View = .{};
        try Sent.decode(schema.Delta, sent.state.items[0], &d);
        defer d.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, bytes, d.record_bytes.bytes);
        try testing.expectEqual(@as(u64, 40 + i), d.origin_revision);
        try testing.expectEqual(@as(u16, @backingInt(record.RecordKind.reader)), d.entity.record_kind);
        try testing.expectEqualSlices(u8, &key.entity_guid, &d.entity.entity_guid);
        try testing.expectEqual(@as(u16, 0), d.removal_reason);
        try testing.expectEqual(deltaFrameLen(bytes.len), sent.state.items[0].len);
    }
}

test "a record past the client's record limit refuses the view, or resyncs it; a changed retransmission conflicts" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    var oa = Origin.init(a);
    defer oa.deinit();
    const p = try oa.make(.participant, a, 1, .upsert, 0);
    try oa.inventory(&store, 1, &.{p});
    var sent: Sent = .{};
    defer sent.deinit();
    var limits = roomy;
    limits.max_record_bytes = p.len - 1;
    var feed = Feed.init(testing.allocator, participantOf(2), limits, @splat(9));
    defer feed.deinit();
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    var err: schema.ErrorBody.View = .{};
    try Sent.decode(schema.ErrorBody, sent.control.items[0], &err);
    try testing.expectEqual(schema.ERROR_LIMIT, err.error_code);
    try testing.expectEqual(@as(?u64, null), feed.generation());

    // Within the limit, a later record past it resyncs the view.
    sent.clear();
    feed.limits.max_record_bytes = p.len;
    try feed.onRequest(&store, @splat(2), viewAll(2), sent.out());
    try testing.expectEqual(@as(?u64, 2), feed.generation());
    sent.clear();
    try feed.onChange(.{ .key = (try record.decode(p)).key, .kind = .upsert, .revision = 2, .bytes = &@as([4096]u8, @splat(0)) }, sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len);
    try testing.expectEqual(wire.Operation.resync_required, try Sent.op(sent.control.items[0]));
    try testing.expectEqual(@as(?u64, null), feed.generation());

    // The same request ID and generation with another body: a conflict.
    sent.clear();
    var changed = viewAll(2);
    changed.request_resume = true;
    try feed.onRequest(&store, @splat(2), changed, sent.out());
    try testing.expectEqual(@as(usize, 1), sent.control.items.len);
    try testing.expectEqual(wire.Operation.@"error", try Sent.op(sent.control.items[0]));
    sent.clear();
    try feed.onRequest(&store, @splat(2), viewAll(2), sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
}

test "a delta that cannot be made, nor its RESYNC_REQUIRED, leaves no view to continue past it" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    var oa = Origin.init(a);
    defer oa.deinit();
    const p = try oa.make(.participant, a, 1, .upsert, 0);
    try oa.inventory(&store, 1, &.{p});
    var feed = Feed.init(testing.allocator, participantOf(2), roomy, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    sent.clear();
    const key = (try record.decode(p)).key;

    // Out of memory for the delta, then for the view's RESYNC_REQUIRED.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    feed.alloc = failing.allocator();
    try testing.expectError(error.OutOfMemory, feed.onChange(.{ .key = key, .kind = .upsert, .revision = 2, .bytes = p }, sent.out()));
    try testing.expectError(error.OutOfMemory, feed.invalidate(schema.ERROR_BACKEND_FAILURE, resync_retry_ns, sent.out()));
    feed.alloc = testing.allocator;
    // The view is gone: a later change sends nothing in its sequence.
    try testing.expectEqual(@as(?u64, null), feed.generation());
    try feed.onChange(.{ .key = key, .kind = .upsert, .revision = 3, .bytes = p }, sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
}

test "a freshness marker follows the deltas sent, with the horizon and exceptions of its capture" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    try oa.inventory(&store, 1, &.{try oa.make(.participant, a, 1, .upsert, 0)});
    var feed = Feed.init(testing.allocator, b, roomy, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    const bounds: freshness.Bounds = .{ .max_exceptions = 4, .max_marker_bytes = 4096, .max_frame_bytes = 8192, .target_ns = 10 };
    const query: schema.FreshnessQuery = .{ .view_generation = 1, .challenge_nonce = @splat(5) };
    var members = [_]freshness.Member{
        .{ .origin = .{ .participant_guid = a, .incarnation = incarnation }, .remaining_ns = 20 },
        .{ .origin = .{ .participant_guid = participantOf(3), .incarnation = incarnation }, .remaining_ns = 4 },
    };
    // Before any view: nothing.
    try feed.onFreshnessQuery(@splat(1), query, 0, &members, bounds, sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);

    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    try oa.mutate(&store, try oa.make(.writer, endpointOf(a, 1), 2, .upsert, 0));
    try feed.onFreshnessQuery(@splat(2), query, 0, &members, bounds, sent.out());
    // BEGIN, RECORD, END, DELTA 1, then the marker.
    try testing.expectEqual(@as(usize, 5), sent.state.items.len);
    const frame = sent.state.items[4];
    try testing.expectEqual(wire.Operation.freshness_marker, try Sent.op(frame));
    var m: schema.FreshnessMarker.View = .{};
    try Sent.decode(schema.FreshnessMarker, frame, &m);
    try testing.expectEqual(@as(u64, 1), m.view_generation);
    try testing.expectEqualSlices(u8, &query.challenge_nonce, &m.challenge_nonce);
    try testing.expectEqual(@as(u64, 1), m.view_delivery_seq);
    try testing.expectEqual(@as(u64, 10), m.common_remaining_lease_ns);
    try testing.expectEqual(@as(usize, 1), m.exceptions.len);
    try testing.expectEqualSlices(u8, &participantOf(3), &m.exceptions.slice()[0].participant_guid);
    try testing.expectEqual(@as(u64, 4), m.exceptions.slice()[0].remaining_lease_ns);
    try testing.expectEqual(@as(usize, 0), sent.control.items.len);
    sent.clear();

    // Another generation: ignored. One sooner than the gap after the last
    // admitted: LIMIT, to retry. A zero nonce, or bounds that hold no
    // marker: refused for good, though each counts against the gap.
    const gap = min_query_gap_ns;
    try testing.expect(!feed.takesQuery(.{ .view_generation = 2, .challenge_nonce = @splat(6) }, gap));
    try feed.onFreshnessQuery(@splat(3), .{ .view_generation = 2, .challenge_nonce = @splat(6) }, gap, &members, bounds, sent.out());
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
    try testing.expect(!feed.takesQuery(query, gap - 1));
    try feed.onFreshnessQuery(@splat(5), .{ .view_generation = 1, .challenge_nonce = @splat(6) }, gap - 1, &members, bounds, sent.out());
    try feed.onFreshnessQuery(@splat(4), .{ .view_generation = 1, .challenge_nonce = @splat(0) }, gap, &members, bounds, sent.out());
    try testing.expect(!feed.takesQuery(query, gap + 1));
    try feed.onFreshnessQuery(@splat(6), .{ .view_generation = 1, .challenge_nonce = @splat(6) }, gap + 1, &members, bounds, sent.out());
    var tight = bounds;
    tight.max_marker_bytes = freshness.markerBodyLen(0) - 1;
    try feed.onFreshnessQuery(@splat(7), .{ .view_generation = 1, .challenge_nonce = @splat(8) }, 2 * gap, &members, tight, sent.out());
    try testing.expect(!feed.takesQuery(query, 3 * gap - 1));
    try testing.expectEqual(@as(usize, 0), sent.state.items.len);
    try testing.expectEqual(@as(usize, 4), sent.control.items.len);
    const codes = [_]struct { u16, u16, u8 }{
        .{ schema.ERROR_LIMIT, schema.RECOVERY_RETRY_SAME, 5 },
        .{ schema.ERROR_MALFORMED, schema.RECOVERY_TERMINAL, 4 },
        .{ schema.ERROR_LIMIT, schema.RECOVERY_RETRY_SAME, 6 },
        .{ schema.ERROR_LIMIT, schema.RECOVERY_TERMINAL, 7 },
    };
    for (sent.control.items, codes) |f, e| {
        var err: schema.ErrorBody.View = .{};
        try Sent.decode(schema.ErrorBody, f, &err);
        try testing.expectEqual(e[0], err.error_code);
        try testing.expectEqual(e[1], err.recovery_action);
        try testing.expectEqualSlices(u8, &@as([16]u8, @splat(e[2])), &err.related_request);
    }
    sent.clear();
    // Past the gap, answered again.
    try testing.expect(feed.takesQuery(query, 3 * gap));
    try feed.onFreshnessQuery(@splat(9), .{ .view_generation = 1, .challenge_nonce = @splat(9) }, 3 * gap, &members, bounds, sent.out());
    try testing.expectEqual(@as(usize, 1), sent.state.items.len);
    // A new view's first query is answered at once.
    try feed.onRequest(&store, @splat(10), viewAll(2), sent.out());
    sent.clear();
    try feed.onFreshnessQuery(@splat(11), .{ .view_generation = 2, .challenge_nonce = @splat(9) }, 3 * gap + 1, &members, bounds, sent.out());
    try testing.expectEqual(@as(usize, 1), sent.state.items.len);
    try testing.expectEqual(wire.Operation.freshness_marker, try Sent.op(sent.state.items[0]));
}

test "a marker that cannot be allocated leaves nothing queued" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    var feed = Feed.init(testing.allocator, participantOf(2), roomy, @splat(9));
    defer feed.deinit();
    var sent: Sent = .{};
    defer sent.deinit();
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    sent.clear();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    feed.alloc = failing.allocator();
    defer feed.alloc = testing.allocator;
    const bounds: freshness.Bounds = .{ .max_exceptions = 4, .max_marker_bytes = 4096, .max_frame_bytes = 8192, .target_ns = 10 };
    try testing.expectError(error.OutOfMemory, feed.onFreshnessQuery(@splat(2), .{ .view_generation = 1, .challenge_nonce = @splat(5) }, 0, &.{}, bounds, sent.out()));
    try testing.expectEqual(@as(usize, 0), sent.state.items.len);
}
