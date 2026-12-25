//! Direct in-process discovery for deterministic DCPS testing.
//!
//! Replaces SPDP/SEDP (which require timer threads and network traffic) with
//! a shared in-process registry. When a writer or reader is announced, all
//! other registered participants are notified synchronously — no UDP, no
//! timer threads, no sleeps needed in tests.
//!
//! Participants share one DiscoveryBus (created by IntraProcessDelivery or
//! directly in tests). Each participant gets its own DirectDiscovery instance
//! pointing to the shared bus.
//!
//! Thread safety:
//!   DiscoveryBus.mu guards the entries list and endpoint announcement lists.
//!   Callbacks are fired WITHOUT holding the bus mutex to allow callbacks to
//!   re-enter the bus (e.g. a callback calling announceReader) without deadlock.
//!   participant.zig already calls announceWriter/announceReader outside its own
//!   participant.mu, so no mutex ordering issue arises there either.
//!
//! See also: transport/memory.zig, delivery/intraprocess.zig

const std = @import("std");
const disc_iface = @import("interface.zig");
const disc_adapter = @import("qos_adapter.zig");
const mutex_mod = @import("../util/mutex.zig");
const header_mod = @import("../rtps/message/header.zig");

pub const Discovery = disc_iface.Discovery;
pub const Callbacks = disc_iface.Callbacks;
pub const ParticipantAnnouncement = disc_iface.ParticipantAnnouncement;
pub const ParticipantData = disc_iface.ParticipantData;
pub const WriterAnnouncement = disc_iface.WriterAnnouncement;
pub const WriterData = disc_iface.WriterData;
pub const ReaderAnnouncement = disc_iface.ReaderAnnouncement;
pub const ReaderData = disc_iface.ReaderData;
pub const Guid = disc_iface.Guid;
pub const Locator = @import("../transport/interface.zig").Locator;

// ── DiscoveryBus ──────────────────────────────────────────────────────────────

/// Shared endpoint registry for a set of DirectDiscovery instances.
/// One bus per IntraProcessDelivery (or per test scenario).
pub const DiscoveryBus = struct {
    alloc: std.mem.Allocator,
    mu: mutex_mod.Mutex,
    entries: std.ArrayListUnmanaged(Entry),

    const Entry = struct {
        participant_guid: Guid,
        domain_id: u32,
        /// Heap-owned copy of the participant's domain tag.
        domain_tag: []u8 = &.{},
        callbacks: Callbacks,
        /// Heap-owned copy of ParticipantAnnouncement.default_unicast_locators.
        /// Used to populate WriterData/ReaderData.unicast_locators on behalf of
        /// this participant's endpoints.
        data_locators: []Locator,
        /// The participant's own reachability check for user data, if it has
        /// one: what it is told of other participants' locators is filtered
        /// through it, as SEDP filters them (`reachableFor`).
        data_reachable: ?disc_iface.DataLocatorReachability = null,
        /// Heap-owned copy of the participant's USER_DATA.
        user_data: []u8 = &.{},
        writers: std.ArrayListUnmanaged(WriterAnnouncement),
        readers: std.ArrayListUnmanaged(ReaderAnnouncement),
        /// Endpoints prepared and not yet announced: `writers` and `readers`
        /// keep capacity for them on top of their items.
        reserved_writers: usize = 0,
        reserved_readers: usize = 0,

        /// Whether `other` is in this entry's domain: same domain ID and
        /// tag (RTPS 2.5 §8.5.5.1), as for participants discovered over RTPS.
        fn sameDomainAs(self: *const Entry, other: *const Entry) bool {
            return disc_iface.sameDomain(self.domain_id, self.domain_tag, other.domain_id, other.domain_tag);
        }

        fn deinit(self: *Entry, alloc: std.mem.Allocator) void {
            alloc.free(self.domain_tag);
            alloc.free(self.data_locators);
            alloc.free(self.user_data);
            for (self.writers.items) |*w| w.deinit(alloc);
            self.writers.deinit(alloc);
            for (self.readers.items) |*r| r.deinit(alloc);
            self.readers.deinit(alloc);
        }
    };

    pub fn init(alloc: std.mem.Allocator) !*DiscoveryBus {
        const self = try alloc.create(DiscoveryBus);
        self.* = .{
            .alloc = alloc,
            .mu = .{},
            .entries = .empty,
        };
        return self;
    }

    pub fn deinit(self: *DiscoveryBus) void {
        for (self.entries.items) |*e| e.deinit(self.alloc);
        self.entries.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    // ── Internal: called by DirectDiscovery vtable functions ─────────────────

    fn busStart(
        self: *DiscoveryBus,
        local: *const ParticipantAnnouncement,
        callbacks: *const Callbacks,
    ) !void {
        // Copy data locators — the announcement's slices are stack-allocated
        // in participant.zig:start() and freed after the call returns.
        const locs_copy = try self.alloc.dupe(Locator, local.default_unicast_locators);
        errdefer self.alloc.free(locs_copy);
        const user_data = try self.alloc.dupe(u8, local.user_data);
        errdefer self.alloc.free(user_data);
        const domain_tag = try self.alloc.dupe(u8, local.domain_tag);
        errdefer self.alloc.free(domain_tag);

        // Snapshot existing entries in the same domain before adding the new one.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var snapshots: [64]EntrySnapshot = undefined;
        var snap_count: usize = 0;
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (self.entries.items) |*e| {
                if (!disc_iface.sameDomain(e.domain_id, e.domain_tag, local.domain_id, local.domain_tag)) continue;
                if (snap_count < snapshots.len) {
                    snapshots[snap_count] = try EntrySnapshot.copy(e, arena.allocator(), .{ .writers = true, .readers = true });
                    snap_count += 1;
                }
            }
            try self.entries.append(self.alloc, .{
                .participant_guid = local.guid,
                .domain_id = local.domain_id,
                .domain_tag = domain_tag,
                .callbacks = callbacks.*,
                .data_locators = locs_copy,
                .data_reachable = local.data_reachable,
                .user_data = user_data,
                .writers = .empty,
                .readers = .empty,
            });
        }

        // Notify the new participant about all existing writers and readers.
        const new_callbacks = callbacks;
        for (snapshots[0..snap_count]) |snap| {
            const locs = reachableFor(arena.allocator(), local.data_reachable, snap.data_locators);
            // Participant-level notification.
            const pd = ParticipantData{
                .guid = snap.participant_guid,
                .domain_id = snap.domain_id,
                // Snapshots are of this domain only: the tag is the local one.
                .domain_tag = local.domain_tag,
                .name = "",
                .user_data = snap.user_data,
                .metatraffic_unicast_locators = &.{},
                .metatraffic_multicast_locators = &.{},
                .default_unicast_locators = locs,
                .default_multicast_locators = &.{},
                .lease_duration_ms = std.math.maxInt(u32),
                .builtin_endpoint_set = 0,
                .vendor_id = header_mod.VENDOR_ID,
            };
            new_callbacks.on_participant_discovered(new_callbacks.ctx, &pd);

            for (snap.writers) |w| {
                var wq = disc_adapter.writerDiscoveredData(w.qos, w.presentation);
                const wd = makeWriterData(&w, &wq, locs);
                new_callbacks.on_writer_discovered(new_callbacks.ctx, &wd);
            }
            for (snap.readers) |r| {
                var rq = disc_adapter.readerDiscoveredData(r.qos, r.presentation);
                const rd = makeReaderData(&r, &rq, locs);
                new_callbacks.on_reader_discovered(new_callbacks.ctx, &rd);
            }
        }

        // Notify all existing participants about the new participant.
        const new_pd = ParticipantData{
            .guid = local.guid,
            .domain_id = local.domain_id,
            .domain_tag = local.domain_tag,
            .name = local.name,
            .user_data = local.user_data,
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = locs_copy,
            .default_multicast_locators = &.{},
            .lease_duration_ms = local.lease_duration_ms,
            .builtin_endpoint_set = local.builtin_endpoint_set,
            .vendor_id = header_mod.VENDOR_ID,
        };
        for (snapshots[0..snap_count]) |snap| {
            var pd = new_pd;
            pd.default_unicast_locators = reachableFor(arena.allocator(), snap.data_reachable, locs_copy);
            snap.callbacks.on_participant_discovered(snap.callbacks.ctx, &pd);
        }
    }

    fn busStop(self: *DiscoveryBus, participant_guid: Guid) void {
        // Snapshot the entry's writers and readers + collect other entries' callbacks.
        var lost_writers: [64]WriterAnnouncement = undefined;
        var lost_readers: [64]ReaderAnnouncement = undefined;
        var lost_w_count: usize = 0;
        var lost_r_count: usize = 0;
        var other_entries: [64]EntrySnapshot = undefined;
        var other_count: usize = 0;

        self.mu.lock();
        for (self.entries.items, 0..) |*e, idx| {
            if (!e.participant_guid.eql(participant_guid)) continue;
            const n_w = @min(e.writers.items.len, lost_writers.len);
            @memcpy(lost_writers[0..n_w], e.writers.items[0..n_w]);
            lost_w_count = n_w;
            const n_r = @min(e.readers.items.len, lost_readers.len);
            @memcpy(lost_readers[0..n_r], e.readers.items[0..n_r]);
            lost_r_count = n_r;
            // Same-domain peers, chosen under the lock: an entry's tag is
            // its own, freed by its stop.
            other_count = self.sameDomainPeersLocked(e, &other_entries);
            var removed = self.entries.swapRemove(idx);
            // Only the lost endpoints' GUIDs are used below.
            removed.deinit(self.alloc);
            break;
        }
        self.mu.unlock();

        // Notify all remaining participants about lost endpoints.
        for (other_entries[0..other_count]) |snap| {
            for (lost_writers[0..lost_w_count]) |w| {
                snap.callbacks.on_writer_lost(snap.callbacks.ctx, w.guid);
            }
            for (lost_readers[0..lost_r_count]) |r| {
                snap.callbacks.on_reader_lost(snap.callbacks.ctx, r.guid);
            }
            snap.callbacks.on_participant_lost(snap.callbacks.ctx, participant_guid);
        }
    }

    const Kind = enum { writers, readers };

    /// Replaces participant `participant_guid`'s USER_DATA with `user_data`
    /// and tells the other participants, as an update of the participant.
    /// Fails changing nothing; out of memory telling them, it may miss some.
    fn busUpdateUserData(self: *DiscoveryBus, participant_guid: Guid, user_data: []const u8) !void {
        const owned = try self.alloc.dupe(u8, user_data);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var snapshots: [64]EntrySnapshot = undefined;
        var snap_count: usize = 0;
        var pd: ParticipantData = undefined;
        {
            self.mu.lock();
            defer self.mu.unlock();
            const e = self.findLocked(participant_guid) orelse {
                self.alloc.free(owned);
                return;
            };
            self.alloc.free(e.user_data);
            e.user_data = owned;
            pd = .{
                .guid = participant_guid,
                .domain_id = e.domain_id,
                .domain_tag = arena.allocator().dupe(u8, e.domain_tag) catch return,
                .name = "",
                .user_data = arena.allocator().dupe(u8, owned) catch return,
                .metatraffic_unicast_locators = &.{},
                .metatraffic_multicast_locators = &.{},
                .default_unicast_locators = arena.allocator().dupe(Locator, e.data_locators) catch return,
                .default_multicast_locators = &.{},
                .lease_duration_ms = std.math.maxInt(u32),
                .builtin_endpoint_set = 0,
                .vendor_id = header_mod.VENDOR_ID,
            };
            for (self.entries.items) |*peer| {
                if (peer == e or !e.sameDomainAs(peer)) continue;
                if (snap_count < snapshots.len) {
                    snapshots[snap_count] = EntrySnapshot.identity(peer);
                    snap_count += 1;
                }
            }
        }
        for (snapshots[0..snap_count]) |snap| {
            var for_peer = pd;
            for_peer.default_unicast_locators = reachableFor(arena.allocator(), snap.data_reachable, pd.default_unicast_locators);
            snap.callbacks.on_participant_discovered(snap.callbacks.ctx, &for_peer);
        }
    }

    /// Makes room in participant `participant_guid`'s entry for `n` endpoints
    /// of `kind`, announced later without allocating.
    fn busReserve(self: *DiscoveryBus, participant_guid: Guid, comptime kind: Kind, n: usize) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const e = self.findLocked(participant_guid) orelse return;
        const list = &@field(e, @tagName(kind));
        const reserved = &@field(e, "reserved_" ++ @tagName(kind));
        try list.ensureTotalCapacity(self.alloc, list.items.len + reserved.* + n);
        reserved.* += n;
    }

    /// Gives back room for `n` endpoints of `kind` never announced.
    fn busRelease(self: *DiscoveryBus, participant_guid: Guid, comptime kind: Kind, n: usize) void {
        self.mu.lock();
        defer self.mu.unlock();
        const e = self.findLocked(participant_guid) orelse return;
        @field(e, "reserved_" ++ @tagName(kind)) -= n;
    }

    /// Stores `owned` in its participant's entry, in the room `busReserve`
    /// made when `first` (otherwise in place of its earlier copy), and tells
    /// the other participants. Telling them needs copies, so out of memory
    /// it may miss some, which in-process delivery cannot repair.
    fn busAnnounceWriter(self: *DiscoveryBus, participant_guid: Guid, owned: WriterAnnouncement, first: bool) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var snapshots: [64]EntrySnapshot = undefined;
        var snap_count: usize = 0;
        var writer_data_locs: []const Locator = &.{};
        var own_callbacks: ?Callbacks = null;
        var own_reach: ?disc_iface.DataLocatorReachability = null;
        var info: ?WriterAnnouncement = null;

        {
            self.mu.lock();
            defer self.mu.unlock();
            const e = self.findLocked(participant_guid) orelse {
                var o = owned;
                o.deinit(self.alloc);
                return;
            };
            storeEndpoint(WriterAnnouncement, self.alloc, &e.writers, &e.reserved_writers, owned, first);
            // A copy to tell from: the stored one is the entry's.
            info = owned.clone(arena.allocator()) catch null;
            writer_data_locs = arena.allocator().dupe(Locator, e.data_locators) catch &.{};
            // A refresh tells it nothing new: the participant matches its
            // endpoint again against what it has discovered.
            if (first) own_callbacks = e.callbacks;
            own_reach = e.data_reachable;
            // Same-domain peers.
            for (self.entries.items) |*peer| {
                if (peer == e or !e.sameDomainAs(peer)) continue;
                if (snap_count < snapshots.len) {
                    snapshots[snap_count] = EntrySnapshot.copy(peer, arena.allocator(), .{ .writers = false, .readers = true }) catch continue;
                    snap_count += 1;
                }
            }
        }
        const ann = info orelse return;

        // Tell other participants about this new writer.
        var wq = disc_adapter.writerDiscoveredData(ann.qos, ann.presentation);
        for (snapshots[0..snap_count]) |snap| {
            const wd = makeWriterData(&ann, &wq, reachableFor(arena.allocator(), snap.data_reachable, writer_data_locs));
            snap.callbacks.on_writer_discovered(snap.callbacks.ctx, &wd);
        }
        // Tell the announcing participant about all existing readers on other
        // participants so it can add reader proxies to the new writer.
        if (own_callbacks) |cb| {
            for (snapshots[0..snap_count]) |snap| {
                const locs = reachableFor(arena.allocator(), own_reach, snap.data_locators);
                for (snap.readers) |r| {
                    var rq = disc_adapter.readerDiscoveredData(r.qos, r.presentation);
                    const rd = makeReaderData(&r, &rq, locs);
                    cb.on_reader_discovered(cb.ctx, &rd);
                }
            }
        }
    }

    fn busRetractWriter(self: *DiscoveryBus, participant_guid: Guid, guid: Guid) void {
        var snapshots: [64]EntrySnapshot = undefined;
        var snap_count: usize = 0;

        self.mu.lock();
        if (self.findLocked(participant_guid)) |e| {
            var i = e.writers.items.len;
            while (i > 0) {
                i -= 1;
                if (e.writers.items[i].guid.eql(guid)) {
                    var removed = e.writers.swapRemove(i);
                    removed.deinit(self.alloc);
                    break;
                }
            }
            snap_count = self.sameDomainPeersLocked(e, &snapshots);
        }
        self.mu.unlock();

        for (snapshots[0..snap_count]) |snap| {
            snap.callbacks.on_writer_lost(snap.callbacks.ctx, guid);
        }
    }

    /// `busAnnounceWriter`, for a reader.
    fn busAnnounceReader(self: *DiscoveryBus, participant_guid: Guid, owned: ReaderAnnouncement, first: bool) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var snapshots: [64]EntrySnapshot = undefined;
        var snap_count: usize = 0;
        var reader_data_locs: []const Locator = &.{};
        var own_callbacks: ?Callbacks = null;
        var own_reach: ?disc_iface.DataLocatorReachability = null;
        var info: ?ReaderAnnouncement = null;

        {
            self.mu.lock();
            defer self.mu.unlock();
            const e = self.findLocked(participant_guid) orelse {
                var o = owned;
                o.deinit(self.alloc);
                return;
            };
            storeEndpoint(ReaderAnnouncement, self.alloc, &e.readers, &e.reserved_readers, owned, first);
            info = owned.clone(arena.allocator()) catch null;
            reader_data_locs = arena.allocator().dupe(Locator, e.data_locators) catch &.{};
            // A refresh tells it nothing new: the participant matches its
            // endpoint again against what it has discovered.
            if (first) own_callbacks = e.callbacks;
            own_reach = e.data_reachable;
            for (self.entries.items) |*peer| {
                if (peer == e or !e.sameDomainAs(peer)) continue;
                if (snap_count < snapshots.len) {
                    snapshots[snap_count] = EntrySnapshot.copy(peer, arena.allocator(), .{ .writers = true, .readers = false }) catch continue;
                    snap_count += 1;
                }
            }
        }
        const ann = info orelse return;

        // Tell the announcing participant about all existing writers on other
        // participants FIRST so it has WriterProxies in place before the writer
        // side fires on_reader_discovered (which may trigger synchronous history
        // replay via MemoryTransport — the reader must pass isWriterMatched).
        if (own_callbacks) |cb| {
            for (snapshots[0..snap_count]) |snap| {
                const locs = reachableFor(arena.allocator(), own_reach, snap.data_locators);
                for (snap.writers) |w| {
                    var wq = disc_adapter.writerDiscoveredData(w.qos, w.presentation);
                    const wd = makeWriterData(&w, &wq, locs);
                    cb.on_writer_discovered(cb.ctx, &wd);
                }
            }
        }
        // Tell other participants about this new reader.
        var rq = disc_adapter.readerDiscoveredData(ann.qos, ann.presentation);
        for (snapshots[0..snap_count]) |snap| {
            const rd = makeReaderData(&ann, &rq, reachableFor(arena.allocator(), snap.data_reachable, reader_data_locs));
            snap.callbacks.on_reader_discovered(snap.callbacks.ctx, &rd);
        }
    }

    fn busRetractReader(self: *DiscoveryBus, participant_guid: Guid, guid: Guid) void {
        var snapshots: [64]EntrySnapshot = undefined;
        var snap_count: usize = 0;

        self.mu.lock();
        if (self.findLocked(participant_guid)) |e| {
            var i = e.readers.items.len;
            while (i > 0) {
                i -= 1;
                if (e.readers.items[i].guid.eql(guid)) {
                    var removed = e.readers.swapRemove(i);
                    removed.deinit(self.alloc);
                    break;
                }
            }
            snap_count = self.sameDomainPeersLocked(e, &snapshots);
        }
        self.mu.unlock();

        for (snapshots[0..snap_count]) |snap| {
            snap.callbacks.on_reader_lost(snap.callbacks.ctx, guid);
        }
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    /// Puts `owned` in `list` without allocating: in a reserved slot when
    /// `first`, else in place of the copy with its GUID.
    fn storeEndpoint(
        comptime T: type,
        alloc: std.mem.Allocator,
        list: *std.ArrayListUnmanaged(T),
        reserved: *usize,
        owned: T,
        first: bool,
    ) void {
        if (!first) for (list.items) |*item| {
            if (item.guid.eql(owned.guid)) {
                item.deinit(alloc);
                item.* = owned;
                return;
            }
        };
        reserved.* -= 1;
        list.appendAssumeCapacity(owned);
    }

    fn findLocked(self: *DiscoveryBus, participant_guid: Guid) ?*Entry {
        for (self.entries.items) |*e| {
            if (e.participant_guid.eql(participant_guid)) return e;
        }
        return null;
    }

    /// Identities of the entries other than `e` in `e`'s domain, as many as
    /// fit in `out`. Returns how many.
    fn sameDomainPeersLocked(self: *DiscoveryBus, e: *const Entry, out: []EntrySnapshot) usize {
        var n: usize = 0;
        for (self.entries.items) |*peer| {
            if (peer == e or !e.sameDomainAs(peer)) continue;
            if (n == out.len) break;
            out[n] = EntrySnapshot.identity(peer);
            n += 1;
        }
        return n;
    }

    /// An entry as a bus call uses it after releasing the bus lock, taken
    /// under the lock. A retract or stop on another thread may free the
    /// entry's own locators and announcements once the lock is released, so
    /// a snapshot never borrows them: `copy` puts its own copies in the
    /// call's arena, and `identity` takes none.
    const EntrySnapshot = struct {
        participant_guid: Guid,
        domain_id: u32,
        callbacks: Callbacks,
        data_reachable: ?disc_iface.DataLocatorReachability = null,
        data_locators: []const Locator = &.{},
        user_data: []const u8 = &.{},
        writers: []const WriterAnnouncement = &.{},
        readers: []const ReaderAnnouncement = &.{},

        fn identity(e: *const Entry) EntrySnapshot {
            return .{
                .participant_guid = e.participant_guid,
                .domain_id = e.domain_id,
                .callbacks = e.callbacks,
                .data_reachable = e.data_reachable,
            };
        }

        /// The endpoint lists a `copy` takes; the others stay empty.
        const Endpoints = struct { writers: bool, readers: bool };

        fn copy(e: *const Entry, arena: std.mem.Allocator, comptime endpoints: Endpoints) !EntrySnapshot {
            var snap = identity(e);
            snap.data_locators = try arena.dupe(Locator, e.data_locators);
            snap.user_data = try arena.dupe(u8, e.user_data);
            if (endpoints.writers) {
                const writers = try arena.alloc(WriterAnnouncement, e.writers.items.len);
                for (writers, e.writers.items) |*w, src| w.* = try src.clone(arena);
                snap.writers = writers;
            }
            if (endpoints.readers) {
                const readers = try arena.alloc(ReaderAnnouncement, e.readers.items.len);
                for (readers, e.readers.items) |*r, src| r.* = try src.clone(arena);
                snap.readers = readers;
            }
            return snap;
        }
    };
};

/// `locs`, another participant's data locators, as the participant with
/// `reach` is told them: those its data transport reaches, as SEDP filters a
/// remote participant's (sedp.zig's effectiveLocators). Without a check, all
/// but shared-memory locators: such a participant sends user data on its
/// discovery transport, which reaches none, and SEDP's filter through it
/// drops them (`filterReachableLocators`). Told one, it would prefer it to
/// the peer's network locators, and lose what it sends. In `arena`; none
/// when out of memory.
fn reachableFor(arena: std.mem.Allocator, reach: ?disc_iface.DataLocatorReachability, locs: []const Locator) []const Locator {
    if (reach) |r| return disc_iface.filterReachableLocatorsForData(arena, locs, r);
    for (locs, 0..) |loc, i| {
        if (loc != .shmem) continue;
        var out = std.ArrayList(Locator).initCapacity(arena, locs.len - 1) catch return &.{};
        out.appendSliceAssumeCapacity(locs[0..i]);
        for (locs[i + 1 ..]) |l| {
            if (l != .shmem) out.appendAssumeCapacity(l);
        }
        return out.items;
    }
    return locs;
}

/// The `WriterData` delivering `ann`, with `qos` its adapted QoS, which
/// takes the announcement's GROUP_DATA (borrowed).
fn makeWriterData(
    ann: *const WriterAnnouncement,
    qos: *disc_iface.DiscoveredWriterData,
    data_locs: []const Locator,
) WriterData {
    disc_adapter.setGroupData(qos, ann.group_data);
    disc_adapter.setTopicData(qos, ann.topic_data);
    return .{
        .guid = ann.guid,
        .participant_guid = ann.participant_guid,
        .topic_name = ann.topic_name,
        .type_name = ann.type_name,
        .qos = qos,
        .partition_names = ann.partition_names,
        .unicast_locators = data_locs,
        .multicast_locators = &.{},
        // TypeInformation, as SEDP delivers PID_TYPE_INFORMATION.
        .type_object = ann.type_info_cdr,
    };
}

/// As `makeWriterData`, for a reader.
fn makeReaderData(
    ann: *const ReaderAnnouncement,
    qos: *disc_iface.DiscoveredReaderData,
    data_locs: []const Locator,
) ReaderData {
    disc_adapter.setGroupData(qos, ann.group_data);
    disc_adapter.setTopicData(qos, ann.topic_data);
    return .{
        .guid = ann.guid,
        .participant_guid = ann.participant_guid,
        .topic_name = ann.topic_name,
        .type_name = ann.type_name,
        .qos = qos,
        .partition_names = ann.partition_names,
        .unicast_locators = data_locs,
        .multicast_locators = &.{},
        .type_object = ann.type_info_cdr,
        .type_consistency = disc_iface.TypeConsistency.ofReaderQos(&ann.qos),
    };
}

// ── DirectDiscovery ───────────────────────────────────────────────────────────

/// Per-participant discovery plugin backed by a shared DiscoveryBus.
/// Create via IntraProcessDelivery.newDiscovery() or DiscoveryBus directly.
/// Caller owns this object; call deinit() to free.
pub const DirectDiscovery = struct {
    alloc: std.mem.Allocator,
    bus: *DiscoveryBus,
    participant_guid: Guid,
    started: bool,
    mu: mutex_mod.Mutex = .{},
    /// Guarded by `mu`: the bus has this participant's entry, in which each
    /// prepared endpoint has room reserved.
    joined: bool = false,
    /// Guarded by `mu`: the local endpoints prepared and not yet retracted
    /// (docs/design/concurrency/architecture.md#local-endpoint-publication-announcement-and-disposal).
    writers: std.AutoHashMapUnmanaged(Guid, Prepared(WriterAnnouncement)) = .empty,
    readers: std.AutoHashMapUnmanaged(Guid, Prepared(ReaderAnnouncement)) = .empty,

    fn Prepared(comptime T: type) type {
        return struct {
            /// To store on the next announce, until stored.
            pending: ?T,
            /// Prepared to replace `pending`, until adopted or abandoned.
            staged: ?T = null,
            /// Room is reserved for it in the bus entry.
            slot: bool,
            announced: bool = false,
        };
    }

    pub fn init(alloc: std.mem.Allocator, bus: *DiscoveryBus) !*DirectDiscovery {
        const self = try alloc.create(DirectDiscovery);
        self.* = .{
            .alloc = alloc,
            .bus = bus,
            .participant_guid = Guid.unknown,
            .started = false,
        };
        return self;
    }

    pub fn deinit(self: *DirectDiscovery) void {
        inline for (.{ &self.writers, &self.readers }) |map| {
            var it = map.valueIterator();
            while (it.next()) |p| {
                if (p.pending) |*a| a.deinit(self.alloc);
                if (p.staged) |*a| a.deinit(self.alloc);
            }
            map.deinit(self.alloc);
        }
        self.mu.deinit();
        self.alloc.destroy(self);
    }

    pub fn toDiscovery(self: *DirectDiscovery) Discovery {
        return .{ .ctx = self, .vtable = &direct_vtable };
    }

    // ── Vtable implementations ────────────────────────────────────────────────

    fn vtStart(
        ctx: *anyopaque,
        local: *const ParticipantAnnouncement,
        callbacks: *const Callbacks,
    ) anyerror!void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        // Another participant's: one at a time.
        if (self.started) return error.AlreadyStarted;
        self.started = true;
        // The participant stops only what started.
        errdefer self.started = false;
        try self.bus.busStart(local, callbacks);
        errdefer self.bus.busStop(local.guid);
        try self.join(local.guid);
    }

    /// Reserves room in the new bus entry for what was prepared before it.
    fn join(self: *DirectDiscovery, participant_guid: Guid) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const n_w = unslotted(&self.writers);
        const n_r = unslotted(&self.readers);
        try self.bus.busReserve(participant_guid, .writers, n_w);
        errdefer self.bus.busRelease(participant_guid, .writers, n_w);
        try self.bus.busReserve(participant_guid, .readers, n_r);
        inline for (.{ &self.writers, &self.readers }) |map| {
            var it = map.valueIterator();
            while (it.next()) |p| p.slot = true;
        }
        self.participant_guid = participant_guid;
        self.joined = true;
    }

    fn unslotted(map: anytype) usize {
        var n: usize = 0;
        var it = map.valueIterator();
        while (it.next()) |p| n += @intFromBool(!p.slot);
        return n;
    }

    fn vtUpdateUserData(ctx: *anyopaque, user_data: []const u8) anyerror!void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        if (!self.started) return;
        try self.bus.busUpdateUserData(self.participant_guid, user_data);
    }

    fn vtStop(ctx: *anyopaque) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        if (self.started) {
            self.bus.busStop(self.participant_guid);
            self.mu.lock();
            defer self.mu.unlock();
            // Its room went with the entry.
            self.joined = false;
            inline for (.{ &self.writers, &self.readers }) |map| {
                var it = map.valueIterator();
                while (it.next()) |p| p.slot = false;
            }
            self.started = false;
        }
    }

    fn prepare(self: *DirectDiscovery, comptime kind: DiscoveryBus.Kind, info: anytype) !void {
        var owned = try info.clone(self.alloc);
        errdefer owned.deinit(self.alloc);
        self.mu.lock();
        defer self.mu.unlock();
        const map = &@field(self, @tagName(kind));
        const gop = try map.getOrPut(self.alloc, info.guid);
        if (gop.found_existing) {
            if (gop.value_ptr.staged) |*old| old.deinit(self.alloc);
            gop.value_ptr.staged = owned;
            return;
        }
        if (self.joined) self.bus.busReserve(self.participant_guid, kind, 1) catch |err| {
            map.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.value_ptr.* = .{ .pending = owned, .slot = self.joined };
    }

    fn adopt(self: *DirectDiscovery, comptime kind: DiscoveryBus.Kind, guid: Guid) void {
        self.mu.lock();
        defer self.mu.unlock();
        const p = @field(self, @tagName(kind)).getPtr(guid) orelse return;
        const staged = p.staged orelse return;
        if (p.pending) |*old| old.deinit(self.alloc);
        p.pending = staged;
        p.staged = null;
    }

    fn abandon(self: *DirectDiscovery, comptime kind: DiscoveryBus.Kind, guid: Guid) void {
        self.mu.lock();
        defer self.mu.unlock();
        const p = @field(self, @tagName(kind)).getPtr(guid) orelse return;
        if (p.staged) |*a| a.deinit(self.alloc);
        p.staged = null;
    }

    fn announce(self: *DirectDiscovery, comptime kind: DiscoveryBus.Kind, guid: Guid) void {
        const map = &@field(self, @tagName(kind));
        var first = false;
        var participant_guid = Guid.unknown;
        var owned = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            const p = map.getPtr(guid) orelse return;
            const a = p.pending orelse return;
            p.pending = null;
            // Not joined: there is no one to tell.
            if (!p.slot) break :blk a;
            first = !p.announced;
            p.announced = true;
            participant_guid = self.participant_guid;
            break :blk a;
        };
        if (participant_guid.eql(Guid.unknown)) return owned.deinit(self.alloc);
        switch (kind) {
            .writers => self.bus.busAnnounceWriter(participant_guid, owned, first),
            .readers => self.bus.busAnnounceReader(participant_guid, owned, first),
        }
    }

    fn retract(self: *DirectDiscovery, comptime kind: DiscoveryBus.Kind, guid: Guid) void {
        const map = &@field(self, @tagName(kind));
        var participant_guid = Guid.unknown;
        const kv = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            participant_guid = self.participant_guid;
            break :blk map.fetchRemove(guid);
        } orelse return;
        var p = kv.value;
        if (p.pending) |*a| a.deinit(self.alloc);
        if (p.staged) |*a| a.deinit(self.alloc);
        if (p.announced) switch (kind) {
            .writers => self.bus.busRetractWriter(participant_guid, guid),
            .readers => self.bus.busRetractReader(participant_guid, guid),
        } else if (p.slot) self.bus.busRelease(participant_guid, kind, 1);
    }

    fn vtPrepareWriter(ctx: *anyopaque, info: *const WriterAnnouncement) anyerror!void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        try self.prepare(.writers, info);
    }

    fn vtAdoptWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.adopt(.writers, guid);
    }

    fn vtAbandonWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.abandon(.writers, guid);
    }

    fn vtAnnounceWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.announce(.writers, guid);
    }

    fn vtRetractWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.retract(.writers, guid);
    }

    fn vtPrepareReader(ctx: *anyopaque, info: *const ReaderAnnouncement) anyerror!void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        try self.prepare(.readers, info);
    }

    fn vtAdoptReader(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.adopt(.readers, guid);
    }

    fn vtAbandonReader(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.abandon(.readers, guid);
    }

    fn vtAnnounceReader(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.announce(.readers, guid);
    }

    fn vtRetractReader(ctx: *anyopaque, guid: Guid) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.retract(.readers, guid);
    }

    fn vtDeinit(ctx: *anyopaque) void {
        const self: *DirectDiscovery = @ptrCast(@alignCast(ctx));
        self.deinit();
    }
};

const direct_vtable = Discovery.Vtable{
    .start = DirectDiscovery.vtStart,
    .stop = DirectDiscovery.vtStop,
    .prepare_writer = DirectDiscovery.vtPrepareWriter,
    .adopt_writer = DirectDiscovery.vtAdoptWriter,
    .abandon_writer = DirectDiscovery.vtAbandonWriter,
    .announce_writer = DirectDiscovery.vtAnnounceWriter,
    .retract_writer = DirectDiscovery.vtRetractWriter,
    .prepare_reader = DirectDiscovery.vtPrepareReader,
    .adopt_reader = DirectDiscovery.vtAdoptReader,
    .abandon_reader = DirectDiscovery.vtAbandonReader,
    .announce_reader = DirectDiscovery.vtAnnounceReader,
    .retract_reader = DirectDiscovery.vtRetractReader,
    .deinit = DirectDiscovery.vtDeinit,
    .update_user_data = DirectDiscovery.vtUpdateUserData,
    // DirectDiscovery bypasses the wire entirely (see the module doc comment
    // at the top of this file) -- WLP has nothing to drive here.
    .wlp_tick = noopWlpTick,
};

fn noopWlpTick(_: *anyopaque, _: i64, _: disc_iface.WlpTickInfo) void {}

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;
const guid_mod = @import("../rtps/guid.zig");

/// Prepares and commits a local writer's announcement.
fn announceWriterNow(d: Discovery, ann: *const WriterAnnouncement) !void {
    try d.prepareWriter(ann);
    d.announceWriter(ann.guid);
}

/// Prepares and commits a local reader's announcement.
fn announceReaderNow(d: Discovery, ann: *const ReaderAnnouncement) !void {
    try d.prepareReader(ann);
    d.announceReader(ann.guid);
}

fn makeGuid(prefix_byte: u8) guid_mod.Guid {
    var bytes: [12]u8 = std.mem.zeroes([12]u8);
    bytes[0] = prefix_byte;
    return .{
        .prefix = .{ .bytes = bytes },
        .entity_id = .{ .entity_key = .{ 0, 0, 0 }, .entity_kind = 1 },
    };
}

fn makeWriterGuid(prefix_byte: u8, key: u8) guid_mod.Guid {
    var bytes: [12]u8 = std.mem.zeroes([12]u8);
    bytes[0] = prefix_byte;
    return .{
        .prefix = .{ .bytes = bytes },
        .entity_id = .{ .entity_key = .{ key, 0, 0 }, .entity_kind = 2 },
    };
}

fn makeReaderGuid(prefix_byte: u8, key: u8) guid_mod.Guid {
    var bytes: [12]u8 = std.mem.zeroes([12]u8);
    bytes[0] = prefix_byte;
    return .{
        .prefix = .{ .bytes = bytes },
        .entity_id = .{ .entity_key = .{ key, 0, 0 }, .entity_kind = 4 },
    };
}

const TestCallbacks = struct {
    alloc: std.mem.Allocator,
    writers_discovered: std.ArrayListUnmanaged(Guid),
    readers_discovered: std.ArrayListUnmanaged(Guid),
    writers_lost: std.ArrayListUnmanaged(Guid),
    readers_lost: std.ArrayListUnmanaged(Guid),
    participants_discovered: usize = 0,
    participants_lost: usize = 0,
    /// The domain tag of the last participant discovered.
    last_domain_tag: [8]u8 = undefined,
    last_domain_tag_len: usize = 0,
    /// The TypeInformation of the last writer and reader discovered.
    last_type_info: [8]u8 = undefined,
    last_type_info_len: usize = 0,

    fn keepTypeInfo(self: *TestCallbacks, type_info: []const u8) void {
        self.last_type_info_len = @min(type_info.len, self.last_type_info.len);
        @memcpy(self.last_type_info[0..self.last_type_info_len], type_info[0..self.last_type_info_len]);
    }

    fn init(alloc: std.mem.Allocator) TestCallbacks {
        return .{
            .alloc = alloc,
            .writers_discovered = .empty,
            .readers_discovered = .empty,
            .writers_lost = .empty,
            .readers_lost = .empty,
        };
    }

    fn deinit(self: *TestCallbacks) void {
        self.writers_discovered.deinit(self.alloc);
        self.readers_discovered.deinit(self.alloc);
        self.writers_lost.deinit(self.alloc);
        self.readers_lost.deinit(self.alloc);
    }

    fn callbacks(self: *TestCallbacks) Callbacks {
        return .{
            .ctx = self,
            .on_participant_discovered = onPart,
            .on_participant_lost = onPartLost,
            .on_writer_discovered = onWriterDisc,
            .on_writer_lost = onWriterLost,
            .on_reader_discovered = onReaderDisc,
            .on_reader_lost = onReaderLost,
            .on_wlp_alive = onWlpAlive,
        };
    }

    fn onWlpAlive(_: *anyopaque, _: disc_iface.GuidPrefix, _: u8) void {}

    fn onPart(ctx: *anyopaque, data: *const ParticipantData) void {
        const self: *TestCallbacks = @ptrCast(@alignCast(ctx));
        self.participants_discovered += 1;
        self.last_domain_tag_len = @min(data.domain_tag.len, self.last_domain_tag.len);
        @memcpy(self.last_domain_tag[0..self.last_domain_tag_len], data.domain_tag[0..self.last_domain_tag_len]);
    }
    fn onPartLost(ctx: *anyopaque, _: Guid) void {
        const self: *TestCallbacks = @ptrCast(@alignCast(ctx));
        self.participants_lost += 1;
    }

    fn onWriterDisc(ctx: *anyopaque, data: *const WriterData) void {
        const self: *TestCallbacks = @ptrCast(@alignCast(ctx));
        self.writers_discovered.append(self.alloc, data.guid) catch {};
        self.keepTypeInfo(data.type_object);
    }

    fn onWriterLost(ctx: *anyopaque, guid: Guid) void {
        const self: *TestCallbacks = @ptrCast(@alignCast(ctx));
        self.writers_lost.append(self.alloc, guid) catch {};
    }

    fn onReaderDisc(ctx: *anyopaque, data: *const ReaderData) void {
        const self: *TestCallbacks = @ptrCast(@alignCast(ctx));
        self.readers_discovered.append(self.alloc, data.guid) catch {};
        self.keepTypeInfo(data.type_object);
    }

    fn onReaderLost(ctx: *anyopaque, guid: Guid) void {
        const self: *TestCallbacks = @ptrCast(@alignCast(ctx));
        self.readers_lost.append(self.alloc, guid) catch {};
    }
};

/// Keeps the data locators of the last participant, writer and reader it is
/// told of.
const LocatorCallbacks = struct {
    participant: [4]Locator = undefined,
    participant_n: usize = 0,
    writer: [4]Locator = undefined,
    writer_n: usize = 0,
    reader: [4]Locator = undefined,
    reader_n: usize = 0,

    fn keep(into: *[4]Locator, n: *usize, locs: []const Locator) void {
        n.* = @min(locs.len, into.len);
        @memcpy(into[0..n.*], locs[0..n.*]);
    }

    fn onPart(ctx: *anyopaque, data: *const ParticipantData) void {
        const self: *LocatorCallbacks = @ptrCast(@alignCast(ctx));
        keep(&self.participant, &self.participant_n, data.default_unicast_locators);
    }
    fn onWriter(ctx: *anyopaque, data: *const WriterData) void {
        const self: *LocatorCallbacks = @ptrCast(@alignCast(ctx));
        keep(&self.writer, &self.writer_n, data.unicast_locators);
    }
    fn onReader(ctx: *anyopaque, data: *const ReaderData) void {
        const self: *LocatorCallbacks = @ptrCast(@alignCast(ctx));
        keep(&self.reader, &self.reader_n, data.unicast_locators);
    }
    fn onLost(_: *anyopaque, _: Guid) void {}
    fn onWlpAlive(_: *anyopaque, _: disc_iface.GuidPrefix, _: u8) void {}

    fn callbacks(self: *LocatorCallbacks) Callbacks {
        return .{
            .ctx = self,
            .on_participant_discovered = onPart,
            .on_participant_lost = onLost,
            .on_writer_discovered = onWriter,
            .on_writer_lost = onLost,
            .on_reader_discovered = onReader,
            .on_reader_lost = onLost,
            .on_wlp_alive = onWlpAlive,
        };
    }
};

test "a participant is told only the locators it reaches, by its own check or else as its discovery transport reaches them, as SEDP would tell it" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();
    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();

    // p2 reaches no shared-memory locator by its own check. p1 has none, so
    // reaches what its discovery transport (UDP) does: no shared memory
    // either.
    const NoShmem = struct {
        fn canReach(_: *anyopaque, loc: *const Locator) bool {
            return loc.* != .shmem;
        }
    };
    var dummy: u8 = 0;
    const shm1: Locator = .{ .shmem = .{ .host = 1, .key = 1, .version = 1 } };
    const shm2: Locator = .{ .shmem = .{ .host = 1, .key = 2, .version = 1 } };
    const udp1 = Locator.udp4(.{ 10, 0, 0, 1 }, 7411);
    const udp2 = Locator.udp4(.{ 10, 0, 0, 2 }, 7411);
    const locs1 = [_]Locator{ shm1, udp1 };
    const locs2 = [_]Locator{ shm2, udp2 };
    var cb1: LocatorCallbacks = .{};
    var cb2: LocatorCallbacks = .{};
    var cbs1 = cb1.callbacks();
    var cbs2 = cb2.callbacks();
    var ann: ParticipantAnnouncement = .{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "p1",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &locs1,
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    try disc1.toDiscovery().start(&ann, &cbs1);
    ann.guid = makeGuid(2);
    ann.name = "p2";
    ann.default_unicast_locators = &locs2;
    ann.data_reachable = .{ .ctx = &dummy, .can_reach = NoShmem.canReach };
    try disc2.toDiscovery().start(&ann, &cbs2);
    // Each learns of the other when p2 starts.
    try testing.expectEqualSlices(Locator, &.{udp1}, cb2.participant[0..cb2.participant_n]);
    try testing.expectEqualSlices(Locator, &.{udp2}, cb1.participant[0..cb1.participant_n]);

    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = makeWriterGuid(1, 1),
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "U",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try testing.expectEqualSlices(Locator, &.{udp1}, cb2.writer[0..cb2.writer_n]);

    cb2.writer_n = 0;
    try announceReaderNow(disc2.toDiscovery(), &ReaderAnnouncement{
        .guid = makeReaderGuid(2, 1),
        .participant_guid = makeGuid(2),
        .topic_name = "T",
        .type_name = "U",
        .qos = .{},
        .type_info_cdr = &.{},
    });
    // p2's new reader learns of p1's writer through p2's check; p1 learns of
    // the reader as UDP reaches it.
    try testing.expectEqualSlices(Locator, &.{udp1}, cb2.writer[0..cb2.writer_n]);
    try testing.expectEqualSlices(Locator, &.{udp2}, cb1.reader[0..cb1.reader_n]);

    try disc2.toDiscovery().updateUserData("hello");
    try testing.expectEqualSlices(Locator, &.{udp2}, cb1.participant[0..cb1.participant_n]);
    try disc1.toDiscovery().updateUserData("hello");
    try testing.expectEqualSlices(Locator, &.{udp1}, cb2.participant[0..cb2.participant_n]);
}

test "announce writer notifies other participant immediately" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();

    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();

    var cb1 = TestCallbacks.init(alloc);
    defer cb1.deinit();
    var cb2 = TestCallbacks.init(alloc);
    defer cb2.deinit();

    const ann1 = ParticipantAnnouncement{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "p1",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    const ann2 = ParticipantAnnouncement{
        .guid = makeGuid(2),
        .domain_id = 0,
        .name = "p2",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };

    var cbs1 = cb1.callbacks();
    var cbs2 = cb2.callbacks();
    try disc1.toDiscovery().start(&ann1, &cbs1);
    try disc2.toDiscovery().start(&ann2, &cbs2);

    const writer_guid = makeWriterGuid(1, 1);
    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = writer_guid,
        .participant_guid = makeGuid(1),
        .topic_name = "TestTopic",
        .type_name = "TestType",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = "winfo",
    });

    // cb2 should have received on_writer_discovered synchronously, with the
    // writer's TypeInformation, as SEDP delivers it.
    try testing.expectEqual(@as(usize, 1), cb2.writers_discovered.items.len);
    try testing.expect(cb2.writers_discovered.items[0].eql(writer_guid));
    try testing.expectEqualStrings("winfo", cb2.last_type_info[0..cb2.last_type_info_len]);

    // A reader's too.
    try announceReaderNow(disc2.toDiscovery(), &ReaderAnnouncement{
        .guid = makeReaderGuid(2, 1),
        .participant_guid = makeGuid(2),
        .topic_name = "TestTopic",
        .type_name = "TestType",
        .qos = .{},
        .type_info_cdr = "rinfo",
    });
    try testing.expectEqual(@as(usize, 1), cb1.readers_discovered.items.len);
    try testing.expectEqualStrings("rinfo", cb1.last_type_info[0..cb1.last_type_info_len]);
    // cb1 (the announcing participant) should not see its own writer.
    try testing.expectEqual(@as(usize, 0), cb1.writers_discovered.items.len);
}

test "late joiner receives existing writers and readers" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();

    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();

    var cb1 = TestCallbacks.init(alloc);
    defer cb1.deinit();
    var cb2 = TestCallbacks.init(alloc);
    defer cb2.deinit();

    const ann1 = ParticipantAnnouncement{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "p1",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    var cbs1 = cb1.callbacks();
    try disc1.toDiscovery().start(&ann1, &cbs1);

    // Announce writer on disc1 BEFORE disc2 joins.
    const writer_guid = makeWriterGuid(1, 1);
    const reader_guid = makeReaderGuid(1, 1);
    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = writer_guid,
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try announceReaderNow(disc1.toDiscovery(), &ReaderAnnouncement{
        .guid = reader_guid,
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_info_cdr = &.{},
    });

    // Now disc2 joins — should immediately learn about the existing endpoints.
    const ann2 = ParticipantAnnouncement{
        .guid = makeGuid(2),
        .domain_id = 0,
        .name = "p2",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    var cbs2 = cb2.callbacks();
    try disc2.toDiscovery().start(&ann2, &cbs2);

    try testing.expectEqual(@as(usize, 1), cb2.writers_discovered.items.len);
    try testing.expect(cb2.writers_discovered.items[0].eql(writer_guid));
    try testing.expectEqual(@as(usize, 1), cb2.readers_discovered.items.len);
    try testing.expect(cb2.readers_discovered.items[0].eql(reader_guid));
}

test "retract writer fires on_writer_lost on peers" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();

    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();

    var cb1 = TestCallbacks.init(alloc);
    defer cb1.deinit();
    var cb2 = TestCallbacks.init(alloc);
    defer cb2.deinit();

    const ann1 = ParticipantAnnouncement{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    const ann2 = ParticipantAnnouncement{
        .guid = makeGuid(2),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    var cbs1 = cb1.callbacks();
    var cbs2 = cb2.callbacks();
    try disc1.toDiscovery().start(&ann1, &cbs1);
    try disc2.toDiscovery().start(&ann2, &cbs2);

    const writer_guid = makeWriterGuid(1, 1);
    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = writer_guid,
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try testing.expectEqual(@as(usize, 1), cb2.writers_discovered.items.len);

    disc1.toDiscovery().retractWriter(writer_guid);
    try testing.expectEqual(@as(usize, 1), cb2.writers_lost.items.len);
    try testing.expect(cb2.writers_lost.items[0].eql(writer_guid));
}

test "participants with different domain tags do not discover each other" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();

    // a1 and a2 share tag "a"; b is on the same domain ID with tag "b".
    var discs: [3]*DirectDiscovery = undefined;
    var cbs: [3]TestCallbacks = undefined;
    var regs: [3]Callbacks = undefined;
    const tags = [_][]const u8{ "a", "b", "a" };
    for (0..3) |i| {
        discs[i] = try DirectDiscovery.init(alloc, bus);
        cbs[i] = TestCallbacks.init(alloc);
    }
    defer for (0..3) |i| {
        discs[i].deinit();
        cbs[i].deinit();
    };
    for (0..3) |i| {
        regs[i] = cbs[i].callbacks();
        // The tag is the bus's to copy: this one goes before the bus is done.
        var tag_buf: [1]u8 = undefined;
        @memcpy(&tag_buf, tags[i]);
        try discs[i].toDiscovery().start(&.{
            .guid = makeGuid(@intCast(i + 1)),
            .domain_id = 0,
            .domain_tag = &tag_buf,
            .name = "",
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &.{},
            .default_multicast_locators = &.{},
            .lease_duration_ms = 30000,
            .builtin_endpoint_set = 0,
        }, &regs[i]);
        tag_buf = .{'z'};
    }
    const a1 = &cbs[0];
    const b = &cbs[1];
    const a2 = &cbs[2];
    try testing.expectEqual(@as(usize, 1), a1.participants_discovered);
    try testing.expectEqual(@as(usize, 1), a2.participants_discovered);
    try testing.expectEqualStrings("a", a1.last_domain_tag[0..a1.last_domain_tag_len]);
    try testing.expectEqualStrings("a", a2.last_domain_tag[0..a2.last_domain_tag_len]);
    try testing.expectEqual(@as(usize, 0), b.participants_discovered);

    const writer_guid = makeWriterGuid(1, 1);
    try announceWriterNow(discs[0].toDiscovery(), &WriterAnnouncement{
        .guid = writer_guid,
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try testing.expectEqual(@as(usize, 1), a2.writers_discovered.items.len);
    try testing.expectEqual(@as(usize, 0), b.writers_discovered.items.len);
    const b_reader = makeReaderGuid(2, 1);
    try announceReaderNow(discs[1].toDiscovery(), &ReaderAnnouncement{
        .guid = b_reader,
        .participant_guid = makeGuid(2),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_info_cdr = &.{},
    });
    const a2_reader = makeReaderGuid(3, 1);
    try announceReaderNow(discs[2].toDiscovery(), &ReaderAnnouncement{
        .guid = a2_reader,
        .participant_guid = makeGuid(3),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_info_cdr = &.{},
    });
    // a2's reader is told of a1's writer again; b's is told of nothing.
    for (a2.writers_discovered.items) |g| try testing.expect(g.eql(writer_guid));
    try testing.expectEqual(@as(usize, 0), b.writers_discovered.items.len);
    try testing.expectEqual(@as(usize, 1), a1.readers_discovered.items.len);
    try testing.expect(a1.readers_discovered.items[0].eql(a2_reader));

    try discs[0].toDiscovery().updateUserData("u");
    try testing.expectEqual(@as(usize, 2), a2.participants_discovered);
    try testing.expectEqual(@as(usize, 0), b.participants_discovered);

    discs[0].toDiscovery().retractWriter(writer_guid);
    discs[2].toDiscovery().retractReader(a2_reader);
    discs[1].toDiscovery().retractReader(b_reader);
    try testing.expectEqual(@as(usize, 1), a2.writers_lost.items.len);
    try testing.expectEqual(@as(usize, 1), a1.readers_lost.items.len);
    try testing.expect(a1.readers_lost.items[0].eql(a2_reader));
    try testing.expectEqual(@as(usize, 0), b.writers_lost.items.len);

    discs[0].toDiscovery().stop();
    discs[1].toDiscovery().stop();
    try testing.expectEqual(@as(usize, 1), a2.participants_lost);
    try testing.expectEqual(@as(usize, 0), b.participants_lost);
    try testing.expectEqual(@as(usize, 0), a1.participants_lost);
    discs[2].toDiscovery().stop();
}

test "participants on different domains do not discover each other" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();

    const disc0 = try DirectDiscovery.init(alloc, bus);
    defer disc0.deinit();
    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();

    var cb0 = TestCallbacks.init(alloc);
    defer cb0.deinit();
    var cb1 = TestCallbacks.init(alloc);
    defer cb1.deinit();

    // disc0 on domain 0, disc1 on domain 1.
    const ann0 = ParticipantAnnouncement{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    const ann1 = ParticipantAnnouncement{
        .guid = makeGuid(2),
        .domain_id = 1,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    var cbs0 = cb0.callbacks();
    var cbs1 = cb1.callbacks();
    try disc0.toDiscovery().start(&ann0, &cbs0);
    try disc1.toDiscovery().start(&ann1, &cbs1);

    // Writer on domain 0 — domain-1 participant must not see it.
    const writer_guid = makeWriterGuid(1, 1);
    try announceWriterNow(disc0.toDiscovery(), &WriterAnnouncement{
        .guid = writer_guid,
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try testing.expectEqual(@as(usize, 0), cb1.writers_discovered.items.len);

    // Reader on domain 1 — domain-0 participant must not see it.
    const reader_guid = makeReaderGuid(2, 1);
    try announceReaderNow(disc1.toDiscovery(), &ReaderAnnouncement{
        .guid = reader_guid,
        .participant_guid = makeGuid(2),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_info_cdr = &.{},
    });
    try testing.expectEqual(@as(usize, 0), cb0.readers_discovered.items.len);

    // Retract — should not fire on the cross-domain participant.
    disc0.toDiscovery().retractWriter(writer_guid);
    try testing.expectEqual(@as(usize, 0), cb1.writers_lost.items.len);

    disc1.toDiscovery().retractReader(reader_guid);
    try testing.expectEqual(@as(usize, 0), cb0.readers_lost.items.len);

    // Stop — cross-domain participant must not see the lost events.
    disc0.toDiscovery().stop();
    try testing.expectEqual(@as(usize, 0), cb1.writers_lost.items.len);
    try testing.expectEqual(@as(usize, 0), cb1.readers_lost.items.len);
}

test "a plugin serving a participant refuses another's start, and serves the next once stopped" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();
    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();
    var cb1 = TestCallbacks.init(alloc);
    defer cb1.deinit();
    var cb2 = TestCallbacks.init(alloc);
    defer cb2.deinit();
    var cbs1 = cb1.callbacks();
    var cbs2 = cb2.callbacks();

    var anns: [3]ParticipantAnnouncement = undefined;
    for (&anns, 1..) |*a, i| a.* = .{
        .guid = makeGuid(@intCast(i)),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    try disc2.toDiscovery().start(&anns[1], &cbs2);
    try disc1.toDiscovery().start(&anns[0], &cbs1);
    try testing.expectError(error.AlreadyStarted, disc1.toDiscovery().start(&anns[2], &cbs1));

    // Still the first participant's: its writer reaches the peer.
    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = makeWriterGuid(1, 1),
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try testing.expectEqual(@as(usize, 1), cb2.writers_discovered.items.len);

    disc1.toDiscovery().stop();
    try disc1.toDiscovery().start(&anns[2], &cbs1);
    disc1.toDiscovery().stop();
    disc2.toDiscovery().stop();
}

test "stop retracts all local endpoints from peers" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();

    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();

    var cb1 = TestCallbacks.init(alloc);
    defer cb1.deinit();
    var cb2 = TestCallbacks.init(alloc);
    defer cb2.deinit();

    const ann1 = ParticipantAnnouncement{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    const ann2 = ParticipantAnnouncement{
        .guid = makeGuid(2),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    var cbs1 = cb1.callbacks();
    var cbs2 = cb2.callbacks();
    try disc1.toDiscovery().start(&ann1, &cbs1);
    try disc2.toDiscovery().start(&ann2, &cbs2);

    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = makeWriterGuid(1, 1),
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try announceReaderNow(disc1.toDiscovery(), &ReaderAnnouncement{
        .guid = makeReaderGuid(1, 1),
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_info_cdr = &.{},
    });

    disc1.toDiscovery().stop();

    try testing.expectEqual(@as(usize, 1), cb2.writers_lost.items.len);
    try testing.expectEqual(@as(usize, 1), cb2.readers_lost.items.len);
}

test "a peer's reader retracted from an announcement's callback is still reported from the call's own copy" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();
    const disc1 = try DirectDiscovery.init(alloc, bus);
    defer disc1.deinit();
    const disc2 = try DirectDiscovery.init(alloc, bus);
    defer disc2.deinit();

    // Once armed, participant 1's first on_reader_discovered retracts
    // participant 2's second reader, so the bus frees its copy while the
    // announcement that reported the first is still reporting the rest.
    const Probe = struct {
        disc2: *DirectDiscovery,
        retract: Guid,
        armed: bool = false,
        topics: [2][8]u8 = undefined,
        lens: [2]usize = .{ 0, 0 },
        n: usize = 0,

        fn onReaderDisc(ctx: *anyopaque, data: *const ReaderData) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.armed) return;
            if (self.n < 2) {
                const len = @min(data.topic_name.len, 8);
                @memcpy(self.topics[self.n][0..len], data.topic_name[0..len]);
                self.lens[self.n] = len;
            }
            self.n += 1;
            if (self.n == 1) self.disc2.toDiscovery().retractReader(self.retract);
        }
        fn onPart(_: *anyopaque, _: *const ParticipantData) void {}
        fn onWriterDisc(_: *anyopaque, _: *const WriterData) void {}
        fn onLost(_: *anyopaque, _: Guid) void {}
    };
    var probe = Probe{ .disc2 = disc2, .retract = makeReaderGuid(2, 2) };
    var cbs1 = Callbacks{
        .ctx = &probe,
        .on_participant_discovered = Probe.onPart,
        .on_participant_lost = Probe.onLost,
        .on_writer_discovered = Probe.onWriterDisc,
        .on_writer_lost = Probe.onLost,
        .on_reader_discovered = Probe.onReaderDisc,
        .on_reader_lost = Probe.onLost,
        .on_wlp_alive = TestCallbacks.onWlpAlive,
    };
    var cb2 = TestCallbacks.init(alloc);
    defer cb2.deinit();
    var cbs2 = cb2.callbacks();
    const ann = ParticipantAnnouncement{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    try disc1.toDiscovery().start(&ann, &cbs1);
    var ann2 = ann;
    ann2.guid = makeGuid(2);
    try disc2.toDiscovery().start(&ann2, &cbs2);

    for ([_][]const u8{ "TopicA", "TopicB" }, 1..) |topic, key| {
        try announceReaderNow(disc2.toDiscovery(), &ReaderAnnouncement{
            .guid = makeReaderGuid(2, @intCast(key)),
            .participant_guid = makeGuid(2),
            .topic_name = topic,
            .type_name = "M",
            .qos = .{},
            .partition_names = &.{"P"},
            .type_info_cdr = &.{},
        });
    }

    probe.armed = true;
    try announceWriterNow(disc1.toDiscovery(), &WriterAnnouncement{
        .guid = makeWriterGuid(1, 1),
        .participant_guid = makeGuid(1),
        .topic_name = "TopicA",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });

    try testing.expectEqual(@as(usize, 2), probe.n);
    try testing.expectEqualStrings("TopicA", probe.topics[0][0..probe.lens[0]]);
    try testing.expectEqualStrings("TopicB", probe.topics[1][0..probe.lens[1]]);
}

test "an announcement's snapshot copies only the peer endpoint list it reports" {
    const alloc = testing.allocator;
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();
    const disc = try DirectDiscovery.init(alloc, bus);
    defer disc.deinit();

    var cb = TestCallbacks.init(alloc);
    defer cb.deinit();
    var cbs = cb.callbacks();
    const ann = ParticipantAnnouncement{
        .guid = makeGuid(2),
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    };
    try disc.toDiscovery().start(&ann, &cbs);
    try announceWriterNow(disc.toDiscovery(), &WriterAnnouncement{
        .guid = makeWriterGuid(2, 1),
        .participant_guid = makeGuid(2),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    try announceReaderNow(disc.toDiscovery(), &ReaderAnnouncement{
        .guid = makeReaderGuid(2, 1),
        .participant_guid = makeGuid(2),
        .topic_name = "T",
        .type_name = "M",
        .qos = .{},
        .type_info_cdr = &.{},
    });

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    bus.mu.lock();
    defer bus.mu.unlock();
    const e = bus.findLocked(makeGuid(2)).?;
    // As busAnnounceWriter takes it: the peer's readers only.
    const for_writer = try DiscoveryBus.EntrySnapshot.copy(e, arena.allocator(), .{ .writers = false, .readers = true });
    try testing.expectEqual(@as(usize, 0), for_writer.writers.len);
    try testing.expectEqual(@as(usize, 1), for_writer.readers.len);
    // As busAnnounceReader takes it: the peer's writers only.
    const for_reader = try DiscoveryBus.EntrySnapshot.copy(e, arena.allocator(), .{ .writers = true, .readers = false });
    try testing.expectEqual(@as(usize, 1), for_reader.writers.len);
    try testing.expectEqual(@as(usize, 0), for_reader.readers.len);
}

test "a prepared writer is stored and removed with no memory left, prepared before or after the start" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();
    const bus = try DiscoveryBus.init(alloc);
    defer bus.deinit();
    const disc = try DirectDiscovery.init(alloc, bus);
    defer disc.deinit();
    var cb = TestCallbacks.init(testing.allocator);
    defer cb.deinit();
    var cbs = cb.callbacks();

    const before = makeWriterGuid(1, 1);
    const after = makeWriterGuid(1, 2);
    const ann = WriterAnnouncement{
        .guid = before,
        .participant_guid = makeGuid(1),
        .topic_name = "T",
        .type_name = "TT",
        .qos = .{},
        .partition_names = &.{"p"},
        .type_object = &.{},
        .type_info_cdr = &.{},
    };
    try disc.toDiscovery().prepareWriter(&ann);
    try disc.toDiscovery().start(&.{
        .guid = makeGuid(1),
        .domain_id = 0,
        .name = "p1",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30000,
        .builtin_endpoint_set = 0,
    }, &cbs);
    defer disc.toDiscovery().stop();
    var later = ann;
    later.guid = after;
    try disc.toDiscovery().prepareWriter(&later);

    // Every allocation fails from here.
    failing.fail_index = failing.alloc_index;
    const e = bus.findLocked(makeGuid(1)).?;
    disc.toDiscovery().announceWriter(before);
    disc.toDiscovery().announceWriter(after);
    try testing.expectEqual(@as(usize, 2), e.writers.items.len);
    disc.toDiscovery().retractWriter(before);
    disc.toDiscovery().retractWriter(after);
    try testing.expectEqual(@as(usize, 0), e.writers.items.len);
    try testing.expectEqual(@as(usize, 0), e.reserved_writers);
}
