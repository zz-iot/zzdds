//! The broker's view side for one admitted session (docs/design/broker/
//! protocol.md "Snapshot installation and bounded convergence", "View
//! request correlation and recovery"): VIEW_REQUEST generations, the
//! snapshot of the store at a cut, then a DELTA for each later change, in
//! contiguous delivery sequence, until APPLIED acknowledges them.
//!
//! The view, without resume, is VIEW_ALL: every live record of every other
//! origin; or VIEW_TOPIC_CANDIDATES (security-and-filtering.md "Disclosure
//! and candidate filtering"): the other origins' endpoints on a topic where
//! the session's own origin has an endpoint of the opposite direction, and
//! the participant of each shown; or VIEW_TOPIC_PARTITION_CANDIDATES: of
//! those, the ones whose partitions match such an endpoint's, by the DDS
//! partition rules. The session's own origin is left out; its
//! participant knows its own state (api.md "Broker-independent local
//! discovery"). As its endpoints come, go or change, and as the other
//! origins' change, candidates are sent, or withdrawn for the view's
//! interest. The snapshot goes in one turn, so no
//! change falls between its cut and its END: the ready-through target is the
//! baseline itself, delivery sequence zero.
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
const introduction = @import("introduction.zig");
const qos_match = @import("../dcps/qos_match.zig");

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
    /// The view mode the session was admitted for: requests for another are
    /// refused.
    view_mode: u16 = schema.VIEW_ALL,
    /// A candidate view's state, while it is delivered.
    candidates: ?Candidates = null,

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
        if (self.candidates) |*c| c.deinit(self.alloc);
        self.candidates = null;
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
        if (req.view_mode != self.view_mode or req.request_resume or !std.meta.eql(req.cursor, schema.ResumeCursor.View{}))
            return self.fail(request_id, schema.ERROR_UNSUPPORTED, schema.RECOVERY_TERMINAL, out);
        try self.snapshot(store, request_id, req.view_generation, out);
    }

    fn snapshot(self: *Feed, store: *const origin_store.Store, request_id: schema.Id128, gen: u64, out: Out) error{OutOfMemory}!void {
        const by_partition: ?bool = switch (self.view_mode) {
            schema.VIEW_ALL => null,
            schema.VIEW_TOPIC_CANDIDATES => false,
            schema.VIEW_TOPIC_PARTITION_CANDIDATES => true,
            // Admission offers no other.
            else => unreachable,
        };
        if (by_partition) |b| {
            self.candidates = .{ .by_partition = b };
            errdefer self.drop();
            try self.candidates.?.build(self.alloc, store, self.owner);
        }
        // Without a view, the candidates go with an early return.
        errdefer self.drop();
        var keys: std.ArrayList(Key) = .empty;
        defer keys.deinit(self.alloc);
        var total: u64 = 0;
        var it = store.entries.iterator();
        while (it.next()) |e| {
            if (!self.shows(e.key_ptr.*) or e.value_ptr.change != .upsert) continue;
            try keys.append(self.alloc, e.key_ptr.*);
            total += e.value_ptr.bytes.len;
            if (e.value_ptr.bytes.len > self.limits.max_record_bytes or recordFrameLen(e.value_ptr.bytes.len) > self.limits.max_frame_bytes) {
                self.drop();
                return self.fail(request_id, schema.ERROR_LIMIT, schema.RECOVERY_NEW_VIEW, out);
            }
        }
        if (keys.items.len > self.limits.max_records or total > self.limits.max_view_bytes) {
            self.drop();
            return self.fail(request_id, schema.ERROR_LIMIT, schema.RECOVERY_NEW_VIEW, out);
        }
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

    /// Whether the view shows `key`: every origin but the session's own, or
    /// in a candidate view, the candidates sent.
    pub fn shows(self: *const Feed, key: Key) bool {
        if (std.mem.eql(u8, &key.participant_guid, &self.owner)) return false;
        if (self.view_mode == schema.VIEW_ALL) return true;
        const c = self.candidates orelse return false;
        return c.shown.contains(key);
    }

    /// A committed store change, `store` already holding it: the next DELTA,
    /// if the view shows it; in a candidate view, also what it shows or no
    /// longer shows for it. Past the bounds of deltas not yet APPLIED, the
    /// view is invalidated instead. Out of memory, the caller invalidates
    /// the view.
    pub fn onChange(self: *Feed, store: *const origin_store.Store, change: origin_store.Change, out: Out) error{OutOfMemory}!void {
        if (self.view == null) return;
        if (self.candidates == null) {
            if (!self.shows(change.key)) return;
            _ = try self.emitChange(change, out);
            return;
        }
        const c = &self.candidates.?;
        const key = change.key;
        if (std.mem.eql(u8, &key.participant_guid, &self.owner)) {
            // The session's own endpoints are the view's interest.
            if (key.kind == .participant) return;
            if (change.kind == .upsert) {
                try c.own.ensureUnusedCapacity(self.alloc, 1);
                const ep = try Endpoint.of(self.alloc, key, change.bytes, c.by_partition);
                const held = c.own.getPtr(key);
                if (held != null and held.?.eql(ep)) return ep.deinit(self.alloc);
                const gained = c.want(self.alloc, ep, true) catch |e| {
                    ep.deinit(self.alloc);
                    return e;
                };
                // Held from here: the view's drop frees it.
                if (held) |old| {
                    // Changed: what it showed is weighed again, what it now
                    // shows first, so a participant keeping a candidate stays.
                    _ = c.want(self.alloc, old.*, false) catch unreachable;
                    old.deinit(self.alloc);
                    old.* = ep;
                    try self.expand(store, out);
                    if (self.candidates != null) try self.contract(store, out);
                    return;
                }
                c.own.putAssumeCapacity(key, ep);
                // By partition, any endpoint may bring candidates.
                if (gained or c.by_partition) try self.expand(store, out);
            } else if (c.own.fetchRemove(key)) |kv| {
                defer kv.value.deinit(self.alloc);
                const lost = c.want(self.alloc, kv.value, false) catch unreachable;
                if (lost or c.by_partition) try self.contract(store, out);
            }
            return;
        }
        if (key.kind == .participant) {
            if (change.kind == .upsert) {
                // Shown, or with candidates shown and not yet itself.
                if (!c.shown.contains(key)) {
                    if (c.children.get(key) == null) return;
                    try c.shown.put(self.alloc, key, {});
                }
                _ = try self.emitChange(change, out);
            } else if (c.shown.remove(key)) {
                _ = try self.emitChange(change, out);
            }
            return;
        }
        if (change.kind == .upsert) {
            try c.remote.ensureUnusedCapacity(self.alloc, 1);
            const ep = try Endpoint.of(self.alloc, key, change.bytes, c.by_partition);
            const gop = c.remote.getOrPutAssumeCapacity(key);
            if (gop.found_existing) gop.value_ptr.deinit(self.alloc);
            gop.value_ptr.* = ep;
            const candidate = c.visible(ep);
            if (c.shown.contains(key)) {
                if (candidate) {
                    _ = try self.emitChange(change, out);
                    return;
                }
                // Changed so it no longer matches.
                _ = c.shown.remove(key);
                if (!try self.emit(schema.DELTA_VIEW_WITHDRAW, schema.REASON_VIEW_INTEREST, key, change.revision, &.{}, out)) return;
                try self.dropChild(store, key, true, out);
                return;
            }
            if (!candidate) return;
            try self.show(key);
            if (!try self.showParent(store, key, out)) return;
            _ = try self.emitChange(change, out);
            return;
        }
        if (c.remote.fetchRemove(key)) |kv| kv.value.deinit(self.alloc);
        if (!c.shown.remove(key)) return;
        if (!try self.emitChange(change, out)) return;
        // Withdrawn with its origin, the participant follows as closed.
        try self.dropChild(store, key, change.kind != .withdrawn, out);
    }

    /// Marks `key`, an endpoint, shown, counting it for its participant.
    fn show(self: *Feed, key: Key) error{OutOfMemory}!void {
        const c = &self.candidates.?;
        try c.shown.ensureUnusedCapacity(self.alloc, 1);
        const gop = try c.children.getOrPut(self.alloc, parentOf(key));
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
        c.shown.putAssumeCapacity(key, {});
    }

    /// Sends the participant of `key`, a newly shown endpoint, if it is not
    /// shown yet and the store holds it live. False once the view is gone.
    fn showParent(self: *Feed, store: *const origin_store.Store, key: Key, out: Out) error{OutOfMemory}!bool {
        const c = &self.candidates.?;
        const parent = parentOf(key);
        if (c.shown.contains(parent)) return true;
        const e = store.entries.get(parent) orelse return true;
        if (e.change != .upsert) return true;
        try c.shown.put(self.alloc, parent, {});
        return self.emit(schema.DELTA_UPSERT, 0, parent, e.revision, e.bytes, out);
    }

    /// An endpoint of the participant of `key` is no longer shown: without
    /// another shown, it is withdrawn for the view's interest, if
    /// `withdraw_parent`.
    fn dropChild(self: *Feed, store: *const origin_store.Store, key: Key, withdraw_parent: bool, out: Out) error{OutOfMemory}!void {
        const c = &(self.candidates orelse return);
        const parent = parentOf(key);
        const n = c.children.getPtr(parent) orelse return;
        n.* -= 1;
        if (n.* != 0) return;
        _ = c.children.remove(parent);
        if (!withdraw_parent or !c.shown.remove(parent)) return;
        const revision = if (store.entries.get(parent)) |e| e.revision else 0;
        _ = try self.emit(schema.DELTA_VIEW_WITHDRAW, schema.REASON_VIEW_INTEREST, parent, revision, &.{}, out);
    }

    /// The view's interest grew: the other origins' endpoints now
    /// candidates are sent, each participant before its endpoints.
    fn expand(self: *Feed, store: *const origin_store.Store, out: Out) error{OutOfMemory}!void {
        var keys: std.ArrayList(Key) = .empty;
        defer keys.deinit(self.alloc);
        {
            const c = &self.candidates.?;
            var it = c.remote.iterator();
            while (it.next()) |e| {
                if (c.shown.contains(e.key_ptr.*) or !c.visible(e.value_ptr.*)) continue;
                try keys.append(self.alloc, e.key_ptr.*);
            }
        }
        sortKeys(keys.items);
        for (keys.items) |k| {
            if (self.view == null) return;
            const e = store.entries.get(k) orelse continue;
            if (e.change != .upsert) continue;
            try self.show(k);
            if (!try self.showParent(store, k, out)) return;
            if (!try self.emit(schema.DELTA_UPSERT, 0, k, e.revision, e.bytes, out)) return;
        }
    }

    /// The view's interest shrank: the endpoints shown that are no longer
    /// candidates are withdrawn, and the participants left without any.
    fn contract(self: *Feed, store: *const origin_store.Store, out: Out) error{OutOfMemory}!void {
        var keys: std.ArrayList(Key) = .empty;
        defer keys.deinit(self.alloc);
        {
            const c = &self.candidates.?;
            var it = c.remote.iterator();
            while (it.next()) |e| {
                if (!c.shown.contains(e.key_ptr.*) or c.visible(e.value_ptr.*)) continue;
                try keys.append(self.alloc, e.key_ptr.*);
            }
        }
        sortKeys(keys.items);
        for (keys.items) |k| {
            const c = &(self.candidates orelse return);
            _ = c.shown.remove(k);
            const revision = if (store.entries.get(k)) |e| e.revision else 0;
            if (!try self.emit(schema.DELTA_VIEW_WITHDRAW, schema.REASON_VIEW_INTEREST, k, revision, &.{}, out)) return;
            try self.dropChild(store, k, true, out);
        }
    }

    fn emitChange(self: *Feed, change: origin_store.Change, out: Out) error{OutOfMemory}!bool {
        const kind: u16, const reason: u16 = switch (change.kind) {
            .upsert => .{ schema.DELTA_UPSERT, 0 },
            .remove => .{ schema.DELTA_REMOVE, schema.REASON_ORIGIN_REMOVE },
            .omitted => .{ schema.DELTA_VIEW_WITHDRAW, schema.REASON_ORIGIN_REMOVE },
            .withdrawn => .{ schema.DELTA_VIEW_WITHDRAW, schema.REASON_PARTICIPANT_CLOSE },
        };
        return self.emit(kind, reason, change.key, change.revision, change.bytes, out);
    }

    /// The next DELTA; false once the view is gone, invalidated past its
    /// bounds.
    fn emit(self: *Feed, kind: u16, reason: u16, key: Key, revision: u64, bytes: []const u8, out: Out) error{OutOfMemory}!bool {
        const v = &(self.view orelse return false);
        const len = deltaFrameLen(bytes.len);
        if (bytes.len > self.limits.max_record_bytes or len > self.limits.max_frame_bytes or v.pending.items.len >= self.limits.max_pending_deltas or
            v.pending_bytes + len > self.limits.max_pending_bytes)
        {
            try self.invalidate(schema.ERROR_LIMIT, resync_retry_ns, out);
            return false;
        }

        var head: [88]u8 = undefined;
        std.mem.writeInt(u64, head[0..8], v.generation, .little);
        std.mem.writeInt(u64, head[8..16], v.next_seq, .little);
        std.mem.writeInt(u16, head[16..18], kind, .little);
        head[18..68].* = entityKey(key);
        std.mem.writeInt(u64, head[68..76], revision, .little);
        std.mem.writeInt(u64, head[76..84], 0, .little); // freshness generation
        std.mem.writeInt(u32, head[84..88], @intCast(bytes.len), .little);
        // The removal reason, aligned to two after the record bytes.
        var tail: [3]u8 = .{ 0, 0, 0 };
        const pad: usize = bytes.len & 1;
        std.mem.writeInt(u16, tail[pad..][0..2], reason, .little);
        try out.state.ensureUnusedCapacity(self.alloc, 1);
        try v.pending.ensureUnusedCapacity(self.alloc, 1);
        const frame = wire.allocEnvelope(self.alloc, .delta, self.request(), &.{ &head, bytes, tail[0 .. pad + 2] }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FrameTooLarge => unreachable, // Within the client's frame limit.
        };
        out.state.appendAssumeCapacity(frame);
        v.pending.appendAssumeCapacity(len);
        v.pending_bytes += len;
        v.next_seq += 1;
        return true;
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

/// An endpoint, as candidate filtering sees it.
const Endpoint = struct {
    writer: bool,
    /// Its topic name, owned; null if its record has none to read, so it
    /// is a candidate whatever the interest: filtering keeps what may match.
    topic: ?[]u8,
    /// Its partition names, sliced from `partition_bytes`, empty for the
    /// default partition; null if its record's are unreadable, so it may
    /// match any. Read only for a view by partition.
    partitions: ?[]const []const u8 = &.{},
    partition_bytes: []u8 = &.{},

    fn of(alloc: std.mem.Allocator, key: Key, bytes: []const u8, by_partition: bool) error{OutOfMemory}!Endpoint {
        var ep: Endpoint = .{ .writer = key.kind == .writer, .topic = null };
        const r = record.decode(bytes) catch return .{ .writer = ep.writer, .topic = null, .partitions = null };
        if (topicOf(r.payload)) |name| ep.topic = try alloc.dupe(u8, name);
        errdefer ep.deinit(alloc);
        if (by_partition) try ep.readPartitions(alloc, r.payload);
        return ep;
    }

    /// The PARTITION names of `payload`: the legacy PID's when present, as
    /// SEDP reads them, otherwise the standard PID's. (RTPS 2.5 gives
    /// 0x0035 to CONTENT_FILTER_PROPERTY; read as SEDP reads it, a view
    /// keeps what local matching would.) A name with a NUL inside is
    /// unreadable.
    fn readPartitions(self: *Endpoint, alloc: std.mem.Allocator, payload: []const u8) error{OutOfMemory}!void {
        self.partitions = null;
        const p = blk: {
            const legacy = introduction.findPayloadParameter(payload, pid_partition_legacy) catch return;
            if (legacy) |l| break :blk l;
            break :blk (introduction.findPayloadParameter(payload, pid_partition) catch return) orelse {
                self.partitions = &.{};
                return;
            };
        };
        const v = p.value;
        if (v.len < 4) return;
        const count = std.mem.readInt(u32, v[0..4], p.endian);
        // Each name takes at least its length and NUL.
        if (count > (v.len - 4) / 5) return;
        const copy = try alloc.dupe(u8, v);
        errdefer alloc.free(copy);
        const names = try alloc.alloc([]const u8, count);
        var off: usize = 4;
        for (names) |*name| {
            const n = if (off + 4 <= copy.len) std.mem.readInt(u32, copy[off..][0..4], p.endian) else 0;
            off += 4;
            if (n == 0 or n > copy.len - @min(off, copy.len) or std.mem.indexOfScalar(u8, copy[off..][0..n], 0) != n - 1) {
                alloc.free(names);
                alloc.free(copy);
                return;
            }
            name.* = copy[off .. off + n - 1];
            off = std.mem.alignForward(usize, off + n, 4);
        }
        self.partitions = names;
        self.partition_bytes = copy;
    }

    fn deinit(self: Endpoint, alloc: std.mem.Allocator) void {
        if (self.topic) |t| alloc.free(t);
        if (self.partition_bytes.len != 0) {
            alloc.free(self.partition_bytes);
            alloc.free(self.partitions.?);
        }
    }

    /// The same topic and partitions, as far as they were read.
    fn eql(self: Endpoint, other: Endpoint) bool {
        if ((self.topic == null) != (other.topic == null)) return false;
        if (self.topic) |t| if (!std.mem.eql(u8, t, other.topic.?)) return false;
        if ((self.partitions == null) != (other.partitions == null)) return false;
        const a = self.partitions orelse return true;
        const b = other.partitions.?;
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }

    /// Whether the session's `own` endpoint may match another origin's
    /// `other` by topic and partition: of the opposite direction, on its
    /// topic, with partitions matching. What was not read matches.
    fn matches(own: Endpoint, other: Endpoint) bool {
        if (own.writer == other.writer) return false;
        if (own.topic) |a| if (other.topic) |b| if (!std.mem.eql(u8, a, b)) return false;
        const mine = own.partitions orelse return true;
        const theirs = other.partitions orelse return true;
        const offered, const requested = if (own.writer) .{ mine, theirs } else .{ theirs, mine };
        return qos_match.checkPartition(offered, requested).isCompatible();
    }
};

/// A candidate view's state: the interest of the session's own endpoints,
/// the other origins' endpoints, and what is shown of them.
const Candidates = struct {
    /// Whether candidates match by partition as well as by topic.
    by_partition: bool,
    /// The session's own live endpoints.
    own: std.AutoHashMapUnmanaged(Key, Endpoint) = .empty,
    /// By topic (owned keys), the session's own readers and writers on it.
    wants: std.StringHashMapUnmanaged([2]u32) = .empty,
    /// The session's own readers and writers without a readable topic:
    /// each makes every other origin's endpoint of the opposite direction
    /// a candidate.
    unknown: [2]u32 = .{ 0, 0 },
    /// The other origins' live endpoints.
    remote: std.AutoHashMapUnmanaged(Key, Endpoint) = .empty,
    /// What the view shows: endpoints and their participants.
    shown: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// By participant, its endpoints shown.
    children: std.AutoHashMapUnmanaged(Key, u32) = .empty,

    fn deinit(self: *Candidates, alloc: std.mem.Allocator) void {
        var it = self.own.valueIterator();
        while (it.next()) |e| e.deinit(alloc);
        self.own.deinit(alloc);
        var r = self.remote.valueIterator();
        while (r.next()) |e| e.deinit(alloc);
        self.remote.deinit(alloc);
        var w = self.wants.keyIterator();
        while (w.next()) |k| alloc.free(k.*);
        self.wants.deinit(alloc);
        self.shown.deinit(alloc);
        self.children.deinit(alloc);
    }

    /// From what `store` holds: the interest, the endpoints, and the
    /// candidates with their participants.
    fn build(self: *Candidates, alloc: std.mem.Allocator, store: *const origin_store.Store, owner: [16]u8) error{OutOfMemory}!void {
        var it = store.entries.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (key.kind == .participant or e.value_ptr.change != .upsert) continue;
            const own = std.mem.eql(u8, &key.participant_guid, &owner);
            const map = if (own) &self.own else &self.remote;
            try map.ensureUnusedCapacity(alloc, 1);
            const ep = try Endpoint.of(alloc, key, e.value_ptr.bytes, self.by_partition);
            if (own) _ = self.want(alloc, ep, true) catch |err| {
                ep.deinit(alloc);
                return err;
            };
            map.putAssumeCapacity(key, ep);
        }
        var r = self.remote.iterator();
        while (r.next()) |e| {
            if (!self.visible(e.value_ptr.*)) continue;
            try self.shown.put(alloc, e.key_ptr.*, {});
            const gop = try self.children.getOrPut(alloc, parentOf(e.key_ptr.*));
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
        var c = self.children.keyIterator();
        while (c.next()) |p| {
            const e = store.entries.get(p.*) orelse continue;
            if (e.change == .upsert) try self.shown.put(alloc, p.*, {});
        }
    }

    /// Counts `own` in or out of the interest: whether its topic and
    /// direction were just gained or lost.
    fn want(self: *Candidates, alloc: std.mem.Allocator, own: Endpoint, gained: bool) error{OutOfMemory}!bool {
        const side: usize = @intFromBool(own.writer);
        const topic = own.topic orelse {
            if (gained) {
                self.unknown[side] += 1;
                return self.unknown[side] == 1;
            }
            self.unknown[side] -= 1;
            return self.unknown[side] == 0;
        };
        if (gained) {
            const gop = try self.wants.getOrPut(alloc, topic);
            if (!gop.found_existing) {
                gop.key_ptr.* = alloc.dupe(u8, topic) catch |e| {
                    self.wants.removeByPtr(gop.key_ptr);
                    return e;
                };
                gop.value_ptr.* = .{ 0, 0 };
            }
            gop.value_ptr[side] += 1;
            return gop.value_ptr[side] == 1;
        }
        const counts = self.wants.getPtr(topic) orelse return false;
        counts[side] -= 1;
        if (counts[side] != 0) return false;
        if (counts[1 - side] == 0) {
            const kv = self.wants.fetchRemove(topic).?;
            alloc.free(kv.key);
        }
        return true;
    }

    /// Whether another origin's `ep` is a candidate: one of the session's
    /// own endpoints is of the opposite direction on its topic, or without
    /// a readable one, and by partition, matches its partitions. Filtering
    /// keeps what may match.
    fn visible(self: *const Candidates, ep: Endpoint) bool {
        const side: usize = @intFromBool(!ep.writer);
        if (ep.topic) |topic| {
            const n = if (self.wants.get(topic)) |counts| counts[side] else 0;
            if (n == 0 and self.unknown[side] == 0) return false;
        }
        if (!self.by_partition) return true;
        var it = self.own.valueIterator();
        while (it.next()) |own| if (own.matches(ep)) return true;
        return false;
    }
};

/// The participant record of `key`'s origin.
fn parentOf(key: Key) Key {
    return .{ .participant_guid = key.participant_guid, .incarnation = key.incarnation, .kind = .participant, .entity_guid = key.participant_guid };
}

fn sortKeys(keys: []Key) void {
    std.mem.sort(Key, keys, {}, struct {
        fn lt(_: void, a: Key, b: Key) bool {
            return a.lessThan(b);
        }
    }.lt);
}

/// The topic name of an endpoint record's payload, if it carries one.
fn topicOf(payload: []const u8) ?[]const u8 {
    const p = (introduction.findPayloadParameter(payload, pid_topic_name) catch return null) orelse return null;
    if (p.value.len < 5) return null;
    const n = std.mem.readInt(u32, p.value[0..4], p.endian);
    if (n == 0 or n > p.value.len - 4 or p.value[4 + n - 1] != 0) return null;
    return p.value[4 .. 4 + n - 1];
}

const pid_topic_name: u16 = 0x0005;
const pid_partition: u16 = 0x0029;
const pid_partition_legacy: u16 = 0x0035;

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

    /// An endpoint record on `topic`; `tag` changes its content.
    fn endpoint(self: *Origin, kind: record.RecordKind, guid: [16]u8, revision: u64, topic: []const u8, tag: u8) ![]u8 {
        return self.endpointWith(kind, guid, revision, topic, &.{}, tag);
    }

    /// An endpoint record in `names`' partitions.
    fn partitioned(self: *Origin, kind: record.RecordKind, guid: [16]u8, revision: u64, topic: []const u8, names: []const []const u8, tag: u8) ![]u8 {
        const param = try partitionParam(0x0029, names);
        defer testing.allocator.free(param);
        return self.endpointWith(kind, guid, revision, topic, param, tag);
    }

    /// An endpoint record, with `extra` parameters after its topic name.
    fn endpointWith(self: *Origin, kind: record.RecordKind, guid: [16]u8, revision: u64, topic: []const u8, extra: []const u8, tag: u8) ![]u8 {
        return self.endpointIn(.little, kind, guid, revision, topic, extra, tag);
    }

    /// An endpoint record whose payload is in `endian` order, `extra`
    /// already in it.
    fn endpointIn(self: *Origin, endian: std.builtin.Endian, kind: record.RecordKind, guid: [16]u8, revision: u64, topic: []const u8, extra: []const u8, tag: u8) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        const a = testing.allocator;
        const W = struct {
            fn int(b: *std.ArrayList(u8), comptime T: type, v: T, e: std.builtin.Endian) !void {
                var x: [@sizeOf(T)]u8 = undefined;
                std.mem.writeInt(T, &x, v, e);
                try b.appendSlice(testing.allocator, &x);
            }
        };
        try buf.appendSlice(a, &.{ 0, if (endian == .little) 0x03 else 0x02, 0, 0 });
        try W.int(&buf, u16, 0x5a, endian);
        try W.int(&buf, u16, 16, endian);
        try buf.appendSlice(a, &guid);
        try buf.appendSlice(a, &(origin.Version{ .incarnation = incarnation, .revision = revision }).encode(endian));
        try W.int(&buf, u16, 0x8020, endian);
        try W.int(&buf, u16, 4, endian);
        try W.int(&buf, u32, tag, endian);
        try W.int(&buf, u16, 0x0f, endian);
        try W.int(&buf, u16, 4, endian);
        try W.int(&buf, u32, 0, endian);
        const n: u32 = @intCast(topic.len + 1);
        const padded = std.mem.alignForward(usize, 4 + n, 4);
        try W.int(&buf, u16, 0x05, endian);
        try W.int(&buf, u16, @intCast(padded), endian);
        try W.int(&buf, u32, n, endian);
        try buf.appendSlice(a, topic);
        try buf.appendNTimes(a, 0, padded - 4 - topic.len);
        try buf.appendSlice(a, extra);
        try W.int(&buf, u16, 1, endian);
        try W.int(&buf, u16, 0, endian);
        const bytes = try record.encode(a, .{
            .key = .{ .participant_guid = self.owner, .incarnation = incarnation, .kind = kind, .entity_guid = guid },
            .revision = revision,
            .change = .upsert,
            .encoding = if (endian == .little) .pl_cdr_le else .pl_cdr_be,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = &record.metadata_full_data,
            .payload = buf.items,
        });
        try self.made.append(a, bytes);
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
    store: *const origin_store.Store,
    fn changed(ctx: *anyopaque, change: origin_store.Change) void {
        const self: *Relay = @ptrCast(@alignCast(ctx));
        self.feed.onChange(self.store, change, self.sent.out()) catch unreachable;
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
        records: std.ArrayList(record.RecordKind) = .empty,
        fn changed(ctx: *anyopaque, change: origin_store.Change) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.kinds.append(testing.allocator, change.kind) catch unreachable;
            self.records.append(testing.allocator, change.key.kind) catch unreachable;
        }
    };
    var log: Log = .{};
    defer log.kinds.deinit(testing.allocator);
    defer log.records.deinit(testing.allocator);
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
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .upsert, .omitted }, log.kinds.items);
    log.kinds.clearRetainingCapacity();
    try o.mutate(&store, try o.make(.writer, endpointOf(a, 3), 5, .upsert, 0));
    try o.mutate(&store, try o.make(.writer, endpointOf(a, 3), 6, .remove, 0));
    // A removal of what was never live: nothing.
    try o.mutate(&store, try o.make(.writer, endpointOf(a, 4), 7, .remove, 0));
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .upsert, .remove }, log.kinds.items);
    log.kinds.clearRetainingCapacity();
    log.records.clearRetainingCapacity();
    // Withdrawn, its live records go, endpoints before the participant;
    // its removals were never live.
    store.withdraw(o.session.identity);
    try testing.expectEqualSlices(origin_store.Change.Kind, &.{ .withdrawn, .withdrawn }, log.kinds.items);
    try testing.expectEqualSlices(record.RecordKind, &.{ .reader, .participant }, log.records.items);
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
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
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

fn topicView(generation: u64) Request {
    return .{ .view_mode = schema.VIEW_TOPIC_CANDIDATES, .request_resume = false, .view_generation = generation };
}

fn partitionView(generation: u64) Request {
    return .{ .view_mode = schema.VIEW_TOPIC_PARTITION_CANDIDATES, .request_resume = false, .view_generation = generation };
}

/// A little-endian PARTITION parameter `pid` of `names`, owned.
fn partitionParam(pid: u16, names: []const []const u8) ![]u8 {
    var v: std.ArrayList(u8) = .empty;
    defer v.deinit(testing.allocator);
    const a = testing.allocator;
    try v.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(names.len))));
    for (names) |n| {
        try v.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(n.len + 1))));
        try v.appendSlice(a, n);
        try v.append(a, 0);
        try v.appendNTimes(a, 0, std.mem.alignForward(usize, v.items.len, 4) - v.items.len);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, pid)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(v.items.len))));
    try out.appendSlice(a, v.items);
    return out.toOwnedSlice(a);
}

/// A feed of `owner`'s session in `mode`, its view installed, each store
/// change relayed to it.
const Watched = struct {
    feed: Feed,
    sent: Sent = .{},
    relay: Relay = undefined,

    fn start(self: *Watched, store: *origin_store.Store, owner: [16]u8, mode: u16) !void {
        var limits = roomy;
        limits.max_pending_deltas = 32;
        self.* = .{ .feed = Feed.init(testing.allocator, owner, limits, @splat(9)) };
        self.feed.view_mode = mode;
        self.relay = .{ .feed = &self.feed, .sent = &self.sent, .store = store };
        store.observer = .{ .ctx = &self.relay, .changed = Relay.changed };
        try self.feed.onRequest(store, @splat(1), .{ .view_mode = mode, .request_resume = false, .view_generation = 1 }, self.sent.out());
        self.sent.clear();
    }

    fn deinit(self: *Watched, store: *origin_store.Store) void {
        store.observer = null;
        self.sent.deinit();
        self.feed.deinit();
    }

    fn shows(self: *const Watched, owner: [16]u8, kind: record.RecordKind, guid: [16]u8) bool {
        return self.feed.shows(.{ .participant_guid = owner, .incarnation = incarnation, .kind = kind, .entity_guid = guid });
    }

    /// The deltas sent since the last call match `expected`.
    fn expect(self: *Watched, expected: []const Seen) !void {
        try testing.expectEqual(@as(usize, 0), self.sent.control.items.len);
        try expectSeen(self.sent.state.items, expected);
        self.sent.clear();
    }
};

/// A delta's kind, removal reason, and entity, as sent.
const Seen = struct { kind: u16, reason: u16, entity: [16]u8 };

fn seen(frames: []const []u8) ![]Seen {
    const out = try testing.allocator.alloc(Seen, frames.len);
    errdefer testing.allocator.free(out);
    for (frames, out) |f, *o| {
        var d: schema.Delta.View = .{};
        try Sent.decode(schema.Delta, f, &d);
        defer d.deinit(testing.allocator);
        o.* = .{ .kind = d.delta_kind, .reason = d.removal_reason, .entity = d.entity.entity_guid };
    }
    return out;
}

fn expectSeen(frames: []const []u8, expected: []const Seen) !void {
    const got = try seen(frames);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(Seen, expected, got);
}

fn upserted(entity: [16]u8) Seen {
    return .{ .kind = schema.DELTA_UPSERT, .reason = 0, .entity = entity };
}

fn lostInterest(entity: [16]u8) Seen {
    return .{ .kind = schema.DELTA_VIEW_WITHDRAW, .reason = schema.REASON_VIEW_INTEREST, .entity = entity };
}

test "a topic candidate view shows other origins' opposite endpoints on the session's topics, with their participants" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    const c = participantOf(3);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    var oc = Origin.init(c);
    defer oc.deinit();
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.endpoint(.writer, endpointOf(a, 1), 2, "T", 0),
        try oa.endpoint(.writer, endpointOf(a, 3), 4, "U", 0),
        try oa.endpoint(.reader, endpointOf(a, 2), 3, "T", 0),
    });
    try oc.inventory(&store, 1, &.{ try oc.make(.participant, c, 1, .upsert, 0), try oc.endpoint(.writer, endpointOf(c, 1), 2, "V", 0) });
    // B reads T: A's writer on T is its one candidate.
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.endpoint(.reader, endpointOf(b, 1), 2, "T", 0) });

    var feed = Feed.init(testing.allocator, b, roomy, @splat(9));
    defer feed.deinit();
    feed.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var sent: Sent = .{};
    defer sent.deinit();
    // Another mode than admitted is refused.
    try feed.onRequest(&store, @splat(1), viewAll(1), sent.out());
    try testing.expectEqual(@as(usize, 1), sent.control.items.len);
    try testing.expectEqual(@as(?u64, null), feed.generation());
    sent.clear();

    try feed.onRequest(&store, @splat(2), topicView(2), sent.out());
    try testing.expectEqual(@as(usize, 0), sent.control.items.len);
    try testing.expectEqual(@as(usize, 4), sent.state.items.len);
    var begin: schema.ViewBegin.View = .{};
    try Sent.decode(schema.ViewBegin, sent.state.items[0], &begin);
    try testing.expectEqual(@as(u64, 2), begin.record_count);
    for (sent.state.items[1..3], [_][16]u8{ a, endpointOf(a, 1) }) |f, guid| {
        var rec: schema.ViewRecord.View = .{};
        try Sent.decode(schema.ViewRecord, f, &rec);
        defer rec.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &guid, &(try record.decode(rec.item.record_bytes.bytes)).key.entity_guid);
    }
    // Freshness members follow what is shown.
    const key_of = struct {
        fn f(guid: [16]u8) Key {
            return .{ .participant_guid = guid, .incarnation = incarnation, .kind = .participant, .entity_guid = guid };
        }
    }.f;
    try testing.expect(feed.shows(key_of(a)));
    try testing.expect(!feed.shows(key_of(c)));
    try testing.expect(!feed.shows(key_of(b)));
}

test "the view's interest growing sends candidates; shrinking withdraws them, and participants left without any" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    const c = participantOf(3);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    var oc = Origin.init(c);
    defer oc.deinit();
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.endpoint(.writer, endpointOf(a, 1), 2, "T", 0),
        try oa.endpoint(.writer, endpointOf(a, 3), 4, "U", 0),
    });
    try oc.inventory(&store, 1, &.{ try oc.make(.participant, c, 1, .upsert, 0), try oc.endpoint(.writer, endpointOf(c, 1), 2, "V", 0) });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.endpoint(.reader, endpointOf(b, 1), 2, "T", 0) });

    var feed = Feed.init(testing.allocator, b, roomy, @splat(9));
    defer feed.deinit();
    feed.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    try feed.onRequest(&store, @splat(1), topicView(1), sent.out());
    sent.clear();

    // A writer on U interests B in no writer; a reader on U, in A's.
    try ob.mutate(&store, try ob.endpoint(.writer, endpointOf(b, 2), 3, "U", 0));
    try testing.expectEqual(@as(usize, 0), sent.state.items.len);
    try ob.mutate(&store, try ob.endpoint(.reader, endpointOf(b, 3), 4, "U", 0));
    try expectSeen(sent.state.items, &.{upserted(endpointOf(a, 3))});
    sent.clear();
    // A reader on V brings C, its participant first.
    try ob.mutate(&store, try ob.endpoint(.reader, endpointOf(b, 4), 5, "V", 0));
    try expectSeen(sent.state.items, &.{ upserted(c), upserted(endpointOf(c, 1)) });
    sent.clear();
    // A second reader on V changes nothing; removing it, nothing either.
    try ob.mutate(&store, try ob.endpoint(.reader, endpointOf(b, 5), 6, "V", 0));
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 5), 7, .remove, 0));
    try testing.expectEqual(@as(usize, 0), sent.state.items.len);
    // The last reader on V gone, C's writer and C go, for the interest.
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 4), 8, .remove, 0));
    try expectSeen(sent.state.items, &.{ lostInterest(endpointOf(c, 1)), lostInterest(c) });
    sent.clear();
    // B's reader on T gone, A's writer on T goes; A stays for U.
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 1), 9, .remove, 0));
    try expectSeen(sent.state.items, &.{lostInterest(endpointOf(a, 1))});
    try testing.expect(feed.shows(.{ .participant_guid = a, .incarnation = incarnation, .kind = .participant, .entity_guid = a }));
    sent.clear();
    // A new view of the same interest: A and its writer on U.
    try feed.onRequest(&store, @splat(2), topicView(2), sent.out());
    var begin: schema.ViewBegin.View = .{};
    try Sent.decode(schema.ViewBegin, sent.state.items[0], &begin);
    try testing.expectEqual(@as(u64, 2), begin.record_count);
}

test "other origins' endpoints come and go from a candidate view as they match its interest" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.endpoint(.writer, endpointOf(b, 1), 2, "T", 0) });

    var limits = roomy;
    limits.max_pending_deltas = 32;
    var feed = Feed.init(testing.allocator, b, limits, @splat(9));
    defer feed.deinit();
    feed.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    try feed.onRequest(&store, @splat(1), topicView(1), sent.out());
    sent.clear();

    // A, without a candidate, is not shown; nor its writer on T.
    try oa.inventory(&store, 1, &.{ try oa.make(.participant, a, 1, .upsert, 0), try oa.endpoint(.writer, endpointOf(a, 1), 2, "T", 0) });
    try oa.mutate(&store, try oa.make(.participant, a, 3, .upsert, 1));
    try testing.expectEqual(@as(usize, 0), sent.state.items.len);
    // Its reader on T is a candidate, sent after A; then refreshed.
    try oa.mutate(&store, try oa.endpoint(.reader, endpointOf(a, 2), 4, "T", 0));
    try oa.mutate(&store, try oa.endpoint(.reader, endpointOf(a, 2), 5, "T", 1));
    try oa.mutate(&store, try oa.make(.participant, a, 6, .upsert, 2));
    try expectSeen(sent.state.items, &.{ upserted(a), upserted(endpointOf(a, 2)), upserted(endpointOf(a, 2)), upserted(a) });
    sent.clear();
    // Removed, it goes as removed, and A, left without one, for the interest.
    try oa.mutate(&store, try oa.make(.reader, endpointOf(a, 2), 7, .remove, 0));
    try expectSeen(sent.state.items, &.{
        .{ .kind = schema.DELTA_REMOVE, .reason = schema.REASON_ORIGIN_REMOVE, .entity = endpointOf(a, 2) },
        lostInterest(a),
    });
    sent.clear();
    // Another candidate brings A back; A's close withdraws both.
    try oa.mutate(&store, try oa.endpoint(.reader, endpointOf(a, 3), 8, "T", 0));
    try expectSeen(sent.state.items, &.{ upserted(a), upserted(endpointOf(a, 3)) });
    sent.clear();
    // A's close withdraws its endpoint, then A, as closed.
    store.withdraw(oa.session.identity);
    const closed: Seen = .{ .kind = schema.DELTA_VIEW_WITHDRAW, .reason = schema.REASON_PARTICIPANT_CLOSE, .entity = undefined };
    var endpoint_closed = closed;
    endpoint_closed.entity = endpointOf(a, 3);
    var participant_closed = closed;
    participant_closed.entity = a;
    try expectSeen(sent.state.items, &.{ endpoint_closed, participant_closed });
    try testing.expect(!feed.shows(.{ .participant_guid = a, .incarnation = incarnation, .kind = .participant, .entity_guid = a }));
}

test "an endpoint without a readable topic is a candidate whatever the interest, and as the session's own, makes every opposite one a candidate" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    // A's writer and reader have no topic; its writer on T does.
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.make(.writer, endpointOf(a, 1), 2, .upsert, 0),
        try oa.endpoint(.writer, endpointOf(a, 3), 3, "T", 0),
        try oa.make(.reader, endpointOf(a, 2), 4, .upsert, 0),
    });
    try ob.inventory(&store, 1, &.{try ob.make(.participant, b, 1, .upsert, 0)});

    var feed = Feed.init(testing.allocator, b, roomy, @splat(9));
    defer feed.deinit();
    feed.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    // B has no interest; A's endpoints without a topic are shown all the same.
    try feed.onRequest(&store, @splat(1), topicView(1), sent.out());
    var begin: schema.ViewBegin.View = .{};
    try Sent.decode(schema.ViewBegin, sent.state.items[0], &begin);
    try testing.expectEqual(@as(u64, 3), begin.record_count);
    sent.clear();
    // A reader of B's without a topic makes A's writer on T a candidate too.
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 1), 2, .upsert, 0));
    try expectSeen(sent.state.items, &.{upserted(endpointOf(a, 3))});
    sent.clear();
    // Gone, so is the writer on T.
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 1), 3, .remove, 0));
    try expectSeen(sent.state.items, &.{lostInterest(endpointOf(a, 3))});
}

test "a replacement inventory keeps what its replaced endpoints showed: no participant or candidate flaps" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    const pa = try oa.make(.participant, a, 1, .upsert, 0);
    try oa.inventory(&store, 1, &.{ pa, try oa.endpoint(.writer, endpointOf(a, 1), 2, "T", 0) });
    const pb = try ob.make(.participant, b, 1, .upsert, 0);
    try ob.inventory(&store, 1, &.{ pb, try ob.endpoint(.reader, endpointOf(b, 1), 2, "T", 0) });

    var feed = Feed.init(testing.allocator, b, roomy, @splat(9));
    defer feed.deinit();
    feed.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    try feed.onRequest(&store, @splat(1), topicView(1), sent.out());
    sent.clear();

    // A replaces its writer on T with another: the new one comes, the old
    // goes, and A stays.
    try oa.inventory(&store, 2, &.{ pa, try oa.endpoint(.writer, endpointOf(a, 4), 3, "T", 0) });
    try expectSeen(sent.state.items, &.{
        upserted(endpointOf(a, 4)),
        .{ .kind = schema.DELTA_VIEW_WITHDRAW, .reason = schema.REASON_ORIGIN_REMOVE, .entity = endpointOf(a, 1) },
    });
    sent.clear();
    // B replaces its reader on T with another: its interest holds throughout.
    try ob.inventory(&store, 2, &.{ pb, try ob.endpoint(.reader, endpointOf(b, 2), 3, "T", 0) });
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
    try testing.expect(feed.shows(.{ .participant_guid = a, .incarnation = incarnation, .kind = .participant, .entity_guid = a }));
}

test "a view invalidated while its interest grows sends no more, and its candidates go with it" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.endpoint(.writer, endpointOf(a, 1), 2, "T", 0),
        try oa.endpoint(.writer, endpointOf(a, 3), 3, "T", 0),
        try oa.endpoint(.writer, endpointOf(a, 4), 4, "T", 0),
    });
    try ob.inventory(&store, 1, &.{try ob.make(.participant, b, 1, .upsert, 0)});

    var limits = roomy;
    limits.max_pending_deltas = 2;
    var feed = Feed.init(testing.allocator, b, limits, @splat(9));
    defer feed.deinit();
    feed.view_mode = schema.VIEW_TOPIC_CANDIDATES;
    var sent: Sent = .{};
    defer sent.deinit();
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
    store.observer = .{ .ctx = &relay, .changed = Relay.changed };
    defer store.observer = null;
    try feed.onRequest(&store, @splat(1), topicView(1), sent.out());
    sent.clear();
    // Four candidates, room for two: the view is invalidated after them.
    try ob.mutate(&store, try ob.endpoint(.reader, endpointOf(b, 1), 2, "T", 0));
    try testing.expectEqual(@as(usize, 2), sent.state.items.len);
    try testing.expectEqual(wire.Operation.resync_required, try Sent.op(sent.control.items[0]));
    try testing.expectEqual(@as(?u64, null), feed.generation());
    try testing.expect(feed.candidates == null);
    sent.clear();
    // Later changes find no view.
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 1), 3, .remove, 0));
    try oa.mutate(&store, try oa.endpoint(.writer, endpointOf(a, 5), 5, "T", 0));
    try testing.expectEqual(@as(usize, 0), sent.state.items.len + sent.control.items.len);
}

test "a topic/partition candidate view shows opposite endpoints on the session's topics whose partitions match, by the DDS rules" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    // A's writers on T: in "a", in "b*", in the default partition, in "x".
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.partitioned(.writer, endpointOf(a, 1), 2, "T", &.{"a"}, 0),
        try oa.partitioned(.writer, endpointOf(a, 3), 3, "T", &.{"b*"}, 0),
        try oa.endpoint(.writer, endpointOf(a, 4), 4, "T", 0),
        try oa.partitioned(.writer, endpointOf(a, 5), 5, "T", &.{"x"}, 0),
    });
    // B reads T in "a".
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.partitioned(.reader, endpointOf(b, 1), 2, "T", &.{"a"}, 0) });
    var w: Watched = undefined;
    try w.start(&store, b, schema.VIEW_TOPIC_PARTITION_CANDIDATES);
    defer w.deinit(&store);
    try testing.expect(w.shows(a, .participant, a) and w.shows(a, .writer, endpointOf(a, 1)));
    for ([_]u8{ 3, 4, 5 }) |n| try testing.expect(!w.shows(a, .writer, endpointOf(a, n)));

    // A reader in "bx" matches "b*"; one in the default partition, the default.
    try ob.mutate(&store, try ob.partitioned(.reader, endpointOf(b, 2), 3, "T", &.{"bx"}, 0));
    try w.expect(&.{upserted(endpointOf(a, 3))});
    try ob.mutate(&store, try ob.endpoint(.reader, endpointOf(b, 3), 4, "T", 0));
    try w.expect(&.{upserted(endpointOf(a, 4))});
    // Announced again unchanged, nothing changes.
    try ob.mutate(&store, try ob.partitioned(.reader, endpointOf(b, 1), 5, "T", &.{"a"}, 1));
    try w.expect(&.{});
    // Moved to "c", the reader in "a" no longer holds A's writer in "a".
    try ob.mutate(&store, try ob.partitioned(.reader, endpointOf(b, 1), 6, "T", &.{"c"}, 0));
    try w.expect(&.{lostInterest(endpointOf(a, 1))});
    try ob.mutate(&store, try ob.make(.reader, endpointOf(b, 2), 7, .remove, 0));
    try w.expect(&.{lostInterest(endpointOf(a, 3))});
    // B's reader in the default partition moves to "x": A's writer in "x"
    // comes before its writer in the default partition goes.
    try ob.mutate(&store, try ob.partitioned(.reader, endpointOf(b, 3), 8, "T", &.{"x"}, 0));
    try w.expect(&.{ upserted(endpointOf(a, 5)), lostInterest(endpointOf(a, 4)) });
    // In "*" as well as the default partition, it matches every writer.
    try ob.mutate(&store, try ob.partitioned(.reader, endpointOf(b, 3), 9, "T", &.{ "", "*" }, 0));
    try w.expect(&.{ upserted(endpointOf(a, 1)), upserted(endpointOf(a, 3)), upserted(endpointOf(a, 4)) });
}

test "another origin's endpoint whose partitions change comes into or leaves a topic/partition candidate view, its participant with it" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    try oa.inventory(&store, 1, &.{ try oa.make(.participant, a, 1, .upsert, 0), try oa.partitioned(.writer, endpointOf(a, 1), 2, "T", &.{"a"}, 0) });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.partitioned(.reader, endpointOf(b, 1), 2, "T", &.{"a"}, 0) });
    var w: Watched = undefined;
    try w.start(&store, b, schema.VIEW_TOPIC_PARTITION_CANDIDATES);
    defer w.deinit(&store);
    try testing.expect(w.shows(a, .writer, endpointOf(a, 1)));

    try oa.mutate(&store, try oa.partitioned(.writer, endpointOf(a, 1), 3, "T", &.{"b"}, 0));
    try w.expect(&.{ lostInterest(endpointOf(a, 1)), lostInterest(a) });
    try oa.mutate(&store, try oa.partitioned(.writer, endpointOf(a, 1), 4, "T", &.{"a"}, 0));
    try w.expect(&.{ upserted(a), upserted(endpointOf(a, 1)) });
    // Still matching, its change is sent as such.
    try oa.mutate(&store, try oa.partitioned(.writer, endpointOf(a, 1), 5, "T", &.{ "z", "a" }, 0));
    try w.expect(&.{upserted(endpointOf(a, 1))});
}

test "unreadable partitions may match any; the legacy PARTITION parameter is read before the standard one, as SEDP reads it" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    const legacy = try partitionParam(0x0035, &.{"a"});
    defer testing.allocator.free(legacy);
    const standard = try partitionParam(0x0029, &.{"zzz"});
    defer testing.allocator.free(standard);
    const both = try std.mem.concat(testing.allocator, u8, &.{ standard, legacy });
    defer testing.allocator.free(both);
    // Nine names claimed, room for none; a name without its NUL.
    const short = [_]u8{ 0x29, 0, 4, 0, 9, 0, 0, 0 };
    const unterminated = [_]u8{ 0x29, 0, 12, 0, 1, 0, 0, 0, 2, 0, 0, 0, 'a', 'b', 0, 0 };
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.endpointWith(.writer, endpointOf(a, 1), 2, "T", both, 0),
        try oa.endpointWith(.writer, endpointOf(a, 3), 3, "T", &short, 0),
        try oa.endpointWith(.writer, endpointOf(a, 4), 4, "T", &unterminated, 0),
        try oa.partitioned(.writer, endpointOf(a, 5), 5, "T", &.{"q"}, 0),
        try oa.endpointWith(.writer, endpointOf(a, 6), 6, "T", standard, 0),
    });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.partitioned(.reader, endpointOf(b, 1), 2, "T", &.{"a"}, 0) });
    var w: Watched = undefined;
    try w.start(&store, b, schema.VIEW_TOPIC_PARTITION_CANDIDATES);
    defer w.deinit(&store);
    for ([_]u8{ 1, 3, 4 }) |n| try testing.expect(w.shows(a, .writer, endpointOf(a, n)));
    for ([_]u8{ 5, 6 }) |n| try testing.expect(!w.shows(a, .writer, endpointOf(a, n)));
    // A session's own endpoint with unreadable partitions holds every
    // opposite one on its topic.
    try ob.mutate(&store, try ob.endpointWith(.reader, endpointOf(b, 2), 3, "T", &short, 0));
    try w.expect(&.{ upserted(endpointOf(a, 5)), upserted(endpointOf(a, 6)) });
}

test "a topic candidate whose record changes is weighed again, the session's own endpoints as well as the others'" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    // A's writer without a topic is shown, and its writer on T; its
    // writer on U is not.
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.make(.writer, endpointOf(a, 1), 2, .upsert, 0),
        try oa.endpoint(.writer, endpointOf(a, 3), 3, "U", 0),
        try oa.endpoint(.writer, endpointOf(a, 5), 5, "T", 0),
    });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.endpoint(.reader, endpointOf(b, 1), 2, "T", 0) });
    var w: Watched = undefined;
    try w.start(&store, b, schema.VIEW_TOPIC_CANDIDATES);
    defer w.deinit(&store);
    try testing.expect(w.shows(a, .writer, endpointOf(a, 1)));
    // Its record now names U: no longer a candidate.
    try oa.mutate(&store, try oa.endpoint(.writer, endpointOf(a, 1), 4, "U", 0));
    try w.expect(&.{lostInterest(endpointOf(a, 1))});
    // B's reader moves to U: A's writers on U come, then its writer on T
    // goes, A staying throughout.
    try ob.mutate(&store, try ob.endpoint(.reader, endpointOf(b, 1), 3, "U", 0));
    try w.expect(&.{ upserted(endpointOf(a, 1)), upserted(endpointOf(a, 3)), lostInterest(endpointOf(a, 5)) });
    try testing.expect(w.shows(a, .participant, a));
}

test "partitions are read in the byte order of their record's payload; a name with a NUL inside is unreadable" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    // Big-endian: partitions "q" and "a".
    const be_partitions = [_]u8{ 0, 0x29, 0, 20, 0, 0, 0, 2, 0, 0, 0, 2, 'q', 0, 0, 0, 0, 0, 0, 2, 'a', 0, 0, 0 };
    const be = try oa.endpointIn(.big, .writer, endpointOf(a, 1), 2, "T", &be_partitions, 0);
    // One name, "b\0a": unreadable, so it may match.
    const inner_nul = [_]u8{ 0x29, 0, 12, 0, 1, 0, 0, 0, 4, 0, 0, 0, 'b', 0, 'a', 0 };
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        be,
        try oa.endpointWith(.writer, endpointOf(a, 3), 3, "T", &inner_nul, 0),
    });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.partitioned(.reader, endpointOf(b, 1), 2, "T", &.{"zz"}, 0) });
    var w: Watched = undefined;
    try w.start(&store, b, schema.VIEW_TOPIC_PARTITION_CANDIDATES);
    defer w.deinit(&store);
    try testing.expect(!w.shows(a, .writer, endpointOf(a, 1)));
    try testing.expect(w.shows(a, .writer, endpointOf(a, 3)));
    // A reader in "a" holds the big-endian writer.
    try ob.mutate(&store, try ob.partitioned(.reader, endpointOf(b, 2), 3, "T", &.{"a"}, 0));
    try w.expect(&.{upserted(endpointOf(a, 1))});
}

/// A candidate view's snapshot and changes on `alloc`, each failure leaving
/// the view to be invalidated, as the server does.
fn candidateChanges(alloc: std.mem.Allocator, store: *const origin_store.Store, owner: [16]u8, mode: u16, changes: []const origin_store.Change) !void {
    var feed = Feed.init(alloc, owner, roomy, @splat(9));
    defer feed.deinit();
    feed.view_mode = mode;
    var state: Frames = .empty;
    var control: Frames = .empty;
    defer freeFrames(alloc, &state);
    defer freeFrames(alloc, &control);
    const out: Out = .{ .state = &state, .control = &control };
    try feed.onRequest(store, @splat(1), .{ .view_mode = mode, .request_resume = false, .view_generation = 1 }, out);
    for (changes) |c| try feed.onChange(store, c, out);
}

test "a candidate view out of memory at any allocation leaks nothing and frees nothing twice" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.endpoint(.writer, endpointOf(a, 1), 2, "T", 0),
        try oa.endpoint(.writer, endpointOf(a, 3), 3, "U", 0),
    });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.endpoint(.reader, endpointOf(b, 1), 2, "T", 0) });
    // B gains an interest in U, A a new candidate on T, then B loses T.
    const b_u = try ob.endpoint(.reader, endpointOf(b, 2), 3, "U", 0);
    try ob.mutate(&store, b_u);
    const a_t = try oa.endpoint(.writer, endpointOf(a, 4), 4, "T", 0);
    try oa.mutate(&store, a_t);
    const changes = [_]origin_store.Change{
        .{ .key = (try record.decode(b_u)).key, .kind = .upsert, .revision = 3, .bytes = b_u },
        .{ .key = (try record.decode(a_t)).key, .kind = .upsert, .revision = 4, .bytes = a_t },
        .{ .key = (try record.decode(b_u)).key, .kind = .remove, .revision = 5 },
        .{ .key = .{ .participant_guid = b, .incarnation = incarnation, .kind = .reader, .entity_guid = endpointOf(b, 1) }, .kind = .withdrawn, .revision = 2 },
    };
    try std.testing.checkAllAllocationFailures(testing.allocator, candidateChanges, .{ &store, b, schema.VIEW_TOPIC_CANDIDATES, &changes });
}

test "a topic/partition candidate view out of memory at any allocation leaks nothing and frees nothing twice" {
    var store = origin_store.Store.init(testing.allocator);
    defer store.deinit();
    const a = participantOf(1);
    const b = participantOf(2);
    var oa = Origin.init(a);
    defer oa.deinit();
    var ob = Origin.init(b);
    defer ob.deinit();
    try oa.inventory(&store, 1, &.{
        try oa.make(.participant, a, 1, .upsert, 0),
        try oa.partitioned(.writer, endpointOf(a, 1), 2, "T", &.{"a"}, 0),
        try oa.partitioned(.writer, endpointOf(a, 3), 3, "T", &.{ "b", "c" }, 0),
    });
    try ob.inventory(&store, 1, &.{ try ob.make(.participant, b, 1, .upsert, 0), try ob.partitioned(.reader, endpointOf(b, 1), 2, "T", &.{"a"}, 0) });
    // Fed to the view, not the store, so each is a change: B's reader
    // moves to "b"; A's first writer follows it, A's second leaves "b", then
    // the first leaves too, taking A; B's reader moves to a new topic, then
    // is removed.
    const b_moved = try ob.partitioned(.reader, endpointOf(b, 1), 3, "T", &.{"b"}, 0);
    const a1_in = try oa.partitioned(.writer, endpointOf(a, 1), 4, "T", &.{"b*"}, 0);
    const a3_out = try oa.partitioned(.writer, endpointOf(a, 3), 5, "T", &.{"z"}, 0);
    const a1_out = try oa.partitioned(.writer, endpointOf(a, 1), 6, "T", &.{"q"}, 0);
    const b_new_topic = try ob.partitioned(.reader, endpointOf(b, 1), 7, "U", &.{"b"}, 0);
    const changes = [_]origin_store.Change{
        .{ .key = (try record.decode(b_moved)).key, .kind = .upsert, .revision = 3, .bytes = b_moved },
        .{ .key = (try record.decode(a1_in)).key, .kind = .upsert, .revision = 4, .bytes = a1_in },
        .{ .key = (try record.decode(a3_out)).key, .kind = .upsert, .revision = 5, .bytes = a3_out },
        .{ .key = (try record.decode(a1_out)).key, .kind = .upsert, .revision = 6, .bytes = a1_out },
        .{ .key = (try record.decode(b_new_topic)).key, .kind = .upsert, .revision = 7, .bytes = b_new_topic },
        .{ .key = (try record.decode(b_moved)).key, .kind = .remove, .revision = 8 },
    };
    try std.testing.checkAllAllocationFailures(testing.allocator, candidateChanges, .{ &store, b, schema.VIEW_TOPIC_PARTITION_CANDIDATES, &changes });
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
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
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
        try feed.onChange(&store, .{ .key = key, .kind = .upsert, .revision = 40 + i, .bytes = bytes }, sent.out());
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
    try feed.onChange(&store, .{ .key = (try record.decode(p)).key, .kind = .upsert, .revision = 2, .bytes = &@as([4096]u8, @splat(0)) }, sent.out());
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
    try testing.expectError(error.OutOfMemory, feed.onChange(&store, .{ .key = key, .kind = .upsert, .revision = 2, .bytes = p }, sent.out()));
    try testing.expectError(error.OutOfMemory, feed.invalidate(schema.ERROR_BACKEND_FAILURE, resync_retry_ns, sent.out()));
    feed.alloc = testing.allocator;
    // The view is gone: a later change sends nothing in its sequence.
    try testing.expectEqual(@as(?u64, null), feed.generation());
    try feed.onChange(&store, .{ .key = key, .kind = .upsert, .revision = 3, .bytes = p }, sent.out());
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
    var relay: Relay = .{ .feed = &feed, .sent = &sent, .store = &store };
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
