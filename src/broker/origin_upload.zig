//! The broker client's origin side (docs/design/broker/protocol.md
//! "Origin inventory barrier and future pipelining", "Local buffering,
//! visibility and failure"): it uploads an inventory cut as ORIGIN_BEGIN,
//! the ORIGIN_RECORDs and ORIGIN_END on ordered STATE, and holds every
//! later local change until the matching inventory COMMIT opens the gate
//! for MUTATEs.
//!
//! Changes held meanwhile are coalesced by entity: the newest revision
//! wins, and an endpoint created and removed entirely after the cut is not
//! sent at all. A REJECT, or more held changes than the bound, fails the
//! upload: the owner recovers with a fresh cut (`begin` again). A
//! replacement inventory waits until every MUTATE sent has its result.
//!
//! Each call returns the frames to send, in order, on STATE; the caller
//! frees them. Not thread-safe: the owner serializes calls.

const std = @import("std");
const wire = @import("wire.zig");
const record = @import("origin_record.zig");
const inventory = @import("inventory.zig");

const schema = wire.schema;
const Key = record.Key;

pub const Frames = std.ArrayList([]u8);

pub fn freeFrames(alloc: std.mem.Allocator, frames: *Frames) void {
    for (frames.items) |f| alloc.free(f);
    frames.deinit(alloc);
}

/// A local change after the cut: an encoded OriginRecord of the
/// participant's.
pub const Change = struct {
    key: Key,
    revision: u64,
    change: record.ChangeKind,
    bytes: []const u8,
};

pub const State = enum {
    /// No inventory sent yet.
    idle,
    /// An inventory sent, its COMMIT awaited: changes are held.
    uploading,
    /// The inventory committed: changes go as MUTATEs.
    committed,
    /// Rejected, or past the bound of held changes: a fresh cut is needed.
    failed,
};

pub const Upload = struct {
    alloc: std.mem.Allocator,
    /// The most changes held while the gate is closed, or while
    /// `max_outstanding` MUTATEs await their results.
    max_held: usize,
    /// The most MUTATEs sent at once whose results are awaited.
    max_outstanding: usize,
    /// Request IDs: this prefix, then a counter.
    request_prefix: [8]u8,
    next_request: u64 = 1,
    generation: u64 = 0,
    state: State = .idle,
    /// The current inventory's ORIGIN_END, which its COMMIT answers.
    end_request: schema.Id128 = @splat(0),
    /// The revision the broker has, or will have, of each entity: the
    /// current cut's, then each MUTATE's. A removal sent drops the entity.
    /// Once the upload fails, the local changes since, unsent.
    in_cut: std.AutoHashMapUnmanaged(Key, u64) = .empty,
    /// Changes held, by entity, in the order made, each owned.
    held: std.AutoArrayHashMapUnmanaged(Key, Held) = .empty,
    /// MUTATEs sent whose result is awaited.
    outstanding: std.AutoHashMapUnmanaged(schema.Id128, Sent) = .empty,
    /// The records the broker refused, until an inventory commits: the
    /// whole inventory's, or a MUTATE's.
    rejected: std.AutoHashMapUnmanaged(Key, void) = .empty,
    /// Refused records `rejected` had no room for: counted apart, perhaps
    /// a record twice, rather than not at all.
    rejected_unrecorded: u64 = 0,
    /// The session was lost: the broker has none of the records, all
    /// pending until a fresh cut. Once the upload fails, `in_cut` follows
    /// the local changes.
    lost: bool = false,

    const Held = struct { revision: u64, change: record.ChangeKind, bytes: []u8 };
    const Sent = struct { key: Key, revision: u64 };

    pub fn init(alloc: std.mem.Allocator, request_prefix: [8]u8, max_held: usize, max_outstanding: usize) Upload {
        std.debug.assert(max_outstanding > 0);
        return .{ .alloc = alloc, .request_prefix = request_prefix, .max_held = max_held, .max_outstanding = max_outstanding };
    }

    pub fn deinit(self: *Upload) void {
        self.dropHeld();
        self.held.deinit(self.alloc);
        self.in_cut.deinit(self.alloc);
        self.outstanding.deinit(self.alloc);
        self.rejected.deinit(self.alloc);
    }

    fn dropHeld(self: *Upload) void {
        for (self.held.values()) |h| self.alloc.free(h.bytes);
        self.held.clearRetainingCapacity();
    }

    fn request(self: *Upload) schema.Id128 {
        var id: schema.Id128 = undefined;
        id[0..8].* = self.request_prefix;
        std.mem.writeInt(u64, id[8..16], self.next_request, .big);
        self.next_request += 1;
        return id;
    }

    /// Sends `cut` as the next inventory. It was taken after every change
    /// given so far, so covers those held, which are dropped; a removal
    /// held would be of an entity it no longer has. Refused while a MUTATE
    /// awaits its result: a replacement cut must not overlap an unresolved
    /// one.
    pub fn begin(self: *Upload, cut: *const inventory.Cut, out: *Frames) error{ OutOfMemory, FrameTooLarge, Busy }!void {
        if (self.outstanding.count() != 0) return error.Busy;
        var in_cut: std.AutoHashMapUnmanaged(Key, u64) = .empty;
        errdefer in_cut.deinit(self.alloc);
        try in_cut.ensureTotalCapacity(self.alloc, @intCast(cut.items.len));
        for (cut.items) |it| in_cut.putAssumeCapacity(it.key, it.revision);

        const generation = self.generation + 1;
        const start = out.items.len;
        errdefer {
            for (out.items[start..]) |f| self.alloc.free(f);
            out.shrinkRetainingCapacity(start);
        }
        try out.ensureUnusedCapacity(self.alloc, cut.items.len + 2);
        var begin_body: [32]u8 = undefined;
        std.mem.writeInt(u64, begin_body[0..8], generation, .little);
        std.mem.writeInt(u64, begin_body[8..16], generation, .little); // local cut
        std.mem.writeInt(u64, begin_body[16..24], cut.items.len, .little);
        std.mem.writeInt(u64, begin_body[24..32], cut.total_bytes, .little);
        out.appendAssumeCapacity(try wire.allocEnvelope(self.alloc, .origin_begin, self.request(), &.{&begin_body}));
        for (cut.items, 0..) |it, i| {
            var head: [20]u8 = undefined;
            std.mem.writeInt(u64, head[0..8], generation, .little);
            std.mem.writeInt(u64, head[8..16], i, .little);
            std.mem.writeInt(u32, head[16..20], @intCast(it.bytes.len), .little);
            out.appendAssumeCapacity(try wire.allocEnvelope(self.alloc, .origin_record, self.request(), &.{ &head, it.bytes }));
        }
        var end_body: [16]u8 = undefined;
        std.mem.writeInt(u64, end_body[0..8], generation, .little);
        std.mem.writeInt(u64, end_body[8..16], cut.items.len, .little);
        const end_request = self.request();
        out.appendAssumeCapacity(try wire.allocEnvelope(self.alloc, .origin_end, end_request, &.{&end_body}));

        // Committed to this cut from here.
        self.in_cut.deinit(self.alloc);
        self.in_cut = in_cut;
        self.lost = false;
        self.generation = generation;
        self.end_request = end_request;
        self.state = .uploading;
        self.dropHeld();
    }

    /// A local change, committed after those given before: sent as a
    /// MUTATE once the gate is open, and while fewer than `max_outstanding`
    /// await their results; held until then. Past the bound of held
    /// changes, the upload fails (`error.Overflow`) and drops them: a fresh
    /// cut covers them.
    pub fn change(self: *Upload, c: Change, out: *Frames) error{ OutOfMemory, FrameTooLarge, Overflow }!void {
        if (self.state == .failed) {
            // Not sent: the next cut covers it. Tracked, best effort, for
            // the count should the session be lost before then.
            if (self.in_cut.get(c.key)) |rev| if (c.revision <= rev) return;
            switch (c.change) {
                .upsert => self.in_cut.put(self.alloc, c.key, c.revision) catch {},
                .remove => _ = self.in_cut.remove(c.key),
            }
            return;
        }
        if (self.held.getPtr(c.key)) |h| {
            if (c.revision <= h.revision) return;
            // Created after the cut and removed before the gate opened:
            // never advertised, nothing to send.
            if (c.change == .remove and !self.in_cut.contains(c.key)) {
                self.alloc.free(h.bytes);
                _ = self.held.swapRemove(c.key);
                return;
            }
            const copy = try self.alloc.dupe(u8, c.bytes);
            self.alloc.free(h.bytes);
            h.* = .{ .revision = c.revision, .change = c.change, .bytes = copy };
            return;
        }
        // What the broker has already, or a removal of what it never had.
        if (self.in_cut.get(c.key)) |rev| if (c.revision <= rev) return;
        if (c.change == .remove and !self.in_cut.contains(c.key)) return;
        if (self.state == .committed and self.held.count() == 0 and self.outstanding.count() < self.max_outstanding)
            return self.mutate(c.key, c.revision, c.change, c.bytes, out);
        if (self.held.count() >= self.max_held) {
            self.fail();
            return error.Overflow;
        }
        const copy = try self.alloc.dupe(u8, c.bytes);
        errdefer self.alloc.free(copy);
        try self.held.put(self.alloc, c.key, .{ .revision = c.revision, .change = c.change, .bytes = copy });
    }

    fn mutate(self: *Upload, key: Key, revision: u64, change_kind: record.ChangeKind, bytes: []const u8, out: *Frames) error{ OutOfMemory, FrameTooLarge }!void {
        try out.ensureUnusedCapacity(self.alloc, 1);
        try self.outstanding.ensureUnusedCapacity(self.alloc, 1);
        try self.in_cut.ensureUnusedCapacity(self.alloc, 1);
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(bytes.len), .little);
        const id = self.request();
        out.appendAssumeCapacity(try wire.allocEnvelope(self.alloc, .mutate, id, &.{ &len, bytes }));
        self.outstanding.putAssumeCapacityNoClobber(id, .{ .key = key, .revision = revision });
        switch (change_kind) {
            .upsert => self.in_cut.putAssumeCapacity(key, revision),
            .remove => _ = self.in_cut.remove(key),
        }
    }

    /// Sends what is held, oldest first, while there is room.
    fn release(self: *Upload, out: *Frames) error{ OutOfMemory, FrameTooLarge }!void {
        while (self.held.count() != 0 and self.outstanding.count() < self.max_outstanding) {
            const k = self.held.keys()[0];
            const h = self.held.values()[0];
            try self.mutate(k, h.revision, h.change, h.bytes, out);
            self.alloc.free(h.bytes);
            self.held.orderedRemoveAt(0);
        }
    }

    /// Stops: nothing more is sent until a fresh cut. MUTATEs outstanding
    /// still resolve.
    pub fn fail(self: *Upload) void {
        self.state = .failed;
        self.dropHeld();
    }

    /// What was sent may never have reached the broker: no result is
    /// awaited, and nothing more is sent until a fresh cut.
    pub fn abandon(self: *Upload) void {
        self.fail();
        self.outstanding.clearRetainingCapacity();
    }

    /// The session is lost, and the broker's copy with it: as `abandon`,
    /// and every local record is pending until a fresh cut commits.
    pub fn lose(self: *Upload) void {
        // What the broker was sent or held: the local records, as far as
        // the upload knows them.
        for (self.held.keys(), self.held.values()) |k, h| switch (h.change) {
            .upsert => self.in_cut.put(self.alloc, k, h.revision) catch {},
            .remove => _ = self.in_cut.remove(k),
        };
        self.abandon();
        self.lost = true;
    }

    /// A COMMIT. The current inventory's opens the gate and sends what was
    /// held; a mutation's resolves it. Another is stale, and ignored.
    pub fn onCommit(self: *Upload, reply: schema.CommitReply, out: *Frames) error{ OutOfMemory, FrameTooLarge }!void {
        switch (reply.commit_kind) {
            schema.COMMIT_INVENTORY => {
                if (self.state != .uploading or reply.inventory_generation != self.generation or
                    !std.mem.eql(u8, &reply.related_request, &self.end_request)) return;
                self.state = .committed;
                self.rejected.clearRetainingCapacity();
                self.rejected_unrecorded = 0;
                try self.release(out);
            },
            schema.COMMIT_MUTATION => {
                const sent = self.outstanding.get(reply.related_request) orelse return;
                if (sent.revision != reply.origin_revision) return;
                _ = self.outstanding.remove(reply.related_request);
                if (self.state == .committed) try self.release(out);
            },
            else => {},
        }
    }

    /// A REJECT of the current inventory or an outstanding MUTATE fails the
    /// upload. Another is stale, and ignored.
    pub fn onReject(self: *Upload, related_request: schema.Id128, inventory_generation: u64) void {
        if (self.outstanding.fetchRemove(related_request)) |kv| {
            self.reject(kv.value.key);
            return self.fail();
        }
        if (self.state == .uploading and inventory_generation == self.generation) {
            var keys = self.in_cut.keyIterator();
            while (keys.next()) |k| self.reject(k.*);
            self.fail();
        }
    }

    fn reject(self: *Upload, key: Key) void {
        self.rejected.put(self.alloc, key, {}) catch {
            self.rejected_unrecorded +|= 1;
        };
    }

    /// The distinct records the broker refused, until an inventory commits.
    pub fn rejectedRecords(self: *const Upload) u64 {
        return self.rejected.count() +| self.rejected_unrecorded;
    }

    /// The distinct records with broker work outstanding: the inventory
    /// awaiting its COMMIT, MUTATEs awaiting theirs, changes held, and what
    /// the broker refused, each record counted once.
    pub fn pendingRecords(self: *const Upload) u64 {
        var n: u64 = self.rejectedRecords();
        if (self.state == .uploading or self.lost) {
            var keys = self.in_cut.keyIterator();
            while (keys.next()) |k| {
                if (!self.rejected.contains(k.*)) n += 1;
            }
        }
        for (self.held.keys()) |k| {
            if (!self.counted(k)) n += 1;
        }
        var sent = self.outstanding.valueIterator();
        while (sent.next()) |s| {
            // Once for each entity, however many MUTATEs it has.
            var first = true;
            var others = self.outstanding.valueIterator();
            while (others.next()) |o| {
                if (o == s) break;
                if (std.meta.eql(o.key, s.key)) first = false;
            }
            if (first and !self.held.contains(s.key) and !self.counted(s.key)) n += 1;
        }
        return n;
    }

    /// Whether `key` is counted already as refused or in the inventory
    /// awaiting its COMMIT.
    fn counted(self: *const Upload, key: Key) bool {
        return self.rejected.contains(key) or ((self.state == .uploading or self.lost) and self.in_cut.contains(key));
    }

    /// Whether no MUTATE awaits its result, and the gate is open.
    pub fn settled(self: *const Upload) bool {
        return self.state == .committed and self.outstanding.count() == 0;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const origin = @import("../discovery/origin.zig");
const PidTable = @import("../rtps/pid.zig").PidTable;
const origin_store = @import("origin_store.zig");

const participant_guid: [16]u8 = .{ 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 0, 0, 1, 0xc1 };
const incarnation: [16]u8 = @splat(0x1d);

fn endpointGuid(n: u8, kind: u8) [16]u8 {
    var g = participant_guid;
    g[14] = n;
    g[15] = kind;
    return g;
}

/// Records the tests make, freed together.
const Made = struct {
    list: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Made) void {
        for (self.list.items) |r| testing.allocator.free(r);
        self.list.deinit(testing.allocator);
    }

    fn change(self: *Made, kind: record.RecordKind, guid: [16]u8, revision: u64, kind_of_change: record.ChangeKind) !Change {
        var buf: [64]u8 = undefined;
        buf[0..4].* = .{ 0, 0x03, 0, 0 };
        std.mem.writeInt(u16, buf[4..6], if (kind == .participant) PidTable.PARTICIPANT_GUID else PidTable.ENDPOINT_GUID, .little);
        std.mem.writeInt(u16, buf[6..8], 16, .little);
        buf[8..24].* = guid;
        buf[24..52].* = (origin.Version{ .incarnation = incarnation, .revision = revision }).encode(.little);
        // Domain 0, as the test broker admitted.
        buf[52..60].* = .{ 0x0f, 0, 4, 0, 0, 0, 0, 0 };
        buf[60..64].* = .{ 1, 0, 0, 0 };
        const key: Key = .{ .participant_guid = participant_guid, .incarnation = incarnation, .kind = kind, .entity_guid = guid };
        const bytes = try record.encode(testing.allocator, .{
            .key = key,
            .revision = revision,
            .change = kind_of_change,
            .encoding = .pl_cdr_le,
            .protocol_version = .{ 2, 5 },
            .vendor_id = .{ 1, 0x1b },
            .metadata = if (kind_of_change == .upsert) &record.metadata_full_data else &record.metadata_empty,
            .payload = if (kind_of_change == .upsert) buf[0..64] else &.{},
        });
        try self.list.append(testing.allocator, bytes);
        return .{ .key = key, .revision = revision, .change = kind_of_change, .bytes = bytes };
    }

    /// A cut of `changes`, upserts in inventory order.
    fn cut(self: *Made, changes: []const Change) !inventory.Cut {
        _ = self;
        const items = try testing.allocator.alloc(inventory.Item, changes.len);
        var total: u64 = 0;
        for (changes, items) |c, *it| {
            it.* = .{ .key = c.key, .revision = c.revision, .bytes = try testing.allocator.dupe(u8, c.bytes) };
            total += c.bytes.len;
        }
        return .{ .items = items, .total_bytes = total };
    }
};

/// A broker that applies what the client sends, as the driver will.
const Broker = struct {
    store: origin_store.Store,
    session: origin_store.Session,

    fn init() Broker {
        return .{
            .store = .init(testing.allocator),
            .session = .init(testing.allocator, .{ .participant_guid = participant_guid, .incarnation = incarnation }, .{ .domain_id = 0, .domain_tag = "" }, .{ .max_records = 16, .max_record_bytes = 1024, .max_inventory_bytes = 16384 }),
        };
    }

    fn deinit(self: *Broker) void {
        self.session.deinit();
        self.store.deinit();
    }

    /// Feeds `frames` to the broker; returns its replies, as the client
    /// would decode them.
    fn deliver(self: *Broker, frames: []const []u8, replies: *std.ArrayList(origin_store.Result)) !void {
        for (frames) |bytes| {
            const frame = try wire.preflight(bytes, 1 << 21);
            const env = try wire.decodeEnvelope(frame);
            const result: origin_store.Result = switch (frame.operation) {
                .origin_begin => blk: {
                    var v: schema.InventoryBegin.View = .{};
                    try env.decodeBody(schema.InventoryBegin, &v, testing.allocator);
                    break :blk self.session.onBegin(env.request_id, .{ .inventory_generation = v.inventory_generation, .local_cut = v.local_cut, .record_count = v.record_count, .total_record_bytes = v.total_record_bytes });
                },
                .origin_record => blk: {
                    var v: schema.InventoryRecord.View = .{};
                    try env.decodeBody(schema.InventoryRecord, &v, testing.allocator);
                    break :blk self.session.onRecord(env.request_id, v.inventory_generation, v.item.item_index, v.item.record_bytes.bytes);
                },
                .origin_end => blk: {
                    var v: schema.InventoryEnd.View = .{};
                    try env.decodeBody(schema.InventoryEnd, &v, testing.allocator);
                    break :blk self.session.onEnd(&self.store, env.request_id, .{ .inventory_generation = v.inventory_generation, .record_count = v.record_count });
                },
                .mutate => blk: {
                    var v: schema.Mutation.View = .{};
                    try env.decodeBody(schema.Mutation, &v, testing.allocator);
                    break :blk self.session.onMutate(&self.store, env.request_id, v.record_bytes.bytes);
                },
                else => return error.UnexpectedOperation,
            };
            if (result != .none) try replies.append(testing.allocator, result);
        }
    }
};

fn commitReply(c: origin_store.Commit) schema.CommitReply {
    return .{
        .related_request = c.related_request,
        .commit_kind = if (c.kind == .inventory) schema.COMMIT_INVENTORY else schema.COMMIT_MUTATION,
        .store_cut = c.store_cut,
        .inventory_generation = c.inventory_generation,
        .entity = if (c.entity) |k| .{ .participant_guid = k.participant_guid, .incarnation_id = k.incarnation, .record_kind = @backingInt(k.kind), .entity_guid = k.entity_guid } else .{},
        .origin_revision = c.revision,
    };
}

test "an inventory upload commits at the broker, and only its COMMIT releases the changes held meanwhile" {
    var made: Made = .{};
    defer made.deinit();
    var broker = Broker.init();
    defer broker.deinit();
    var up = Upload.init(testing.allocator, @splat(0xab), 8, 4);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);
    var replies: std.ArrayList(origin_store.Result) = .empty;
    defer replies.deinit(testing.allocator);

    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const w2 = try made.change(.writer, endpointGuid(1, 2), 2, .upsert);
    const cut = try made.cut(&.{ p, w2 });
    defer cut.deinit(testing.allocator);
    try up.begin(&cut, &frames);
    try testing.expectEqual(@as(usize, 4), frames.items.len);
    try testing.expectEqual(State.uploading, up.state);

    // Changes after the cut are held, not sent.
    const w5 = try made.change(.writer, endpointGuid(1, 2), 5, .upsert);
    const r6 = try made.change(.reader, endpointGuid(2, 7), 6, .upsert);
    const before = frames.items.len;
    try up.change(w5, &frames);
    try up.change(r6, &frames);
    try testing.expectEqual(before, frames.items.len);

    try broker.deliver(frames.items, &replies);
    try testing.expectEqual(@as(usize, 1), replies.items.len);
    const inv = replies.items[0].commit;
    try testing.expectEqual(@as(u64, 1), inv.inventory_generation);
    freeFrames(testing.allocator, &frames);
    frames = .empty;
    replies.clearRetainingCapacity();

    // A COMMIT of something else does not open the gate.
    var stale = commitReply(inv);
    stale.related_request[15] +%= 1;
    try up.onCommit(stale, &frames);
    stale = commitReply(inv);
    stale.inventory_generation = 2;
    try up.onCommit(stale, &frames);
    try testing.expectEqual(State.uploading, up.state);
    try testing.expectEqual(@as(usize, 0), frames.items.len);

    try up.onCommit(commitReply(inv), &frames);
    try testing.expectEqual(State.committed, up.state);
    try testing.expectEqual(@as(usize, 2), frames.items.len);
    try testing.expect(!up.settled());
    try broker.deliver(frames.items, &replies);
    try testing.expectEqual(@as(usize, 2), replies.items.len);
    for (replies.items) |r| try up.onCommit(commitReply(r.commit), &frames);
    try testing.expect(up.settled());
    try testing.expectEqualSlices(u8, w5.bytes, broker.store.get(w5.key).?);
    try testing.expectEqualSlices(u8, r6.bytes, broker.store.get(r6.key).?);
    freeFrames(testing.allocator, &frames);
    frames = .empty;
    replies.clearRetainingCapacity();

    // With the gate open, a change goes at once.
    const r7 = try made.change(.reader, endpointGuid(2, 7), 7, .remove);
    try up.change(r7, &frames);
    try testing.expectEqual(@as(usize, 1), frames.items.len);
    try broker.deliver(frames.items, &replies);
    try up.onCommit(commitReply(replies.items[0].commit), &frames);
    try testing.expect(up.settled());
    try testing.expectEqualSlices(u8, r7.bytes, broker.store.get(r7.key).?);
}

test "held changes coalesce: the newest revision wins, and an endpoint born and gone after the cut is never sent; a fresh cut covers all held" {
    var made: Made = .{};
    defer made.deinit();
    var up = Upload.init(testing.allocator, @splat(1), 8, 4);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);

    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const w2 = try made.change(.writer, endpointGuid(1, 2), 2, .upsert);
    const cut = try made.cut(&.{ p, w2 });
    defer cut.deinit(testing.allocator);
    // Before any cut, changes are held too; the cut, taken after them,
    // covers them, even an entity it no longer has.
    try up.change(try made.change(.writer, endpointGuid(9, 2), 1, .upsert), &frames);
    try testing.expectEqual(@as(usize, 1), up.held.count());
    try up.begin(&cut, &frames);
    try testing.expectEqual(@as(usize, 0), up.held.count());

    // Covered by the cut, or older than what is held: nothing.
    try up.change(w2, &frames);
    try up.change(try made.change(.writer, endpointGuid(1, 2), 1, .upsert), &frames);
    try up.change(try made.change(.writer, endpointGuid(1, 2), 4, .upsert), &frames);
    try up.change(try made.change(.writer, endpointGuid(1, 2), 3, .upsert), &frames);
    try testing.expectEqual(@as(u64, 4), up.held.get(w2.key).?.revision);
    // Its removal replaces it: it was in the cut.
    try up.change(try made.change(.writer, endpointGuid(1, 2), 5, .remove), &frames);
    try testing.expectEqual(record.ChangeKind.remove, up.held.get(w2.key).?.change);

    // Born after the cut, then gone: nothing held. Gone without being held:
    // nothing either.
    const r3 = try made.change(.reader, endpointGuid(3, 7), 6, .upsert);
    try up.change(r3, &frames);
    try testing.expect(up.held.contains(r3.key));
    try up.change(try made.change(.reader, endpointGuid(3, 7), 7, .remove), &frames);
    try testing.expect(!up.held.contains(r3.key));
    try up.change(try made.change(.reader, endpointGuid(4, 7), 8, .remove), &frames);
    try testing.expectEqual(@as(usize, 1), up.held.count());

    const next = try made.cut(&.{p});
    defer next.deinit(testing.allocator);
    try up.begin(&next, &frames);
    try testing.expectEqual(@as(usize, 0), up.held.count());
}

test "past max_outstanding MUTATEs, changes wait for results; an abandoned upload awaits none" {
    var made: Made = .{};
    defer made.deinit();
    var broker = Broker.init();
    defer broker.deinit();
    var up = Upload.init(testing.allocator, @splat(5), 8, 2);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);
    var replies: std.ArrayList(origin_store.Result) = .empty;
    defer replies.deinit(testing.allocator);
    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const cut = try made.cut(&.{p});
    defer cut.deinit(testing.allocator);
    try up.begin(&cut, &frames);
    try broker.deliver(frames.items, &replies);
    try up.onCommit(commitReply(replies.items[0].commit), &frames);
    freeFrames(testing.allocator, &frames);
    frames = .empty;
    replies.clearRetainingCapacity();

    // Two go; the third, and the first's removal, wait.
    const w1 = try made.change(.writer, endpointGuid(1, 2), 2, .upsert);
    try up.change(w1, &frames);
    try up.change(try made.change(.writer, endpointGuid(2, 2), 3, .upsert), &frames);
    const w3 = try made.change(.writer, endpointGuid(3, 2), 4, .upsert);
    try up.change(w3, &frames);
    const gone = try made.change(.writer, endpointGuid(1, 2), 5, .remove);
    try up.change(gone, &frames);
    try testing.expectEqual(@as(usize, 2), frames.items.len);
    try testing.expectEqual(@as(usize, 2), up.held.count());
    // Each result lets the next go, in the order made.
    try broker.deliver(frames.items, &replies);
    try up.onCommit(commitReply(replies.items[0].commit), &frames);
    try testing.expectEqual(@as(usize, 3), frames.items.len);
    try up.onCommit(commitReply(replies.items[1].commit), &frames);
    try testing.expectEqual(@as(usize, 4), frames.items.len);
    try testing.expectEqual(@as(usize, 0), up.held.count());
    replies.clearRetainingCapacity();
    try broker.deliver(frames.items[2..], &replies);
    for (replies.items) |r| try up.onCommit(commitReply(r.commit), &frames);
    try testing.expect(up.settled());
    // The writer sent by MUTATE, then removed, is gone at the broker.
    try testing.expectEqualSlices(u8, gone.bytes, broker.store.get(gone.key).?);
    try testing.expectEqualSlices(u8, w3.bytes, broker.store.get(w3.key).?);

    // Abandoned with a MUTATE outstanding: a fresh cut need not wait.
    try up.change(try made.change(.writer, endpointGuid(4, 2), 6, .upsert), &frames);
    try testing.expectError(error.Busy, up.begin(&cut, &frames));
    up.abandon();
    try testing.expectEqual(State.failed, up.state);
    try up.begin(&cut, &frames);
}

test "a REJECT or too many held changes fails the upload; a replacement waits for outstanding MUTATEs" {
    var made: Made = .{};
    defer made.deinit();
    var up = Upload.init(testing.allocator, @splat(2), 2, 4);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);
    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const cut = try made.cut(&.{p});
    defer cut.deinit(testing.allocator);

    try up.begin(&cut, &frames);
    // A stale rejection changes nothing; the current one fails it.
    up.onReject(@splat(0), 7);
    try testing.expectEqual(State.uploading, up.state);
    up.onReject(@splat(0), 1);
    try testing.expectEqual(State.failed, up.state);
    // Failed, changes are dropped: the next cut covers them.
    try up.change(try made.change(.writer, endpointGuid(1, 2), 2, .upsert), &frames);
    try testing.expectEqual(@as(usize, 0), up.held.count());

    // Past the bound.
    try up.begin(&cut, &frames);
    try up.change(try made.change(.writer, endpointGuid(1, 2), 2, .upsert), &frames);
    try up.change(try made.change(.writer, endpointGuid(2, 2), 3, .upsert), &frames);
    try testing.expectError(error.Overflow, up.change(try made.change(.writer, endpointGuid(3, 2), 4, .upsert), &frames));
    try testing.expectEqual(State.failed, up.state);
    try testing.expectEqual(@as(usize, 0), up.held.count());

    // Committed, a MUTATE outstanding: no replacement until it resolves; its
    // REJECT fails the upload.
    try up.begin(&cut, &frames);
    try up.onCommit(.{ .related_request = up.end_request, .commit_kind = schema.COMMIT_INVENTORY, .inventory_generation = up.generation }, &frames);
    try testing.expectEqual(State.committed, up.state);
    const n = frames.items.len;
    try up.change(try made.change(.writer, endpointGuid(1, 2), 9, .upsert), &frames);
    try testing.expectEqual(n + 1, frames.items.len);
    try testing.expectError(error.Busy, up.begin(&cut, &frames));
    const env = try wire.decodeEnvelope(try wire.preflight(frames.items[n], 1 << 21));
    // A COMMIT of another revision does not resolve it.
    try up.onCommit(.{ .related_request = env.request_id, .commit_kind = schema.COMMIT_MUTATION, .origin_revision = 8 }, &frames);
    try testing.expect(!up.settled());
    up.onReject(env.request_id, 0);
    try testing.expectEqual(State.failed, up.state);
    try up.begin(&cut, &frames);
}

test "frames carry the generated layouts; an allocation failure sends nothing" {
    var made: Made = .{};
    defer made.deinit();
    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const w = try made.change(.writer, endpointGuid(1, 2), 2, .upsert);
    const cut = try made.cut(&.{ p, w });
    defer cut.deinit(testing.allocator);
    var up = Upload.init(testing.allocator, @splat(3), 4, 4);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);
    try up.begin(&cut, &frames);
    const ops = [_]wire.Operation{ .origin_begin, .origin_record, .origin_record, .origin_end };
    var ids: [4]schema.Id128 = undefined;
    for (frames.items, ops, 0..) |f, op, i| {
        const frame = try wire.preflight(f, 1 << 21);
        try testing.expectEqual(op, frame.operation);
        ids[i] = (try wire.decodeEnvelope(frame)).request_id;
    }
    // Every request ID differs.
    for (ids, 0..) |a, i| for (ids[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, &a, &b));
    try testing.expectEqualSlices(u8, &ids[3], &up.end_request);
    var v: schema.InventoryBegin.View = .{};
    try (try wire.decodeEnvelope(try wire.preflight(frames.items[0], 1 << 21))).decodeBody(schema.InventoryBegin, &v, testing.allocator);
    try testing.expectEqual(@as(u64, 2), v.record_count);
    try testing.expectEqual(cut.total_bytes, v.total_record_bytes);

    // Out of memory partway, nothing is left behind and nothing changes.
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: std.mem.Allocator, c: *const inventory.Cut) !void {
            var u = Upload.init(a, @splat(4), 4, 4);
            defer u.deinit();
            var fs: Frames = .empty;
            defer freeFrames(a, &fs);
            try u.begin(c, &fs);
        }
    }.run, .{&cut});
}

test "pending records count each entity once, and refused ones stay until an inventory commits" {
    var made: Made = .{};
    defer made.deinit();
    var up = Upload.init(testing.allocator, @splat(0xab), 8, 4);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);

    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const w2 = try made.change(.writer, endpointGuid(1, 2), 2, .upsert);
    try up.change(try made.change(.reader, endpointGuid(3, 7), 1, .upsert), &frames);
    // Before any inventory: what is held.
    try testing.expectEqual(@as(u64, 1), up.pendingRecords());
    const cut = try made.cut(&.{ p, w2 });
    defer cut.deinit(testing.allocator);
    try up.begin(&cut, &frames);
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());
    // Held while uploading: a change of a record in the inventory is not
    // another record.
    try up.change(try made.change(.writer, endpointGuid(1, 2), 5, .upsert), &frames);
    try up.change(try made.change(.reader, endpointGuid(2, 7), 6, .upsert), &frames);
    try testing.expectEqual(@as(u64, 3), up.pendingRecords());

    try up.onCommit(.{ .related_request = up.end_request, .commit_kind = schema.COMMIT_INVENTORY, .store_cut = 1, .inventory_generation = up.generation, .entity = .{}, .origin_revision = 0 }, &frames);
    try testing.expectEqual(State.committed, up.state);
    try testing.expectEqual(@as(usize, 2), up.outstanding.count());
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());
    // A second MUTATE of the same writer is not another record.
    try up.change(try made.change(.writer, endpointGuid(1, 2), 7, .upsert), &frames);
    try testing.expectEqual(@as(usize, 3), up.outstanding.count());
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());

    // Refused: the writer's MUTATEs, both of them, are one record; the
    // reader's, still awaited, is another.
    const writer_key = (try made.change(.writer, endpointGuid(1, 2), 8, .upsert)).key;
    var it = up.outstanding.iterator();
    var writer_requests: [2]schema.Id128 = undefined;
    var n: usize = 0;
    while (it.next()) |e| if (std.meta.eql(e.value_ptr.key, writer_key)) {
        writer_requests[n] = e.key_ptr.*;
        n += 1;
    };
    try testing.expectEqual(@as(usize, 2), n);
    up.onReject(writer_requests[0], up.generation);
    up.onReject(writer_requests[1], up.generation);
    try testing.expectEqual(State.failed, up.state);
    try testing.expectEqual(@as(u64, 1), up.rejectedRecords());
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());
    up.abandon();
    try testing.expectEqual(@as(u64, 1), up.pendingRecords());

    // The next inventory refused whole: each of its records, the writer
    // among them once.
    try up.begin(&cut, &frames);
    up.onReject(@splat(0), up.generation);
    try testing.expectEqual(@as(u64, 2), up.rejectedRecords());
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());
    // Until one commits.
    try up.begin(&cut, &frames);
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());
    try up.onCommit(.{ .related_request = up.end_request, .commit_kind = schema.COMMIT_INVENTORY, .store_cut = 2, .inventory_generation = up.generation, .entity = .{}, .origin_revision = 0 }, &frames);
    try testing.expectEqual(@as(u64, 0), up.rejectedRecords());
    try testing.expectEqual(@as(u64, 0), up.pendingRecords());
}

test "a lost session leaves every local record pending, following the changes made meanwhile, until a fresh cut" {
    var made: Made = .{};
    defer made.deinit();
    var up = Upload.init(testing.allocator, @splat(0xac), 8, 1);
    defer up.deinit();
    var frames: Frames = .empty;
    defer freeFrames(testing.allocator, &frames);
    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const w1 = try made.change(.writer, endpointGuid(1, 2), 2, .upsert);
    const cut = try made.cut(&.{ p, w1 });
    defer cut.deinit(testing.allocator);
    try up.begin(&cut, &frames);
    try up.onCommit(.{ .related_request = up.end_request, .commit_kind = schema.COMMIT_INVENTORY, .store_cut = 1, .inventory_generation = up.generation, .entity = .{}, .origin_revision = 0 }, &frames);
    // One MUTATE outstanding, one held behind it.
    try up.change(try made.change(.reader, endpointGuid(2, 7), 3, .upsert), &frames);
    try up.change(try made.change(.reader, endpointGuid(3, 7), 4, .upsert), &frames);
    try testing.expectEqual(@as(usize, 1), up.outstanding.count());
    try testing.expectEqual(@as(usize, 1), up.held.count());
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());

    // Lost: all four are pending, none awaited.
    const sent = frames.items.len;
    up.lose();
    try testing.expectEqual(State.failed, up.state);
    try testing.expectEqual(@as(usize, 0), up.outstanding.count() + up.held.count());
    try testing.expectEqual(@as(u64, 4), up.pendingRecords());
    // Meanwhile: one created, one removed, one changed.
    try up.change(try made.change(.writer, endpointGuid(4, 2), 5, .upsert), &frames);
    try up.change(try made.change(.writer, endpointGuid(1, 2), 6, .remove), &frames);
    try up.change(try made.change(.participant, participant_guid, 7, .upsert), &frames);
    // Nothing sent: a fresh cut covers them.
    try testing.expectEqual(sent, frames.items.len);
    try testing.expectEqual(@as(u64, 4), up.pendingRecords());
    // The next session's cut covers them; once it commits, none.
    try up.begin(&cut, &frames);
    try testing.expect(!up.lost);
    try testing.expectEqual(@as(u64, 2), up.pendingRecords());
    try up.onCommit(.{ .related_request = up.end_request, .commit_kind = schema.COMMIT_INVENTORY, .store_cut = 2, .inventory_generation = up.generation, .entity = .{}, .origin_revision = 0 }, &frames);
    try testing.expectEqual(@as(u64, 0), up.pendingRecords());

    // Failed before the loss: a change made in between is counted too.
    up.fail();
    const unsent = frames.items.len;
    try up.change(try made.change(.reader, endpointGuid(5, 7), 8, .upsert), &frames);
    try testing.expectEqual(unsent, frames.items.len);
    up.lose();
    try testing.expectEqual(@as(u64, 3), up.pendingRecords());
}

test "a refused record there is no room to remember is still counted" {
    var made: Made = .{};
    defer made.deinit();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var up = Upload.init(failing.allocator(), @splat(0xab), 8, 4);
    defer up.deinit();
    const p = try made.change(.participant, participant_guid, 1, .upsert);
    const cut = try made.cut(&.{p});
    defer cut.deinit(testing.allocator);
    // The refusal is the first allocation to fail.
    var begin_frames: Frames = .empty;
    defer freeFrames(failing.allocator(), &begin_frames);
    try up.begin(&cut, &begin_frames);
    failing.fail_index = failing.alloc_index;
    up.onReject(@splat(0), up.generation);
    try testing.expectEqual(State.failed, up.state);
    try testing.expectEqual(@as(usize, 0), up.rejected.count());
    try testing.expectEqual(@as(u64, 1), up.rejectedRecords());
    try testing.expectEqual(@as(u64, 1), up.pendingRecords());
}
