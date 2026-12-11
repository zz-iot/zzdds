//! The broker's origin side (docs/design/broker/protocol.md "Origin
//! inventory barrier and future pipelining", "Operation table"): each
//! admitted session's inventory transaction, assembled from ORIGIN_BEGIN,
//! ORIGIN_RECORD and ORIGIN_END, and its later MUTATEs, installed in the
//! store every session shares.
//!
//! An inventory replaces its origin's records atomically, after full
//! validation (wire.md#transaction-assembly-without-digests); a MUTATE is
//! accepted only once the session's inventory has committed and while no
//! replacement is staging. Within an entity, a lower revision never
//! replaces a higher one, and the same revision with other bytes is a
//! conflict. Each result is the COMMIT or REJECT the broker replies with.
//!
//! Not thread-safe: the owner serializes calls.

const std = @import("std");
const wire = @import("wire.zig");
const record = @import("origin_record.zig");
const introduction = @import("introduction.zig");

const schema = wire.schema;
pub const Key = record.Key;

/// The origin a session admitted: its participant and incarnation.
pub const Identity = struct {
    participant_guid: [16]u8,
    incarnation: [16]u8,

    fn owns(self: Identity, key: Key) bool {
        if (!std.mem.eql(u8, &key.participant_guid, &self.participant_guid)) return false;
        if (!std.mem.eql(u8, &key.incarnation, &self.incarnation)) return false;
        return switch (key.kind) {
            .participant => std.mem.eql(u8, &key.entity_guid, &self.participant_guid),
            // An endpoint shares its participant's GUID prefix.
            .writer, .reader => std.mem.eql(u8, key.entity_guid[0..12], self.participant_guid[0..12]),
        };
    }

    fn participantKey(self: Identity) Key {
        return .{
            .participant_guid = self.participant_guid,
            .incarnation = self.incarnation,
            .kind = .participant,
            .entity_guid = self.participant_guid,
        };
    }
};

/// The domain the session was admitted to, which its participant's records
/// keep naming (protocol.md "Domain scope checks at record boundaries").
pub const Scope = struct {
    domain_id: u32,
    domain_tag: []const u8,
};

/// The bounds this broker's receive limits gave the session: an inventory's,
/// and what its origin holds in the store, removals included.
pub const Limits = struct {
    max_records: u32,
    max_record_bytes: u32,
    max_inventory_bytes: u64,
};

pub const Commit = struct {
    related_request: schema.Id128,
    kind: enum { inventory, mutation },
    store_cut: u64,
    /// An inventory's; zero for a mutation.
    inventory_generation: u64 = 0,
    /// A mutation's; null for an inventory.
    entity: ?Key = null,
    revision: u64 = 0,
};

pub const Reject = struct {
    related_request: schema.Id128,
    error_code: u16,
    recovery: u16,
    /// The failed inventory's, when an inventory failed.
    inventory_generation: u64 = 0,
    /// The failed mutation's, paired.
    entity: ?Key = null,
    revision: u64 = 0,
};

pub const Result = union(enum) {
    /// Staged, or a harmless duplicate: nothing to reply.
    none,
    commit: Commit,
    reject: Reject,
};

/// A committed change to what the store holds, as views follow it: told
/// after the store holds it.
pub const Change = struct {
    key: Key,
    kind: Kind,
    /// The record's, or the removed or withdrawn one's last.
    revision: u64,
    /// An upsert's encoded record, valid for the call; empty otherwise.
    bytes: []const u8 = &.{},

    pub const Kind = enum {
        upsert,
        /// The origin removed it, at `revision`.
        remove,
        /// Gone without the origin removing it: left out of a replacement
        /// inventory.
        omitted,
        /// Gone with its origin's session.
        withdrawn,
    };
};

pub const Observer = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque, change: Change) void,
};

/// One entity's committed record.
const Entry = struct {
    revision: u64,
    change: record.ChangeKind,
    /// The encoded OriginRecord, owned.
    bytes: []u8,
};

/// Every admitted origin's committed records.
pub const Store = struct {
    alloc: std.mem.Allocator,
    /// A removed endpoint stays, as its REMOVE, so an older revision cannot
    /// bring it back, until its origin is withdrawn.
    entries: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    /// Counts committed changes.
    cut: u64 = 0,
    /// Told of each change to a live record.
    observer: ?Observer = null,

    pub fn init(alloc: std.mem.Allocator) Store {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Store) void {
        var it = self.entries.valueIterator();
        while (it.next()) |e| self.alloc.free(e.bytes);
        self.entries.deinit(self.alloc);
    }

    /// The committed record of `key`, a REMOVE for a removed endpoint.
    pub fn get(self: *const Store, key: Key) ?[]const u8 {
        const e = self.entries.get(key) orelse return null;
        return e.bytes;
    }

    /// Drops every record of `identity`'s origin: its session is gone.
    /// Views are told of its endpoints first, then of its participant.
    pub fn withdraw(self: *Store, identity: Identity) void {
        if (self.observer) |o| {
            for ([_]bool{ true, false }) |endpoints| {
                var it = self.entries.iterator();
                while (it.next()) |e| {
                    if (!identity.owns(e.key_ptr.*) or e.value_ptr.change != .upsert) continue;
                    if ((e.key_ptr.kind != .participant) != endpoints) continue;
                    o.changed(o.ctx, .{ .key = e.key_ptr.*, .kind = .withdrawn, .revision = e.value_ptr.revision });
                }
            }
        }
        if (self.drop(identity)) self.cut += 1;
    }

    fn tell(self: *const Store, change: Change) void {
        if (self.observer) |o| o.changed(o.ctx, change);
    }

    /// Whether `identity` had records, which are dropped.
    fn drop(self: *Store, identity: Identity) bool {
        var it = self.entries.iterator();
        var dropped = false;
        while (it.next()) |e| {
            if (!identity.owns(e.key_ptr.*)) continue;
            self.alloc.free(e.value_ptr.bytes);
            // The map does not shrink: the iterator stays valid.
            self.entries.removeByPtr(e.key_ptr);
            dropped = true;
        }
        return dropped;
    }

    /// The number of records of `identity`'s origin, removals included.
    pub fn countOf(self: *const Store, identity: Identity) usize {
        var n: usize = 0;
        var it = self.entries.keyIterator();
        while (it.next()) |k| n += @intFromBool(identity.owns(k.*));
        return n;
    }
};

/// The index of `key` in `items`, staged records in inventory order.
fn indexOf(items: []const ?[]u8, key: Key) ?usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const k = (record.decode(items[mid].?) catch unreachable).key;
        if (k.eql(key)) return mid;
        if (k.lessThan(key)) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// A session's origin side.
pub const Session = struct {
    alloc: std.mem.Allocator,
    identity: Identity,
    scope: Scope,
    limits: Limits,
    /// What the origin holds in the store: records, removals included, and
    /// their bytes.
    held_records: u64 = 0,
    held_bytes: u64 = 0,
    /// The highest inventory generation begun.
    generation: u64 = 0,
    staging: ?Staging = null,
    /// The committed inventory's generation; zero before one commits.
    committed_generation: u64 = 0,
    /// The last inventory's result, repeated for a duplicate END.
    last_end: ?struct { generation: u64, request: schema.Id128, result: Result } = null,

    const Staging = struct {
        begin: schema.InventoryBegin,
        /// Indexed records, owned; null until received.
        items: []?[]u8,
        received: u64 = 0,
        received_bytes: u64 = 0,
    };

    pub fn init(alloc: std.mem.Allocator, identity: Identity, scope: Scope, limits: Limits) Session {
        return .{ .alloc = alloc, .identity = identity, .scope = scope, .limits = limits };
    }

    /// A record the origin may hold: its own, and, for its participant,
    /// still in the admitted domain.
    fn admits(self: *const Session, r: record.Record) bool {
        if (!self.identity.owns(r.key)) return false;
        if (r.key.kind != .participant or r.change != .upsert) return true;
        introduction.checkScope(r.payload, self.scope.domain_id, self.scope.domain_tag) catch return false;
        return true;
    }

    pub fn deinit(self: *Session) void {
        self.abort();
    }

    fn abort(self: *Session) void {
        const st = self.staging orelse return;
        for (st.items) |it| if (it) |b| self.alloc.free(b);
        self.alloc.free(st.items);
        self.staging = null;
    }

    fn rejectInventory(request: schema.Id128, generation: u64, code: u16) Result {
        return .{ .reject = .{
            .related_request = request,
            .error_code = code,
            .recovery = schema.RECOVERY_NEW_INVENTORY,
            .inventory_generation = generation,
        } };
    }

    /// ORIGIN_BEGIN: reserves the declared transaction, replacing one
    /// staging.
    pub fn onBegin(self: *Session, request: schema.Id128, begin: schema.InventoryBegin) Result {
        if (self.staging) |st| if (begin.inventory_generation == st.begin.inventory_generation) {
            if (std.meta.eql(st.begin, begin)) return .none;
            self.abort();
            return rejectInventory(request, begin.inventory_generation, schema.ERROR_MALFORMED);
        };
        if (begin.inventory_generation <= self.generation)
            return rejectInventory(request, begin.inventory_generation, schema.ERROR_MALFORMED);
        self.generation = begin.inventory_generation;
        self.abort();
        // One participant at least; within the session's bounds.
        if (begin.record_count == 0 or begin.total_record_bytes == 0)
            return rejectInventory(request, begin.inventory_generation, schema.ERROR_MALFORMED);
        if (begin.record_count > self.limits.max_records or begin.total_record_bytes > self.limits.max_inventory_bytes)
            return rejectInventory(request, begin.inventory_generation, schema.ERROR_LIMIT);
        const items = self.alloc.alloc(?[]u8, @intCast(begin.record_count)) catch
            return rejectInventory(request, begin.inventory_generation, schema.ERROR_LIMIT);
        @memset(items, null);
        self.staging = .{ .begin = begin, .items = items };
        return .none;
    }

    /// ORIGIN_RECORD: stages one record of the current transaction.
    pub fn onRecord(self: *Session, request: schema.Id128, generation: u64, index: u64, bytes: []const u8) Result {
        const st = &(self.staging orelse return rejectInventory(request, generation, schema.ERROR_MALFORMED));
        if (generation != st.begin.inventory_generation) {
            // An older transaction's record is ignored; a future one's is
            // a record before its BEGIN.
            if (generation < st.begin.inventory_generation) return .none;
            return rejectInventory(request, generation, schema.ERROR_MALFORMED);
        }
        const fail = struct {
            fn with(s: *Session, req: schema.Id128, gen: u64, code: u16) Result {
                s.abort();
                return rejectInventory(req, gen, code);
            }
        }.with;
        if (index >= st.items.len) return fail(self, request, generation, schema.ERROR_MALFORMED);
        if (st.items[@intCast(index)]) |held| {
            if (std.mem.eql(u8, held, bytes)) return .none;
            return fail(self, request, generation, schema.ERROR_MALFORMED);
        }
        if (bytes.len > self.limits.max_record_bytes) return fail(self, request, generation, schema.ERROR_LIMIT);
        if (bytes.len > st.begin.total_record_bytes - st.received_bytes) return fail(self, request, generation, schema.ERROR_MALFORMED);
        const r = record.decode(bytes) catch return fail(self, request, generation, schema.ERROR_MALFORMED);
        if (r.change != .upsert or !self.admits(r)) return fail(self, request, generation, schema.ERROR_MALFORMED);
        const copy = self.alloc.dupe(u8, bytes) catch return fail(self, request, generation, schema.ERROR_LIMIT);
        st.items[@intCast(index)] = copy;
        st.received += 1;
        st.received_bytes += bytes.len;
        return .none;
    }

    /// ORIGIN_END: checks the assembled transaction and, when whole and
    /// consistent, replaces the origin's records in `store` at once.
    pub fn onEnd(self: *Session, store: *Store, request: schema.Id128, end: schema.InventoryEnd) Result {
        if (self.last_end) |last| if (last.generation == end.inventory_generation) {
            if (std.mem.eql(u8, &last.request, &request)) return last.result;
            return rejectInventory(request, end.inventory_generation, schema.ERROR_MALFORMED);
        };
        const st = self.staging orelse return rejectInventory(request, end.inventory_generation, schema.ERROR_MALFORMED);
        // An older transaction's END is ignored; a future one's has nothing
        // staged.
        if (end.inventory_generation < st.begin.inventory_generation) return .none;
        if (end.inventory_generation > st.begin.inventory_generation) return rejectInventory(request, end.inventory_generation, schema.ERROR_MALFORMED);
        const result = self.finish(store, request, st, end);
        self.abort();
        self.last_end = .{ .generation = end.inventory_generation, .request = request, .result = result };
        return result;
    }

    fn finish(self: *Session, store: *Store, request: schema.Id128, st: Staging, end: schema.InventoryEnd) Result {
        const gen = end.inventory_generation;
        if (end.record_count != st.begin.record_count) return rejectInventory(request, gen, schema.ERROR_MALFORMED);
        // Whole: every index, the declared bytes.
        if (st.received != st.items.len or st.received_bytes != st.begin.total_record_bytes) return rejectInventory(request, gen, schema.ERROR_MALFORMED);
        // In inventory order, so each entity once; the participant first.
        var prev: ?Key = null;
        for (st.items, 0..) |it, i| {
            const r = record.decode(it.?) catch unreachable;
            if (i == 0 and !r.key.eql(self.identity.participantKey())) return rejectInventory(request, gen, schema.ERROR_MALFORMED);
            if (prev) |p| if (!p.lessThan(r.key)) return rejectInventory(request, gen, schema.ERROR_MALFORMED);
            prev = r.key;
            // Never behind what the store has, nor changed at one revision.
            if (store.entries.get(r.key)) |e| {
                if (r.revision < e.revision or (r.revision == e.revision and !std.mem.eql(u8, e.bytes, it.?)))
                    return rejectInventory(request, gen, schema.ERROR_REVISION_CONFLICT);
            }
        }
        // What views see change: live records left out, and records not
        // already held as they are.
        var omitted: std.ArrayList(struct { Key, u64 }) = .empty;
        defer omitted.deinit(self.alloc);
        const unchanged = self.alloc.alloc(bool, st.items.len) catch return rejectInventory(request, gen, schema.ERROR_LIMIT);
        defer self.alloc.free(unchanged);
        if (store.observer != null) {
            var entries = store.entries.iterator();
            while (entries.next()) |e| {
                if (!self.identity.owns(e.key_ptr.*) or e.value_ptr.change != .upsert) continue;
                if (indexOf(st.items, e.key_ptr.*) == null)
                    omitted.append(self.alloc, .{ e.key_ptr.*, e.value_ptr.revision }) catch return rejectInventory(request, gen, schema.ERROR_LIMIT);
            }
            for (st.items, unchanged) |it, *same| {
                const r = record.decode(it.?) catch unreachable;
                const e = store.entries.get(r.key) orelse {
                    same.* = false;
                    continue;
                };
                same.* = e.change == .upsert and std.mem.eql(u8, e.bytes, it.?);
            }
        }

        // Reserve, then install: nothing past here fails.
        store.entries.ensureUnusedCapacity(store.alloc, @intCast(st.items.len)) catch return rejectInventory(request, gen, schema.ERROR_LIMIT);
        const copies = store.alloc.alloc([]u8, st.items.len) catch return rejectInventory(request, gen, schema.ERROR_LIMIT);
        defer store.alloc.free(copies);
        for (st.items, 0..) |it, i| copies[i] = store.alloc.dupe(u8, it.?) catch {
            for (copies[0..i]) |c| store.alloc.free(c);
            return rejectInventory(request, gen, schema.ERROR_LIMIT);
        };
        // What the new inventory leaves out is gone: the origin's records are
        // replaced as a whole.
        _ = store.drop(self.identity);
        for (copies) |c| {
            const r = record.decode(c) catch unreachable;
            store.entries.putAssumeCapacityNoClobber(r.key, .{ .revision = r.revision, .change = .upsert, .bytes = c });
        }
        store.cut += 1;
        if (store.observer != null) {
            // What the inventory holds before what it left out: a view
            // keeps a participant whose endpoints are replaced. A client's
            // view at its very limits may briefly pass them, and resync.
            for (copies, unchanged) |c, same| {
                if (same) continue;
                const r = record.decode(c) catch unreachable;
                store.tell(.{ .key = r.key, .kind = .upsert, .revision = r.revision, .bytes = c });
            }
            for (omitted.items) |o| store.tell(.{ .key = o[0], .kind = .omitted, .revision = o[1] });
        }
        self.committed_generation = gen;
        self.held_records = st.items.len;
        self.held_bytes = st.received_bytes;
        return .{ .commit = .{ .related_request = request, .kind = .inventory, .store_cut = store.cut, .inventory_generation = gen } };
    }

    /// MUTATE: one change of the origin after its inventory.
    pub fn onMutate(self: *Session, store: *Store, request: schema.Id128, bytes: []const u8) Result {
        const malformed: Result = .{ .reject = .{ .related_request = request, .error_code = schema.ERROR_MALFORMED, .recovery = schema.RECOVERY_NEW_INVENTORY } };
        // The barrier: only against a committed inventory, none staging.
        if (self.committed_generation == 0 or self.staging != null) return malformed;
        if (bytes.len > self.limits.max_record_bytes) return .{ .reject = .{ .related_request = request, .error_code = schema.ERROR_LIMIT, .recovery = schema.RECOVERY_NEW_INVENTORY } };
        const r = record.decode(bytes) catch return malformed;
        const reject = struct {
            fn with(req: schema.Id128, rec: record.Record, code: u16, recovery: u16) Result {
                return .{ .reject = .{ .related_request = req, .error_code = code, .recovery = recovery, .entity = rec.key, .revision = rec.revision } };
            }
        }.with;
        if (!self.admits(r)) return reject(request, r, schema.ERROR_MALFORMED, schema.RECOVERY_NEW_INVENTORY);
        // A participant is removed by CLOSE, not by a mutation.
        if (r.key.kind == .participant and r.change == .remove) return reject(request, r, schema.ERROR_MALFORMED, schema.RECOVERY_NEW_INVENTORY);
        const commit: Result = .{ .commit = .{ .related_request = request, .kind = .mutation, .store_cut = store.cut, .entity = r.key, .revision = r.revision } };
        const existing = store.entries.getPtr(r.key);
        if (existing) |e| {
            if (r.revision < e.revision) return reject(request, r, schema.ERROR_REVISION_CONFLICT, schema.RECOVERY_NEW_INVENTORY);
            if (r.revision == e.revision) {
                if (std.mem.eql(u8, e.bytes, bytes)) return commit;
                return reject(request, r, schema.ERROR_REVISION_CONFLICT, schema.RECOVERY_NEW_INVENTORY);
            }
        }
        // Within the origin's bounds, its removals counted: a fresh
        // inventory, which leaves them out, makes room.
        const records = self.held_records + @intFromBool(existing == null);
        const held_bytes = self.held_bytes - (if (existing) |e| e.bytes.len else 0) + bytes.len;
        if (records > self.limits.max_records or held_bytes > self.limits.max_inventory_bytes)
            return reject(request, r, schema.ERROR_LIMIT, schema.RECOVERY_NEW_INVENTORY);
        if (existing == null) store.entries.ensureUnusedCapacity(store.alloc, 1) catch return reject(request, r, schema.ERROR_LIMIT, schema.RECOVERY_RETRY_SAME);
        const copy = store.alloc.dupe(u8, bytes) catch return reject(request, r, schema.ERROR_LIMIT, schema.RECOVERY_RETRY_SAME);
        const was_live = if (existing) |e| e.change == .upsert else false;
        if (existing) |e| {
            store.alloc.free(e.bytes);
            e.* = .{ .revision = r.revision, .change = r.change, .bytes = copy };
        } else {
            store.entries.putAssumeCapacityNoClobber(r.key, .{ .revision = r.revision, .change = r.change, .bytes = copy });
        }
        store.cut += 1;
        switch (r.change) {
            .upsert => store.tell(.{ .key = r.key, .kind = .upsert, .revision = r.revision, .bytes = copy }),
            // Removing what views never saw changes nothing for them.
            .remove => if (was_live) store.tell(.{ .key = r.key, .kind = .remove, .revision = r.revision }),
        }
        self.held_records = records;
        self.held_bytes = held_bytes;
        var c = commit;
        c.commit.store_cut = store.cut;
        return c;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const origin = @import("../discovery/origin.zig");
const PidTable = @import("../rtps/pid.zig").PidTable;

const participant_guid: [16]u8 = .{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 0, 0, 1, 0xc1 };
const incarnation: [16]u8 = @splat(0x2e);
const test_identity: Identity = .{ .participant_guid = participant_guid, .incarnation = incarnation };
const test_scope: Scope = .{ .domain_id = 0, .domain_tag = "" };
const test_limits: Limits = .{ .max_records = 8, .max_record_bytes = 512, .max_inventory_bytes = 4096 };

fn endpointGuid(n: u8, kind: u8) [16]u8 {
    var g = participant_guid;
    g[14] = n;
    g[15] = kind;
    return g;
}

/// An encoded record: a minimal full sample of `guid` at `revision`, or a
/// bare removal.
fn testRecord(kind: record.RecordKind, guid: [16]u8, revision: u64, change: record.ChangeKind, tag: u8) ![]u8 {
    return testRecordOf(participant_guid, kind, guid, revision, change, tag, 0);
}

fn testRecordOf(owner: [16]u8, kind: record.RecordKind, guid: [16]u8, revision: u64, change: record.ChangeKind, tag: u8, domain: u32) ![]u8 {
    var buf: [96]u8 = undefined;
    const v: origin.Version = .{ .incarnation = incarnation, .revision = revision };
    buf[0..4].* = .{ 0, 0x03, 0, 0 };
    const pid: u16 = if (kind == .participant) PidTable.PARTICIPANT_GUID else PidTable.ENDPOINT_GUID;
    std.mem.writeInt(u16, buf[4..6], pid, .little);
    std.mem.writeInt(u16, buf[6..8], 16, .little);
    buf[8..24].* = guid;
    buf[24..52].* = v.encode(.little);
    // A vendor parameter whose value tells otherwise identical samples apart.
    buf[52..60].* = .{ 0x20, 0x80, 4, 0, tag, 0, 0, 0 };
    buf[60..64].* = .{ 0x0f, 0, 4, 0 };
    std.mem.writeInt(u32, buf[64..68], domain, .little);
    buf[68..72].* = .{ 1, 0, 0, 0 };
    return record.encode(testing.allocator, .{
        .key = .{ .participant_guid = owner, .incarnation = incarnation, .kind = kind, .entity_guid = guid },
        .revision = revision,
        .change = change,
        .encoding = .pl_cdr_le,
        .protocol_version = .{ 2, 5 },
        .vendor_id = .{ 1, 0x1b },
        .metadata = if (change == .upsert) &record.metadata_full_data else &record.metadata_empty,
        .payload = if (change == .upsert) buf[0..72] else &.{},
    });
}

const Rig = struct {
    store: Store,
    session: Session,
    records: std.ArrayList([]u8) = .empty,

    fn init() Rig {
        return .{ .store = .init(testing.allocator), .session = .init(testing.allocator, test_identity, test_scope, test_limits) };
    }

    fn deinit(self: *Rig) void {
        self.session.deinit();
        self.store.deinit();
        for (self.records.items) |r| testing.allocator.free(r);
        self.records.deinit(testing.allocator);
    }

    fn make(self: *Rig, kind: record.RecordKind, guid: [16]u8, revision: u64, change: record.ChangeKind, tag: u8) ![]u8 {
        const r = try testRecord(kind, guid, revision, change, tag);
        try self.records.append(testing.allocator, r);
        return r;
    }

    /// Begins, sends and ends an inventory of `items`.
    fn inventory(self: *Rig, generation: u64, items: []const []const u8) !Result {
        var total: u64 = 0;
        for (items) |it| total += it.len;
        const begin: schema.InventoryBegin = .{ .inventory_generation = generation, .local_cut = generation, .record_count = items.len, .total_record_bytes = total };
        try testing.expectEqual(Result.none, self.session.onBegin(@splat(1), begin));
        for (items, 0..) |it, i| try testing.expectEqual(Result.none, self.session.onRecord(@splat(2), generation, i, it));
        return self.session.onEnd(&self.store, @splat(3), .{ .inventory_generation = generation, .record_count = items.len });
    }
};

fn expectReject(result: Result, code: u16) !void {
    switch (result) {
        .reject => |r| try testing.expectEqual(code, r.error_code),
        else => return error.TestExpectedReject,
    }
}

test "an inventory commits as a whole, and a later one replaces it" {
    var rig = Rig.init();
    defer rig.deinit();
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    const w = try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 0);
    const r = try rig.make(.reader, endpointGuid(1, 7), 3, .upsert, 0);
    const first = try rig.inventory(1, &.{ p, w, r });
    try testing.expectEqual(@as(u64, 1), first.commit.inventory_generation);
    try testing.expectEqual(@as(u64, 1), first.commit.store_cut);
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(3)), &first.commit.related_request);
    try testing.expectEqual(@as(usize, 3), rig.store.countOf(test_identity));
    // A duplicate END repeats the result, and commits nothing more.
    try testing.expectEqual(first, rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 1, .record_count = 3 }));
    try testing.expectEqual(@as(u64, 1), rig.store.cut);
    // ... but under another request it conflicts.
    try expectReject(rig.session.onEnd(&rig.store, @splat(4), .{ .inventory_generation = 1, .record_count = 3 }), schema.ERROR_MALFORMED);

    // The writer is gone from the next inventory, and gone from the store.
    const r4 = try rig.make(.reader, endpointGuid(1, 7), 4, .upsert, 1);
    const second = try rig.inventory(2, &.{ p, r4 });
    try testing.expectEqual(@as(u64, 2), second.commit.store_cut);
    try testing.expectEqual(@as(usize, 2), rig.store.countOf(test_identity));
    try testing.expectEqual(@as(?[]const u8, null), rig.store.get((try record.decode(w)).key));
    try testing.expectEqualSlices(u8, r4, rig.store.get((try record.decode(r4)).key).?);
}

test "an inventory is refused unless whole, ordered, owned and led by its participant" {
    var rig = Rig.init();
    defer rig.deinit();
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    const w = try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 0);
    const r = try rig.make(.reader, endpointGuid(1, 7), 3, .upsert, 0);
    // Out of order, or without the participant first.
    try expectReject(try rig.inventory(1, &.{ p, r, w }), schema.ERROR_MALFORMED);
    try expectReject(try rig.inventory(2, &.{ w, r }), schema.ERROR_MALFORMED);
    try expectReject(try rig.inventory(3, &.{ p, w, w }), schema.ERROR_MALFORMED);
    try testing.expectEqual(@as(usize, 0), rig.store.countOf(test_identity));
    try testing.expectEqual(@as(u64, 0), rig.session.committed_generation);

    // An END before every record, or counting otherwise.
    const begin: schema.InventoryBegin = .{ .inventory_generation = 4, .local_cut = 1, .record_count = 2, .total_record_bytes = p.len + w.len };
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), begin));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), 4, 0, p));
    try expectReject(rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 4, .record_count = 2 }), schema.ERROR_MALFORMED);
    var b5 = begin;
    b5.inventory_generation = 5;
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), b5));
    try expectReject(rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 5, .record_count = 3 }), schema.ERROR_MALFORMED);
    // Bytes other than declared.
    var b6 = begin;
    b6.inventory_generation = 6;
    b6.total_record_bytes += 1;
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), b6));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), 6, 0, p));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), 6, 1, w));
    try expectReject(rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 6, .record_count = 2 }), schema.ERROR_MALFORMED);
    // An END with nothing staged.
    try expectReject(rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 7, .record_count = 2 }), schema.ERROR_MALFORMED);
    // An older transaction's END leaves the one staging alone; a future
    // one's is refused, leaving it too.
    var b8 = begin;
    b8.inventory_generation = 8;
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), b8));
    try testing.expectEqual(Result.none, rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 1, .record_count = 2 }));
    try expectReject(rig.session.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 9, .record_count = 2 }), schema.ERROR_MALFORMED);
    try testing.expectEqual(@as(u64, 8), rig.session.staging.?.begin.inventory_generation);
    try testing.expectEqual(@as(usize, 0), rig.store.countOf(test_identity));
}

test "records are staged only within their BEGIN, owned, in bounds, and once" {
    var rig = Rig.init();
    defer rig.deinit();
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    const w = try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 0);
    const w_other = try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 1);
    const removal = try rig.make(.writer, endpointGuid(1, 2), 2, .remove, 0);
    // A record before any BEGIN.
    try expectReject(rig.session.onRecord(@splat(2), 1, 0, p), schema.ERROR_MALFORMED);
    const begin: schema.InventoryBegin = .{ .inventory_generation = 1, .local_cut = 1, .record_count = 2, .total_record_bytes = p.len + w.len };
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), begin));
    // The same BEGIN again is harmless; another under its generation aborts it.
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), begin));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), 1, 0, p));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), 1, 0, p));
    // A future generation's record is one before its BEGIN.
    try expectReject(rig.session.onRecord(@splat(2), 2, 1, w), schema.ERROR_MALFORMED);
    try testing.expect(rig.session.staging != null);
    // Other bytes at a staged index abort the transaction.
    try expectReject(rig.session.onRecord(@splat(2), 1, 0, w), schema.ERROR_MALFORMED);
    try testing.expect(rig.session.staging == null);

    const Case = struct { bytes: []const u8, index: u64, code: u16 };
    const big = try testing.allocator.alloc(u8, test_limits.max_record_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 0);
    var not_ours = try testRecord(.writer, endpointGuid(1, 2), 2, .upsert, 0);
    defer testing.allocator.free(not_ours);
    not_ours[0] = 9; // another participant's
    const garbage = [_]u8{ 1, 2, 3 };
    var gen: u64 = 2;
    for ([_]Case{
        .{ .bytes = w, .index = 2, .code = schema.ERROR_MALFORMED }, // past the count
        .{ .bytes = big, .index = 1, .code = schema.ERROR_LIMIT },
        .{ .bytes = &garbage, .index = 1, .code = schema.ERROR_MALFORMED },
        .{ .bytes = removal, .index = 1, .code = schema.ERROR_MALFORMED }, // an inventory holds no removals
        .{ .bytes = not_ours, .index = 1, .code = schema.ERROR_MALFORMED },
    }) |c| {
        var b = begin;
        b.inventory_generation = gen;
        try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), b));
        try expectReject(rig.session.onRecord(@splat(2), gen, c.index, c.bytes), c.code);
        try testing.expect(rig.session.staging == null);
        gen += 1;
    }
    // More bytes than declared.
    var b = begin;
    b.inventory_generation = gen;
    b.total_record_bytes = p.len + w_other.len - 1;
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), b));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), gen, 0, p));
    try expectReject(rig.session.onRecord(@splat(2), gen, 1, w_other), schema.ERROR_MALFORMED);
    // A record of an older transaction is ignored.
    b.inventory_generation = gen + 1;
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), b));
    try testing.expectEqual(Result.none, rig.session.onRecord(@splat(2), gen, 0, p));
    try testing.expectEqual(@as(u64, 0), rig.session.staging.?.received);
}

test "BEGIN generations increase and stay within the session's limits" {
    var rig = Rig.init();
    defer rig.deinit();
    const begin: schema.InventoryBegin = .{ .inventory_generation = 3, .local_cut = 1, .record_count = 1, .total_record_bytes = 100 };
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), begin));
    var conflicting = begin;
    conflicting.local_cut = 2;
    try expectReject(rig.session.onBegin(@splat(1), conflicting), schema.ERROR_MALFORMED);
    try testing.expect(rig.session.staging == null);
    var older = begin;
    older.inventory_generation = 2;
    try expectReject(rig.session.onBegin(@splat(1), older), schema.ERROR_MALFORMED);
    const Case = struct { count: u64, bytes: u64, code: u16 };
    var gen: u64 = 4;
    for ([_]Case{
        .{ .count = 0, .bytes = 100, .code = schema.ERROR_MALFORMED },
        .{ .count = 1, .bytes = 0, .code = schema.ERROR_MALFORMED },
        .{ .count = test_limits.max_records + 1, .bytes = 100, .code = schema.ERROR_LIMIT },
        .{ .count = 1, .bytes = test_limits.max_inventory_bytes + 1, .code = schema.ERROR_LIMIT },
    }) |c| {
        try expectReject(rig.session.onBegin(@splat(1), .{ .inventory_generation = gen, .local_cut = 1, .record_count = c.count, .total_record_bytes = c.bytes }), c.code);
        gen += 1;
    }
    // A newer BEGIN replaces what was staging.
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), .{ .inventory_generation = gen, .local_cut = 1, .record_count = 2, .total_record_bytes = 100 }));
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), .{ .inventory_generation = gen + 1, .local_cut = 1, .record_count = 3, .total_record_bytes = 100 }));
    try testing.expectEqual(@as(usize, 3), rig.session.staging.?.items.len);
}

test "a MUTATE waits for the committed inventory, then applies only newer revisions" {
    var rig = Rig.init();
    defer rig.deinit();
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    const w2 = try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 0);
    const w5 = try rig.make(.writer, endpointGuid(1, 2), 5, .upsert, 0);
    const w5_other = try rig.make(.writer, endpointGuid(1, 2), 5, .upsert, 1);
    const w6_gone = try rig.make(.writer, endpointGuid(1, 2), 6, .remove, 0);
    const r3 = try rig.make(.reader, endpointGuid(2, 7), 3, .upsert, 0);
    // Before the inventory commits, a MUTATE is refused.
    try expectReject(rig.session.onMutate(&rig.store, @splat(5), w5), schema.ERROR_MALFORMED);
    _ = try rig.inventory(1, &.{ p, w2 });
    const cut = rig.store.cut;

    const m = rig.session.onMutate(&rig.store, @splat(5), w5).commit;
    try testing.expectEqual(cut + 1, m.store_cut);
    try testing.expectEqual(@as(u64, 5), m.revision);
    try testing.expect(m.entity.?.eql((try record.decode(w5)).key));
    try testing.expectEqualSlices(u8, w5, rig.store.get(m.entity.?).?);
    // The same again commits nothing new; other bytes at it, or an older
    // revision, conflict.
    try testing.expectEqual(cut + 1, rig.session.onMutate(&rig.store, @splat(5), w5).commit.store_cut);
    try expectReject(rig.session.onMutate(&rig.store, @splat(6), w5_other), schema.ERROR_REVISION_CONFLICT);
    try expectReject(rig.session.onMutate(&rig.store, @splat(6), w2), schema.ERROR_REVISION_CONFLICT);
    // A new endpoint, then a removal, which an older upsert cannot undo.
    _ = rig.session.onMutate(&rig.store, @splat(7), r3).commit;
    _ = rig.session.onMutate(&rig.store, @splat(8), w6_gone).commit;
    try testing.expectEqualSlices(u8, w6_gone, rig.store.get(m.entity.?).?);
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), w5), schema.ERROR_REVISION_CONFLICT);
    try testing.expectEqual(cut + 3, rig.store.cut);

    // Not the session's, a participant removal, oversized or malformed.
    const p_gone = try rig.make(.participant, participant_guid, 9, .remove, 0);
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), p_gone), schema.ERROR_MALFORMED);
    var not_ours = try testRecord(.writer, endpointGuid(3, 2), 9, .upsert, 0);
    defer testing.allocator.free(not_ours);
    not_ours[0] = 9;
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), not_ours), schema.ERROR_MALFORMED);
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), "xyz"), schema.ERROR_MALFORMED);
    const big = try testing.allocator.alloc(u8, test_limits.max_record_bytes + 1);
    defer testing.allocator.free(big);
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), big), schema.ERROR_LIMIT);

    // While a replacement inventory stages, a MUTATE is refused.
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), .{ .inventory_generation = 2, .local_cut = 2, .record_count = 1, .total_record_bytes = p.len }));
    const w7 = try rig.make(.writer, endpointGuid(1, 2), 7, .upsert, 0);
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), w7), schema.ERROR_MALFORMED);
}

test "a replacement inventory cannot roll an entity back, and withdrawal drops only its origin" {
    var rig = Rig.init();
    defer rig.deinit();
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    const p_other = try rig.make(.participant, participant_guid, 1, .upsert, 1);
    const w4 = try rig.make(.writer, endpointGuid(1, 2), 4, .upsert, 0);
    const w3 = try rig.make(.writer, endpointGuid(1, 2), 3, .upsert, 0);
    _ = try rig.inventory(1, &.{ p, w4 });
    try expectReject(try rig.inventory(2, &.{ p, w3 }), schema.ERROR_REVISION_CONFLICT);
    try expectReject(try rig.inventory(3, &.{p_other}), schema.ERROR_REVISION_CONFLICT);
    // The committed records stand, and mutations are accepted again.
    try testing.expectEqual(@as(usize, 2), rig.store.countOf(test_identity));
    try testing.expectEqual(@as(u64, 1), rig.session.committed_generation);

    // Another origin in the same store.
    const og: [16]u8 = .{ 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 0, 0, 1, 0xc1 };
    var other: Session = .init(testing.allocator, .{ .participant_guid = og, .incarnation = incarnation }, test_scope, test_limits);
    defer other.deinit();
    const op = try testRecordOf(og, .participant, og, 1, .upsert, 0, 0);
    defer testing.allocator.free(op);
    try testing.expectEqual(Result.none, other.onBegin(@splat(1), .{ .inventory_generation = 1, .local_cut = 1, .record_count = 1, .total_record_bytes = op.len }));
    try testing.expectEqual(Result.none, other.onRecord(@splat(2), 1, 0, op));
    _ = other.onEnd(&rig.store, @splat(3), .{ .inventory_generation = 1, .record_count = 1 }).commit;
    // Neither may write the other's records.
    try expectReject(other.onMutate(&rig.store, @splat(4), w4), schema.ERROR_MALFORMED);
    const cut = rig.store.cut;
    rig.store.withdraw(test_identity);
    try testing.expectEqual(@as(usize, 0), rig.store.countOf(test_identity));
    try testing.expectEqual(cut + 1, rig.store.cut);
    // Nothing of it: the cut stands.
    rig.store.withdraw(test_identity);
    try testing.expectEqual(cut + 1, rig.store.cut);
    try testing.expectEqual(@as(usize, 1), rig.store.countOf(.{ .participant_guid = og, .incarnation = incarnation }));
}

test "an origin's mutations stay within its limits, removals counted, until a fresh inventory makes room" {
    var rig = Rig.init();
    defer rig.deinit();
    rig.session.limits.max_records = 3;
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    _ = (try rig.inventory(1, &.{p})).commit;
    // Two writers fill it; the first, removed, still holds its place.
    _ = rig.session.onMutate(&rig.store, @splat(4), try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 0)).commit;
    _ = rig.session.onMutate(&rig.store, @splat(5), try rig.make(.writer, endpointGuid(2, 2), 3, .upsert, 0)).commit;
    _ = rig.session.onMutate(&rig.store, @splat(6), try rig.make(.writer, endpointGuid(1, 2), 4, .remove, 0)).commit;
    const over = rig.session.onMutate(&rig.store, @splat(7), try rig.make(.writer, endpointGuid(3, 2), 5, .upsert, 0));
    try expectReject(over, schema.ERROR_LIMIT);
    try testing.expectEqual(schema.RECOVERY_NEW_INVENTORY, over.reject.recovery);
    // Changing one it holds needs no room.
    _ = rig.session.onMutate(&rig.store, @splat(8), try rig.make(.writer, endpointGuid(2, 2), 6, .upsert, 1)).commit;
    // Nor more bytes than it may hold.
    rig.session.limits.max_inventory_bytes = rig.session.held_bytes - 1;
    try expectReject(rig.session.onMutate(&rig.store, @splat(9), try rig.make(.participant, participant_guid, 7, .upsert, 0)), schema.ERROR_LIMIT);
    rig.session.limits.max_inventory_bytes = test_limits.max_inventory_bytes;

    // Without the removal, the new writer fits.
    const p8 = try rig.make(.participant, participant_guid, 8, .upsert, 0);
    const w2 = try rig.make(.writer, endpointGuid(2, 2), 6, .upsert, 1);
    _ = (try rig.inventory(2, &.{ p8, w2 })).commit;
    try testing.expectEqual(@as(u64, 2), rig.session.held_records);
    _ = rig.session.onMutate(&rig.store, @splat(10), try rig.make(.writer, endpointGuid(3, 2), 9, .upsert, 0)).commit;
    try testing.expectEqual(@as(usize, 3), rig.store.countOf(test_identity));
}

test "a participant record naming another domain than the admitted one is refused" {
    var rig = Rig.init();
    defer rig.deinit();
    const elsewhere = try testRecordOf(participant_guid, .participant, participant_guid, 1, .upsert, 0, 9);
    defer testing.allocator.free(elsewhere);
    const begin: schema.InventoryBegin = .{ .inventory_generation = 1, .local_cut = 1, .record_count = 1, .total_record_bytes = elsewhere.len };
    try testing.expectEqual(Result.none, rig.session.onBegin(@splat(1), begin));
    try expectReject(rig.session.onRecord(@splat(2), 1, 0, elsewhere), schema.ERROR_MALFORMED);

    const p = try rig.make(.participant, participant_guid, 2, .upsert, 0);
    _ = (try rig.inventory(2, &.{p})).commit;
    const moved = try testRecordOf(participant_guid, .participant, participant_guid, 3, .upsert, 0, 9);
    defer testing.allocator.free(moved);
    try expectReject(rig.session.onMutate(&rig.store, @splat(4), moved), schema.ERROR_MALFORMED);
    // Another tag, too.
    rig.session.scope.domain_tag = "other";
    try expectReject(rig.session.onMutate(&rig.store, @splat(5), try rig.make(.participant, participant_guid, 3, .upsert, 0)), schema.ERROR_MALFORMED);
    try testing.expectEqualSlices(u8, p, rig.store.get((try record.decode(p)).key).?);
}

test "a commit that cannot reserve the store changes nothing" {
    var rig = Rig.init();
    defer rig.deinit();
    const p = try rig.make(.participant, participant_guid, 1, .upsert, 0);
    const w = try rig.make(.writer, endpointGuid(1, 2), 2, .upsert, 0);
    _ = try rig.inventory(1, &.{p});
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const real = rig.store.alloc;
    rig.store.alloc = failing.allocator();
    try expectReject(rig.session.onMutate(&rig.store, @splat(5), w), schema.ERROR_LIMIT);
    try expectReject(try rig.inventory(2, &.{ p, w }), schema.ERROR_LIMIT);
    rig.store.alloc = real;
    try testing.expectEqual(@as(usize, 1), rig.store.countOf(test_identity));
    try testing.expectEqual(@as(u64, 1), rig.store.cut);
}
