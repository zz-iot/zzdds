//! The client's view side (docs/design/broker/protocol.md "Snapshot
//! installation and bounded convergence", "Client-detected failure"): the
//! snapshot of the generation it requested, staged from SNAPSHOT_BEGIN,
//! RECORD and END and installed whole, then each DELTA in contiguous
//! delivery sequence.
//!
//! Installing a snapshot replaces the installed view, and an observer hears
//! only what changed: a record installed already as it is makes no lost and
//! found. Frames of another generation are ignored. A snapshot that is not
//! whole and in order, a delta out of sequence or contradicting the view,
//! or a view past the client's limits abandons the generation: the caller
//! sends RESYNC_REQUIRED and, after a delay, requests a newer one. What was
//! installed stays until a newer snapshot replaces it.
//!
//! Not thread-safe: the owner serializes calls.

const std = @import("std");
const wire = @import("wire.zig");
const record = @import("origin_record.zig");

const schema = wire.schema;
pub const Key = record.Key;

pub const Limits = struct {
    max_records: u64,
    max_view_bytes: u64,
    max_record_bytes: u64 = std.math.maxInt(u64),
};

/// What the caller does next.
pub const Action = union(enum) {
    none,
    /// Send APPLIED through this delivery sequence.
    applied: u64,
    /// Abandon the generation: RESYNC_REQUIRED with this reason.
    resync: u16,
};

/// An installed record changed: told after the view holds it. Within one
/// change of the view, participants are upserted before their endpoints,
/// and withdrawn after them.
pub const Change = struct {
    key: Key,
    kind: Kind,
    /// An upsert's encoded record, valid for the call.
    bytes: []const u8 = &.{},
    /// A removal's origin revision.
    revision: u64 = 0,

    pub const Kind = enum {
        upsert,
        /// The origin removed it, at `revision`: told whether or not the
        /// view held it, as a removal outlasts the record.
        remove,
        /// The view no longer holds it; the origin did not remove it.
        withdraw,
    };
};

pub const Observer = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque, change: Change) void,
};

const Entry = struct {
    revision: u64,
    /// The encoded OriginRecord, owned.
    bytes: []u8,
};

pub const Stage = struct {
    alloc: std.mem.Allocator,
    limits: Limits,
    /// The generation requested last; zero before any.
    generation: u64 = 0,
    staging: ?Staging = null,
    /// The installed view: records by entity.
    installed: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    installed_bytes: u64 = 0,
    /// Whether `installed` is the requested generation's, and following its
    /// deltas; until then, or once abandoned, it is kept as it was.
    live: bool = false,
    /// The requested generation was abandoned: none of its frames count,
    /// though its snapshot may still arrive.
    abandoned: bool = false,
    cut: u64 = 0,
    applied: u64 = 0,
    observer: ?Observer = null,

    const Staging = struct {
        cut: u64,
        total: u64,
        /// Indexed records, owned; null until received.
        items: []?[]u8,
        received: u64 = 0,
        received_bytes: u64 = 0,
    };

    pub fn init(alloc: std.mem.Allocator, limits: Limits) Stage {
        return .{ .alloc = alloc, .limits = limits };
    }

    pub fn deinit(self: *Stage) void {
        self.dropStaging();
        var it = self.installed.valueIterator();
        while (it.next()) |e| self.alloc.free(e.bytes);
        self.installed.deinit(self.alloc);
    }

    fn dropStaging(self: *Stage) void {
        const st = self.staging orelse return;
        for (st.items) |it| if (it) |b| self.alloc.free(b);
        self.alloc.free(st.items);
        self.staging = null;
    }

    /// A new session: its generations start over. What was installed stays
    /// until its first snapshot replaces it.
    pub fn newSession(self: *Stage) void {
        self.dropStaging();
        self.live = false;
        self.abandoned = false;
        self.generation = 0;
    }

    /// The next generation to request: what the current one staged goes.
    pub fn request(self: *Stage) u64 {
        self.dropStaging();
        self.live = false;
        self.abandoned = false;
        self.generation += 1;
        return self.generation;
    }

    /// The generation is abandoned, by either side: nothing more of it is
    /// taken. What was installed stays.
    pub fn abandon(self: *Stage, generation: u64) void {
        if (generation != self.generation) return;
        self.dropStaging();
        self.live = false;
        self.abandoned = true;
    }

    /// SNAPSHOT_BEGIN.
    pub fn onBegin(self: *Stage, begin: schema.ViewBegin) Action {
        if (begin.view_generation != self.generation or self.abandoned) return .none;
        if (self.staging) |st| {
            // A retransmission; another BEGIN for the generation conflicts.
            if (st.cut == begin.store_cut and st.items.len == begin.record_count and st.total == begin.total_record_bytes) return .none;
            return self.fail(schema.ERROR_MALFORMED);
        }
        if (self.live) return .none;
        if (begin.record_count > self.limits.max_records or begin.total_record_bytes > self.limits.max_view_bytes)
            return self.fail(schema.ERROR_LIMIT);
        const items = self.alloc.alloc(?[]u8, @intCast(begin.record_count)) catch return self.fail(schema.ERROR_LIMIT);
        @memset(items, null);
        self.staging = .{ .cut = begin.store_cut, .total = begin.total_record_bytes, .items = items };
        return .none;
    }

    /// SNAPSHOT_RECORD.
    pub fn onRecord(self: *Stage, view_generation: u64, store_cut: u64, index: u64, bytes: []const u8) Action {
        if (view_generation != self.generation or self.abandoned) return .none;
        const st = &(self.staging orelse return if (self.live) .none else self.fail(schema.ERROR_MALFORMED));
        if (store_cut != st.cut or index >= st.items.len) return self.fail(schema.ERROR_MALFORMED);
        if (st.items[@intCast(index)]) |held| {
            if (std.mem.eql(u8, held, bytes)) return .none;
            return self.fail(schema.ERROR_MALFORMED);
        }
        if (bytes.len > st.total - st.received_bytes) return self.fail(schema.ERROR_MALFORMED);
        if (bytes.len > self.limits.max_record_bytes) return self.fail(schema.ERROR_LIMIT);
        const r = record.decode(bytes) catch return self.fail(schema.ERROR_MALFORMED);
        if (r.change != .upsert) return self.fail(schema.ERROR_MALFORMED);
        const copy = self.alloc.dupe(u8, bytes) catch return self.fail(schema.ERROR_LIMIT);
        st.items[@intCast(index)] = copy;
        st.received += 1;
        st.received_bytes += bytes.len;
        return .none;
    }

    /// SNAPSHOT_END: the whole snapshot, in order, replaces the installed
    /// view at once.
    pub fn onEnd(self: *Stage, end: schema.ViewEnd) Action {
        if (end.view_generation != self.generation or self.abandoned) return .none;
        const st = self.staging orelse return if (self.live) .none else self.fail(schema.ERROR_MALFORMED);
        if (end.store_cut != st.cut or end.record_count != st.items.len or st.received != st.items.len or st.received_bytes != st.total)
            return self.fail(schema.ERROR_MALFORMED);
        // Nothing buffered at the broker is sent ahead of the baseline.
        if (end.ready_through_delivery_seq != 0) return self.fail(schema.ERROR_UNSUPPORTED);
        var prev: ?Key = null;
        for (st.items) |it| {
            const k = (record.decode(it.?) catch unreachable).key;
            if (prev) |p| if (!p.lessThan(k)) return self.fail(schema.ERROR_MALFORMED);
            prev = k;
        }
        var next: std.AutoHashMapUnmanaged(Key, Entry) = .empty;
        next.ensureTotalCapacity(self.alloc, @intCast(st.items.len)) catch return self.fail(schema.ERROR_LIMIT);
        for (st.items) |*it| {
            const r = record.decode(it.*.?) catch unreachable;
            next.putAssumeCapacityNoClobber(r.key, .{ .revision = r.revision, .bytes = it.*.? });
            it.* = null;
        }
        const old = self.installed;
        self.installed = next;
        self.installed_bytes = st.total;
        self.dropStaging();
        self.cut = end.store_cut;
        self.applied = 0;
        self.live = true;
        self.reconcile(old);
        return .{ .applied = 0 };
    }

    /// Tells the observer what the newly installed view changed against
    /// `old`, which it frees.
    fn reconcile(self: *Stage, old_view: std.AutoHashMapUnmanaged(Key, Entry)) void {
        var old = old_view;
        defer {
            var it = old.valueIterator();
            while (it.next()) |e| self.alloc.free(e.bytes);
            old.deinit(self.alloc);
        }
        const o = self.observer orelse return;
        // Endpoints go before their participants; participants come first.
        for ([_]bool{ false, true }) |participants| {
            var gone = old.iterator();
            while (gone.next()) |e| {
                if ((e.key_ptr.kind == .participant) != participants or self.installed.contains(e.key_ptr.*)) continue;
                o.changed(o.ctx, .{ .key = e.key_ptr.*, .kind = .withdraw });
            }
        }
        for ([_]bool{ true, false }) |participants| {
            var now = self.installed.iterator();
            while (now.next()) |e| {
                if ((e.key_ptr.kind == .participant) != participants) continue;
                if (old.get(e.key_ptr.*)) |was| if (std.mem.eql(u8, was.bytes, e.value_ptr.bytes)) continue;
                o.changed(o.ctx, .{ .key = e.key_ptr.*, .kind = .upsert, .bytes = e.value_ptr.bytes });
            }
        }
    }

    pub const Delta = struct {
        view_generation: u64,
        delivery_seq: u64,
        delta_kind: u16,
        entity: Key,
        origin_revision: u64,
        record_bytes: []const u8,
        removal_reason: u16,
    };

    /// DELTA: the next in sequence applies; an earlier one is a duplicate.
    pub fn onDelta(self: *Stage, d: Delta) Action {
        if (d.view_generation != self.generation or !self.live or self.abandoned) return .none;
        if (d.delivery_seq <= self.applied) return .none;
        // A gap: what fills it is not coming on this ordered stream.
        if (d.delivery_seq != self.applied + 1) return self.fail(schema.ERROR_MALFORMED);
        switch (d.delta_kind) {
            schema.DELTA_UPSERT => {
                if (d.removal_reason != 0) return self.fail(schema.ERROR_MALFORMED);
                const r = record.decode(d.record_bytes) catch return self.fail(schema.ERROR_MALFORMED);
                if (r.change != .upsert or !r.key.eql(d.entity) or r.revision != d.origin_revision) return self.fail(schema.ERROR_MALFORMED);
                if (d.record_bytes.len > self.limits.max_record_bytes) return self.fail(schema.ERROR_LIMIT);
                const existing = self.installed.getPtr(d.entity);
                if (existing) |e| if (r.revision <= e.revision) return self.fail(schema.ERROR_MALFORMED);
                const old_len = if (existing) |e| e.bytes.len else 0;
                if ((existing == null and self.installed.count() >= self.limits.max_records) or
                    self.installed_bytes - old_len + d.record_bytes.len > self.limits.max_view_bytes)
                    return self.fail(schema.ERROR_LIMIT);
                const copy = self.alloc.dupe(u8, d.record_bytes) catch return self.fail(schema.ERROR_LIMIT);
                if (existing) |e| {
                    self.alloc.free(e.bytes);
                    e.* = .{ .revision = r.revision, .bytes = copy };
                } else {
                    self.installed.put(self.alloc, d.entity, .{ .revision = r.revision, .bytes = copy }) catch {
                        self.alloc.free(copy);
                        return self.fail(schema.ERROR_LIMIT);
                    };
                }
                self.installed_bytes = self.installed_bytes - old_len + copy.len;
                self.applied = d.delivery_seq;
                if (self.observer) |o| o.changed(o.ctx, .{ .key = d.entity, .kind = .upsert, .bytes = copy });
            },
            schema.DELTA_REMOVE, schema.DELTA_VIEW_WITHDRAW => {
                if (d.record_bytes.len != 0 or d.removal_reason == 0) return self.fail(schema.ERROR_MALFORMED);
                self.applied = d.delivery_seq;
                const removed = d.delta_kind == schema.DELTA_REMOVE;
                const kv = self.installed.fetchRemove(d.entity);
                if (kv) |held| {
                    self.installed_bytes -= held.value.bytes.len;
                    self.alloc.free(held.value.bytes);
                }
                if (self.observer) |o| {
                    if (removed)
                        o.changed(o.ctx, .{ .key = d.entity, .kind = .remove, .revision = d.origin_revision })
                    else if (kv != null)
                        o.changed(o.ctx, .{ .key = d.entity, .kind = .withdraw });
                }
            },
            else => return self.fail(schema.ERROR_UNSUPPORTED),
        }
        return .{ .applied = d.delivery_seq };
    }

    /// Abandons the generation for `reason`.
    pub fn fail(self: *Stage, reason: u16) Action {
        self.abandon(self.generation);
        return .{ .resync = reason };
    }
};

/// The view Key of a wire EntityKey, if its kind is known.
pub fn keyOf(e: schema.EntityKey.View) ?Key {
    const kind = std.enums.fromInt(record.RecordKind, e.record_kind) orelse return null;
    return .{ .participant_guid = e.participant_guid, .incarnation = e.incarnation_id, .kind = kind, .entity_guid = e.entity_guid };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const origin = @import("../discovery/origin.zig");

const incarnation: [16]u8 = @splat(0x2e);
const owner: [16]u8 = .{ 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 0, 0, 1, 0xc1 };

fn guidOf(n: u8, kind: u8) [16]u8 {
    var g = owner;
    g[14] = n;
    g[15] = kind;
    return g;
}

const Made = struct {
    list: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Made) void {
        for (self.list.items) |m| testing.allocator.free(m);
        self.list.deinit(testing.allocator);
    }

    fn make(self: *Made, kind: record.RecordKind, guid: [16]u8, revision: u64, tag: u8) ![]u8 {
        var buf: [64]u8 = undefined;
        buf[0..4].* = .{ 0, 0x03, 0, 0 };
        std.mem.writeInt(u16, buf[4..6], if (kind == .participant) 0x0050 else 0x005a, .little);
        std.mem.writeInt(u16, buf[6..8], 16, .little);
        buf[8..24].* = guid;
        buf[24..52].* = (origin.Version{ .incarnation = incarnation, .revision = revision }).encode(.little);
        buf[52..60].* = .{ 0x20, 0x80, 4, 0, tag, 0, 0, 0 };
        buf[60..64].* = .{ 1, 0, 0, 0 };
        const bytes = try record.encode(testing.allocator, .{
            .key = .{ .participant_guid = owner, .incarnation = incarnation, .kind = kind, .entity_guid = guid },
            .revision = revision,
            .change = .upsert,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = &record.metadata_full_data,
            .payload = &buf,
        });
        try self.list.append(testing.allocator, bytes);
        return bytes;
    }
};

fn keyOfRecord(bytes: []const u8) Key {
    return (record.decode(bytes) catch unreachable).key;
}

/// Logs what the observer hears.
const Log = struct {
    seen: std.ArrayList(struct { Key, Change.Kind }) = .empty,
    fn changed(ctx: *anyopaque, change: Change) void {
        const self: *Log = @ptrCast(@alignCast(ctx));
        self.seen.append(testing.allocator, .{ change.key, change.kind }) catch unreachable;
    }
    fn deinit(self: *Log) void {
        self.seen.deinit(testing.allocator);
    }
};

const roomy: Limits = .{ .max_records = 8, .max_view_bytes = 1 << 16 };

fn sendSnapshot(stage: *Stage, generation: u64, cut: u64, items: []const []const u8) Action {
    var total: u64 = 0;
    for (items) |it| total += it.len;
    var a = stage.onBegin(.{ .view_generation = generation, .store_cut = cut, .record_count = items.len, .total_record_bytes = total });
    if (a != .none) return a;
    for (items, 0..) |it, i| {
        a = stage.onRecord(generation, cut, i, it);
        if (a != .none) return a;
    }
    return stage.onEnd(.{ .view_generation = generation, .store_cut = cut, .record_count = items.len, .ready_through_delivery_seq = 0 });
}

fn upsert(generation: u64, seq: u64, bytes: []const u8) Stage.Delta {
    const r = record.decode(bytes) catch unreachable;
    return .{ .view_generation = generation, .delivery_seq = seq, .delta_kind = schema.DELTA_UPSERT, .entity = r.key, .origin_revision = r.revision, .record_bytes = bytes, .removal_reason = 0 };
}

fn removal(generation: u64, seq: u64, key: Key, kind: u16) Stage.Delta {
    return .{ .view_generation = generation, .delivery_seq = seq, .delta_kind = kind, .entity = key, .origin_revision = 9, .record_bytes = &.{}, .removal_reason = schema.REASON_ORIGIN_REMOVE };
}

test "a snapshot installs whole, then deltas apply in sequence; the observer hears each change once" {
    var made: Made = .{};
    defer made.deinit();
    var stage = Stage.init(testing.allocator, roomy);
    defer stage.deinit();
    var log: Log = .{};
    defer log.deinit();
    stage.observer = .{ .ctx = &log, .changed = Log.changed };
    const p = try made.make(.participant, owner, 1, 0);
    const w = try made.make(.writer, guidOf(1, 2), 2, 0);
    try testing.expectEqual(@as(u64, 1), stage.request());
    // Nothing installs before END.
    try testing.expectEqual(Action.none, stage.onBegin(.{ .view_generation = 1, .store_cut = 5, .record_count = 2, .total_record_bytes = p.len + w.len }));
    try testing.expectEqual(Action.none, stage.onRecord(1, 5, 1, w));
    try testing.expectEqual(Action.none, stage.onRecord(1, 5, 0, p));
    try testing.expectEqual(@as(usize, 0), log.seen.items.len);
    try testing.expectEqual(Action{ .applied = 0 }, stage.onEnd(.{ .view_generation = 1, .store_cut = 5, .record_count = 2, .ready_through_delivery_seq = 0 }));
    try testing.expectEqual(@as(usize, 2), log.seen.items.len);
    // The participant before its endpoints.
    try testing.expectEqual(record.RecordKind.participant, log.seen.items[0][0].kind);
    try testing.expectEqual(@as(usize, 2), stage.installed.count());

    // Another generation's delta, or a duplicate, changes nothing.
    const w3 = try made.make(.writer, guidOf(1, 2), 3, 1);
    try testing.expectEqual(Action.none, stage.onDelta(upsert(2, 1, w3)));
    try testing.expectEqual(Action{ .applied = 1 }, stage.onDelta(upsert(1, 1, w3)));
    try testing.expectEqual(Action.none, stage.onDelta(upsert(1, 1, w3)));
    try testing.expectEqualSlices(u8, w3, stage.installed.get(keyOfRecord(w)).?.bytes);
    try testing.expectEqual(Action{ .applied = 2 }, stage.onDelta(removal(1, 2, keyOfRecord(w), schema.DELTA_REMOVE)));
    // A withdrawal of what the view lacks still advances it, silently.
    try testing.expectEqual(Action{ .applied = 3 }, stage.onDelta(removal(1, 3, keyOfRecord(w), schema.DELTA_VIEW_WITHDRAW)));
    try testing.expectEqual(@as(usize, 1), stage.installed.count());
    try testing.expectEqual(@as(usize, 4), log.seen.items.len);
    try testing.expectEqual(.remove, log.seen.items[3][1]);
}

test "a replacement snapshot tells only what differs from the installed view" {
    var made: Made = .{};
    defer made.deinit();
    var stage = Stage.init(testing.allocator, roomy);
    defer stage.deinit();
    var log: Log = .{};
    defer log.deinit();
    stage.observer = .{ .ctx = &log, .changed = Log.changed };
    const p = try made.make(.participant, owner, 1, 0);
    const w = try made.make(.writer, guidOf(1, 2), 2, 0);
    const r = try made.make(.reader, guidOf(2, 7), 3, 0);
    _ = stage.request();
    _ = sendSnapshot(&stage, 1, 5, &.{ p, w, r });
    log.seen.clearRetainingCapacity();
    // The participant as it was, the writer gone, the reader newer.
    const r4 = try made.make(.reader, guidOf(2, 7), 4, 1);
    _ = stage.request();
    try testing.expectEqual(Action{ .applied = 0 }, sendSnapshot(&stage, 2, 9, &.{ p, r4 }));
    try testing.expectEqual(@as(usize, 2), log.seen.items.len);
    for (log.seen.items) |s| {
        if (s[1] == .withdraw) try testing.expect(s[0].eql(keyOfRecord(w))) else try testing.expect(s[0].eql(keyOfRecord(r4)));
    }
    try testing.expectEqual(@as(u64, 9), stage.cut);
}

test "a broken snapshot or delta abandons the generation, keeping what was installed" {
    var made: Made = .{};
    defer made.deinit();
    const p = try made.make(.participant, owner, 1, 0);
    const w = try made.make(.writer, guidOf(1, 2), 2, 0);
    // Out of order, short of its records, past the limits, or a record at
    // another cut: each abandoned.
    {
        var stage = Stage.init(testing.allocator, roomy);
        defer stage.deinit();
        _ = stage.request();
        try testing.expectEqual(Action{ .resync = schema.ERROR_MALFORMED }, sendSnapshot(&stage, 1, 5, &.{ w, p }));
        try testing.expect(!stage.live and stage.staging == null);
        _ = stage.request();
        _ = stage.onBegin(.{ .view_generation = 2, .store_cut = 5, .record_count = 2, .total_record_bytes = p.len + w.len });
        _ = stage.onRecord(2, 5, 0, p);
        try testing.expectEqual(Action{ .resync = schema.ERROR_MALFORMED }, stage.onEnd(.{ .view_generation = 2, .store_cut = 5, .record_count = 2, .ready_through_delivery_seq = 0 }));
        _ = stage.request();
        _ = stage.onBegin(.{ .view_generation = 3, .store_cut = 5, .record_count = 1, .total_record_bytes = p.len });
        try testing.expectEqual(Action{ .resync = schema.ERROR_MALFORMED }, stage.onRecord(3, 6, 0, p));
        var tight = Stage.init(testing.allocator, .{ .max_records = 1, .max_view_bytes = 1 << 16 });
        defer tight.deinit();
        _ = tight.request();
        try testing.expectEqual(Action{ .resync = schema.ERROR_LIMIT }, sendSnapshot(&tight, 1, 5, &.{ p, w }));
    }
    // Installed, then a gap or a stale revision: abandoned, the view kept.
    var stage = Stage.init(testing.allocator, roomy);
    defer stage.deinit();
    _ = stage.request();
    _ = sendSnapshot(&stage, 1, 5, &.{ p, w });
    try testing.expectEqual(Action{ .resync = schema.ERROR_MALFORMED }, stage.onDelta(upsert(1, 2, try made.make(.writer, guidOf(1, 2), 3, 0))));
    try testing.expect(!stage.live);
    try testing.expectEqual(@as(usize, 2), stage.installed.count());
    // Abandoned, the generation's later frames are ignored.
    try testing.expectEqual(Action.none, stage.onDelta(upsert(1, 1, try made.make(.writer, guidOf(1, 2), 3, 0))));
    _ = stage.request();
    _ = sendSnapshot(&stage, 2, 6, &.{ p, w });
    try testing.expectEqual(Action{ .resync = schema.ERROR_MALFORMED }, stage.onDelta(upsert(2, 1, try made.make(.writer, guidOf(1, 2), 2, 5))));
    // Growing past the limits: LIMIT.
    var tight = Stage.init(testing.allocator, .{ .max_records = 2, .max_view_bytes = 1 << 16 });
    defer tight.deinit();
    _ = tight.request();
    _ = sendSnapshot(&tight, 1, 5, &.{ p, w });
    try testing.expectEqual(Action{ .resync = schema.ERROR_LIMIT }, tight.onDelta(upsert(1, 1, try made.make(.reader, guidOf(2, 7), 3, 0))));
}

test "a generation abandoned before its snapshot arrives does not install it" {
    var made: Made = .{};
    defer made.deinit();
    const p = try made.make(.participant, owner, 1, 0);
    var stage = Stage.init(testing.allocator, roomy);
    defer stage.deinit();
    _ = stage.request();
    // The broker's RESYNC_REQUIRED overtakes the snapshot still queued.
    stage.abandon(1);
    try testing.expectEqual(Action.none, sendSnapshot(&stage, 1, 5, &.{p}));
    try testing.expect(!stage.live);
    try testing.expectEqual(@as(usize, 0), stage.installed.count());
    // The newer generation's installs.
    _ = stage.request();
    try testing.expectEqual(Action{ .applied = 0 }, sendSnapshot(&stage, 2, 6, &.{p}));
    // A record past the client's own limit abandons the generation.
    var tight = Stage.init(testing.allocator, .{ .max_records = 8, .max_view_bytes = 1 << 16, .max_record_bytes = p.len - 1 });
    defer tight.deinit();
    _ = tight.request();
    try testing.expectEqual(Action{ .resync = schema.ERROR_LIMIT }, sendSnapshot(&tight, 1, 5, &.{p}));
}
