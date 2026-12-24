//! Between discovery's sources and the participant (docs/design/broker/
//! coexistence.md "One graph, separately retained evidence"): direct SPDP
//! and SEDP report through the gate's callbacks, the broker's view through
//! `broker`, and the participant hears one reconciled account of each remote
//! entity, as `evidence.Table` decides it.
//!
//! Evidence counts only once admitted. Admission is per source
//! (`Authorizer`): today all of it, as it arrives; authentication and
//! permissions decide it here, for direct and broker evidence alike. A
//! broker endpoint record is admitted, too, only if it can be delivered:
//! while its participant is installed.
//!
//! A participant known only through the broker is told to the participant
//! with the locators its record announces; SPDP and SEDP do not learn it,
//! so no direct discovery traffic starts toward it. WLP and TypeLookup use
//! the installed metatraffic locators directly. User endpoints fall back
//! to the installed participant's locators, from whichever source installed
//! it. The broker's endpoint records are kept: when their participant is
//! installed again they are, too, as the view repeats nothing it holds.
//!
//! Lock order: a source's own locks, then the gate's, then the
//! participant's. Broker participant records are decoded before the gate's
//! lock, since decoding takes SPDP's.

const WlpEndpoints = @import("wlp.zig").WlpEndpoints;
const tl_mod = @import("type_lookup.zig");
const TypeLookupEndpoints = tl_mod.TypeLookupEndpoints;
const std = @import("std");
const builtin = @import("builtin");
const iface = @import("interface.zig");
const evidence = @import("evidence.zig");
const spdp = @import("spdp.zig");
const sedp = @import("sedp.zig");
const origin = @import("origin.zig");
const log = @import("../log.zig");
const Mutex = @import("../util/mutex.zig").Mutex;

const Callbacks = iface.Callbacks;
const Guid = iface.Guid;
const GuidPrefix = iface.GuidPrefix;
const Locator = @import("../transport/interface.zig").Locator;
const Routes = struct {
    data: spdp.SpdpEndpoints.DataLocators,
    builtins: u32,
};
const VENDOR_ID = @import("../rtps/message/header.zig").VENDOR_ID;

/// Admits a source's evidence of an entity. Null admits all of it.
pub const Authorizer = struct {
    ctx: *anyopaque,
    admit: *const fn (ctx: *anyopaque, source: evidence.Source, kind: evidence.Kind, guid: [16]u8) bool,
};

/// A broker endpoint record, kept for its participant's return.
const Kept = struct {
    is_writer: bool,
    version: origin.Version,
    /// Whether its origin is a zzdds participant.
    zzdds: bool,
    /// The SEDP sample, owned.
    payload: []u8,
};

pub const Gate = struct {
    alloc: std.mem.Allocator,
    spdp: *spdp.SpdpEndpoints,
    sedp: *sedp.SedpEndpoints,
    wlp: ?*WlpEndpoints = null,
    type_lookup: ?*TypeLookupEndpoints = null,
    authorizer: ?Authorizer = null,
    mu: Mutex = .{},
    /// The participant's callbacks, while discovery runs.
    down: ?Callbacks = null,
    table: evidence.Table,
    /// Each installed participant's data locators, as installed.
    locators: std.AutoHashMapUnmanaged([12]u8, Routes) = .empty,
    /// The broker view's endpoint records.
    kept: std.AutoHashMapUnmanaged([16]u8, Kept) = .empty,
    /// Optional cap on distinct remote endpoints retained in `table` (0 = unlimited).
    max_remote_endpoints: u32 = 0,
    /// Prefix of the local participant (exempt from `max_remote_endpoints`).
    local_prefix: GuidPrefix = GuidPrefix.unknown,
    /// Optional cap on distinct remote participants the broker installs
    /// (0 = unlimited), counting those installed from any source: SPDP caps
    /// its own.
    max_remote_participants: u32 = 0,
    /// Broker participants refused at `max_remote_participants`.
    remote_participant_drops: u64 = 0,
    /// Broker participants refused at the cap, their records as the view
    /// gave them, in the order refused: the first installs once there is
    /// room, as the view repeats nothing it holds. Forgotten once the broker
    /// withdraws them. At most the client's view of them.
    waiting: std.AutoArrayHashMapUnmanaged([12]u8, Waiting) = .empty,
    /// A participant was uninstalled: the waiting may have room, once the
    /// lock is released (decoding takes SPDP's).
    room: bool = false,
    test_hooks: if (builtin.is_test) TestHooks else void = if (builtin.is_test) .{} else {},
    wait_seq: u64 = 0,
    /// What sources report to: the gate.
    up: Callbacks,

    /// Seams for deterministic tests of races; absent outside test builds.
    pub const TestHooks = struct {
        /// Runs once in admission, after a waiting record is decoded and
        /// before the lock is taken again to install it.
        while_admitting: ?*const fn (self: *Gate) void = null,
    };

    const Waiting = struct {
        guid: Guid,
        /// Changes with each record of it kept.
        seq: u64,
        /// Owned.
        payload: []u8,
        vendor_id: iface.VendorId,
        version: origin.Version,
    };

    pub fn init(self: *Gate, alloc: std.mem.Allocator, sp: *spdp.SpdpEndpoints, se: *sedp.SedpEndpoints) void {
        self.* = .{
            .alloc = alloc,
            .spdp = sp,
            .sedp = se,
            .table = .init(alloc),
            .up = .{
                .ctx = self,
                .on_participant_discovered = onParticipantDiscovered,
                .on_participant_routes_changed = onRoutesChanged,
                .on_participant_lost = onParticipantLost,
                .on_writer_discovered = onWriterDiscovered,
                .on_writer_lost = onWriterLost,
                .on_reader_discovered = onReaderDiscovered,
                .on_reader_lost = onReaderLost,
                .on_wlp_alive = onWlpAlive,
                .on_endpoint_removed = onEndpointRemoved,
                .on_types_judged = onTypesJudged,
            },
        };
    }

    pub fn deinit(self: *Gate) void {
        self.clear();
        self.table.deinit();
        self.locators.deinit(self.alloc);
        self.kept.deinit(self.alloc);
        self.waiting.deinit(self.alloc);
        self.mu.deinit();
    }

    fn clear(self: *Gate) void {
        var locs = self.locators.valueIterator();
        while (locs.next()) |l| l.data.deinit(self.alloc);
        self.locators.clearRetainingCapacity();
        var kept = self.kept.valueIterator();
        while (kept.next()) |k| self.alloc.free(k.payload);
        self.kept.clearRetainingCapacity();
        for (self.waiting.values()) |w| self.alloc.free(w.payload);
        self.waiting.clearRetainingCapacity();
        self.room = false;
        self.table.deinit();
        self.table = .init(self.alloc);
        if (self.max_remote_endpoints != 0) {
            self.table.max_guards = @min(evidence.default_max_guards, @as(usize, self.max_remote_endpoints) * 2);
        }
    }

    /// Bound distinct remote endpoints retained by this gate (0 = unlimited).
    /// Call before `start`.
    pub fn setRemoteEndpointLimit(self: *Gate, limit: u32, local_prefix: GuidPrefix) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.max_remote_endpoints = limit;
        self.local_prefix = local_prefix;
        self.table.max_guards = if (limit != 0)
            @min(evidence.default_max_guards, @as(usize, limit) * 2)
        else
            evidence.default_max_guards;
    }

    /// Bound distinct remote participants the broker installs (0 =
    /// unlimited). Call before `start`.
    pub fn setRemoteParticipantLimit(self: *Gate, limit: u32) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.max_remote_participants = limit;
    }

    fn isRemoteParticipantCapReachedLocked(self: *const Gate, prefix: [12]u8) bool {
        if (self.max_remote_participants == 0) return false;
        if (std.mem.eql(u8, &prefix, &self.local_prefix.bytes)) return false;
        var count: usize = 0;
        var it = self.table.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.kind != .participant or kv.value_ptr.installed == null) continue;
            if (std.mem.eql(u8, kv.key_ptr[0..12], &prefix)) return false;
            if (std.mem.eql(u8, kv.key_ptr[0..12], &self.local_prefix.bytes)) continue;
            count += 1;
        }
        return count >= self.max_remote_participants;
    }

    fn isRemoteEndpointCapReachedLocked(self: *const Gate, guid: [16]u8) bool {
        if (self.max_remote_endpoints == 0) return false;
        if (std.mem.eql(u8, guid[0..12], &self.local_prefix.bytes)) return false;
        if (self.table.entries.contains(guid)) return false;
        var count: usize = 0;
        var it = self.table.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.kind == .participant) continue;
            if (kv.value_ptr.installed == null) continue;
            if (std.mem.eql(u8, kv.key_ptr[0..12], &self.local_prefix.bytes)) continue;
            count += 1;
        }
        return count >= self.max_remote_endpoints;
    }

    /// Discovery starts for a participant with `down`: what the sources
    /// report goes to it, reconciled.
    pub fn start(self: *Gate, down: *const Callbacks) *const Callbacks {
        self.mu.lock();
        defer self.mu.unlock();
        self.clear();
        self.down = down.*;
        return &self.up;
    }

    /// After the sources stopped: nothing more is told, and nothing kept.
    pub fn stop(self: *Gate) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.down = null;
        self.clear();
    }

    fn admitted(self: *const Gate, source: evidence.Source, kind: evidence.Kind, guid: [16]u8) bool {
        const a = self.authorizer orelse return true;
        return a.admit(a.ctx, source, kind, guid);
    }

    fn fromCtx(ctx: *anyopaque) *Gate {
        return @ptrCast(@alignCast(ctx));
    }

    // ── Direct source ────────────────────────────────────────────────────

    fn onParticipantDiscovered(ctx: *anyopaque, data: *const iface.ParticipantData) void {
        fromCtx(ctx).directParticipant(data, false);
    }

    fn onRoutesChanged(ctx: *anyopaque, data: *const iface.ParticipantData) void {
        fromCtx(ctx).directParticipant(data, true);
    }

    fn directParticipant(self: *Gate, data: *const iface.ParticipantData, routes_only: bool) void {
        defer self.admitWaiting();
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const guid = bytesOf(data.guid);
        const known = self.table.isInstalled(guid);
        const d = self.table.put(guid, .participant, .direct, heldOf(data.origin, data.raw_parameter_list), self.admitted(.direct, .participant, guid)) catch return;
        self.participantDecided(down, d, data, !routes_only or !known);
    }

    fn onParticipantLost(ctx: *anyopaque, guid: Guid) void {
        const self = fromCtx(ctx);
        defer self.admitWaiting();
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        self.withdrawParticipant(down, guid.prefix.bytes, .direct);
    }

    fn onWriterDiscovered(ctx: *anyopaque, data: *const iface.WriterData) void {
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const guid = bytesOf(data.guid);
        if (self.isRemoteEndpointCapReachedLocked(guid)) {
            if (down.on_endpoint_dropped) |cb| cb(down.ctx, data.guid, true);
            return;
        }
        const d = self.table.put(guid, .writer, .direct, heldOf(data.origin, data.raw_parameter_list), self.admitted(.direct, .writer, guid)) catch return;
        told(d, .writer, guid);
        // A refresh too: SEDP repeats it when its participant's locators
        // change, for its matches to move to them.
        if (d == .install or d == .refresh) down.on_writer_discovered(down.ctx, data);
        if (d == .uninstall) down.on_writer_lost(down.ctx, data.guid);
    }

    fn onReaderDiscovered(ctx: *anyopaque, data: *const iface.ReaderData) void {
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const guid = bytesOf(data.guid);
        if (self.isRemoteEndpointCapReachedLocked(guid)) {
            if (down.on_endpoint_dropped) |cb| cb(down.ctx, data.guid, false);
            return;
        }
        const d = self.table.put(guid, .reader, .direct, heldOf(data.origin, data.raw_parameter_list), self.admitted(.direct, .reader, guid)) catch return;
        told(d, .reader, guid);
        if (d == .install or d == .refresh) down.on_reader_discovered(down.ctx, data);
        if (d == .uninstall) down.on_reader_lost(down.ctx, data.guid);
    }

    fn onWriterLost(ctx: *anyopaque, guid: Guid) void {
        fromCtx(ctx).endpointWithdrawn(guid, true, .direct);
    }

    fn onReaderLost(ctx: *anyopaque, guid: Guid) void {
        fromCtx(ctx).endpointWithdrawn(guid, false, .direct);
    }

    fn onEndpointRemoved(ctx: *anyopaque, guid: Guid, is_writer: bool, removal: origin.Version) void {
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        self.endpointRemovedLocked(down, guid, is_writer, removal);
    }

    fn onWlpAlive(ctx: *anyopaque, prefix: GuidPrefix, kind: u8) void {
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        down.on_wlp_alive(down.ctx, prefix, kind);
    }

    /// From the TypeLookup client, not an evidence source.
    fn onTypesJudged(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        if (down.on_types_judged) |f| f(down.ctx, prefix);
    }

    // ── Broker source ────────────────────────────────────────────────────

    /// A change to what the broker's view holds. Not under a lock the
    /// sources' callbacks take.
    pub fn broker(self: *Gate, ev: *const iface.BrokerEvidence) void {
        defer self.admitWaiting();
        const guid = guidOf(ev.guid);
        if (ev.kind == .participant) if (ev.change == .upsert) {
            const u = ev.change.upsert;
            return self.brokerParticipant(guid, u.payload, u.vendor_id, u.version);
        };
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const is_writer = ev.kind == .writer;
        switch (ev.change) {
            .upsert => |u| self.brokerEndpoint(down, ev.guid, is_writer, u.version, u.vendor_id.eql(VENDOR_ID), u.payload),
            .remove => |removal| switch (ev.kind) {
                // A participant's removal is its departure: as a withdrawal
                // of all the broker holds of it.
                .participant => self.withdrawParticipant(down, ev.guid[0..12].*, .broker),
                .writer, .reader => {
                    self.forget(ev.guid);
                    self.endpointRemovedLocked(down, guid, is_writer, removal);
                },
            },
            .withdraw => switch (ev.kind) {
                .participant => self.withdrawParticipant(down, ev.guid[0..12].*, .broker),
                .writer, .reader => {
                    self.forget(ev.guid);
                    self.endpointWithdrawnLocked(down, guid, is_writer, .broker);
                },
            },
        }
    }

    fn brokerParticipant(self: *Gate, guid: Guid, payload: []const u8, vendor_id: iface.VendorId, version: origin.Version) void {
        // Decoded before the gate's lock: decoding takes SPDP's.
        var kp = self.spdp.decodeBrokerParticipant(guid.prefix, payload, vendor_id, version) orelse return;
        defer kp.deinit();
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const prefix = guid.prefix.bytes;
        if (self.isRemoteParticipantCapReachedLocked(prefix)) {
            if (self.remote_participant_drops == 0) log.spdp.warn("discovery: at max_remote_participants ({d}); broker participants beyond it wait for room", .{self.max_remote_participants});
            self.remote_participant_drops +|= 1;
            self.wait(guid, payload, vendor_id, version);
            return;
        }
        // Kept for the next room, rather than lost.
        if (!self.installLocked(down, guid, version, digest(payload), &kp.data)) return self.wait(guid, payload, vendor_id, version);
        // It supersedes whatever of it waited.
        if (self.waiting.fetchOrderedRemove(prefix)) |kv| self.alloc.free(kv.value.payload);
    }

    /// Whether the table could hold it.
    fn installLocked(self: *Gate, down: Callbacks, guid: Guid, version: origin.Version, payload_digest: u64, data: *const iface.ParticipantData) bool {
        const bytes = bytesOf(guid);
        const d = self.table.put(bytes, .participant, .broker, .{ .version = version, .digest = payload_digest }, self.admitted(.broker, .participant, bytes)) catch return false;
        self.participantDecided(down, d, data, true);
        return true;
    }

    /// Keeps a refused record, in its place if one of the participant
    /// waits already, under a new sequence; best effort.
    fn wait(self: *Gate, guid: Guid, payload: []const u8, vendor_id: iface.VendorId, version: origin.Version) void {
        const copy = self.alloc.dupe(u8, payload) catch return;
        const gop = self.waiting.getOrPut(self.alloc, guid.prefix.bytes) catch {
            self.alloc.free(copy);
            return;
        };
        if (gop.found_existing) self.alloc.free(gop.value_ptr.payload);
        self.wait_seq +%= 1;
        gop.value_ptr.* = .{ .guid = guid, .payload = copy, .vendor_id = vendor_id, .version = version, .seq = self.wait_seq };
    }

    /// Installs the broker participants waiting for room, first refused
    /// first, while there is room. Each is decoded outside the lock, as it
    /// arrived, and stays waiting meanwhile: installed only if no
    /// withdrawal or newer record of it came in between.
    fn admitWaiting(self: *Gate) void {
        while (true) {
            self.mu.lock();
            if (!self.room or self.down == null or self.waiting.count() == 0 or
                self.isRemoteParticipantCapReachedLocked(self.waiting.keys()[0]))
            {
                self.room = false;
                self.mu.unlock();
                return;
            }
            const w = self.waiting.values()[0];
            const payload = self.alloc.dupe(u8, w.payload) catch {
                self.room = false;
                self.mu.unlock();
                return;
            };
            self.mu.unlock();
            defer self.alloc.free(payload);
            var kp = self.spdp.decodeBrokerParticipant(w.guid.prefix, payload, w.vendor_id, w.version) orelse {
                // It decoded when it came: out of memory, so stop.
                self.mu.lock();
                self.room = false;
                self.mu.unlock();
                return;
            };
            defer kp.deinit();
            if (builtin.is_test) if (self.test_hooks.while_admitting) |hook| {
                self.test_hooks.while_admitting = null;
                hook(self);
            };
            self.mu.lock();
            defer self.mu.unlock();
            const down = self.down orelse return;
            const prefix = w.guid.prefix.bytes;
            // Withdrawn meanwhile, or replaced: the next turn takes what
            // waits now.
            const current = self.waiting.get(prefix) orelse continue;
            if (current.seq != w.seq) continue;
            if (self.isRemoteParticipantCapReachedLocked(prefix) or
                !self.installLocked(down, w.guid, w.version, digest(payload), &kp.data))
            {
                self.room = false;
                return;
            }
            if (self.waiting.fetchOrderedRemove(prefix)) |kv| self.alloc.free(kv.value.payload);
        }
    }

    /// A broker endpoint record: kept, and put as evidence if it decodes.
    fn brokerEndpoint(self: *Gate, down: Callbacks, guid: [16]u8, is_writer: bool, version: origin.Version, zzdds: bool, payload: []const u8) void {
        if (self.isRemoteEndpointCapReachedLocked(guid)) {
            if (down.on_endpoint_dropped) |cb| cb(down.ctx, guidOf(guid), is_writer);
            return;
        }
        // What SEDP would not deliver is no evidence.
        if (!sedp.isAnnouncement(self.alloc, payload, is_writer, zzdds)) {
            log.sedp.warn("discovery: dropped a broker endpoint record that is not an announcement", .{});
            return;
        }
        const copy = self.alloc.dupe(u8, payload) catch return;
        const gop = self.kept.getOrPut(self.alloc, guid) catch {
            self.alloc.free(copy);
            return;
        };
        if (gop.found_existing) self.alloc.free(gop.value_ptr.payload);
        gop.value_ptr.* = .{ .is_writer = is_writer, .version = version, .zzdds = zzdds, .payload = copy };
        self.putKept(down, guid, gop.value_ptr.*);
    }

    /// Puts a kept record as the broker's evidence, admitted if its
    /// participant is installed and it can be delivered there.
    fn putKept(self: *Gate, down: Callbacks, guid: [16]u8, k: Kept) void {
        const kind: evidence.Kind = if (k.is_writer) .writer else .reader;
        const locs = self.locators.get(guid[0..12].*);
        const deliverable = if (locs) |l| self.deliver(null, k, l) else false;
        const admit = deliverable and self.admitted(.broker, kind, guid);
        const d = self.table.put(guid, kind, .broker, .{ .version = k.version, .digest = digest(k.payload) }, admit) catch return;
        told(d, kind, guid);
        switch (d) {
            // Delivered as it was checked: under the same lock, with the
            // same locators.
            .install, .refresh => _ = self.deliver(down, k, locs.?),
            .uninstall => if (k.is_writer) down.on_writer_lost(down.ctx, guidOf(guid)) else down.on_reader_lost(down.ctx, guidOf(guid)),
            .none, .conflict => {},
        }
    }

    /// Decodes a kept record as SEDP does, with its participant's locators,
    /// and tells `down` of it, if given. Whether it was deliverable.
    fn deliver(self: *Gate, down: ?Callbacks, k: Kept, locs: Routes) bool {
        const source: sedp.SedpEndpoints.BrokerSource = .{
            .version = k.version,
            .unicast_for_data = locs.data.unicast,
            .multicast_for_data = locs.data.multicast,
            .zzdds = k.zzdds,
        };
        return self.sedp.deliverBrokerEndpoint(k.payload, k.is_writer, source, if (down) |*d| d else null);
    }

    fn forget(self: *Gate, guid: [16]u8) void {
        if (self.kept.fetchRemove(guid)) |kv| self.alloc.free(kv.value.payload);
    }

    // ── Shared ───────────────────────────────────────────────────────────

    /// A participant's evidence was put: `data` is what installs.
    fn participantDecided(self: *Gate, down: Callbacks, d: evidence.Decision, data: *const iface.ParticipantData, notify: bool) void {
        told(d, .participant, bytesOf(data.guid));
        switch (d) {
            .install, .refresh => {
                // matchRemote refreshes advertised proxies. Retire any
                // withdrawn capabilities before matching the new set.
                var gained_server = false;
                if (self.locators.get(data.guid.prefix.bytes)) |old| {
                    gained_server = old.builtins & tl_mod.server_endpoints != tl_mod.server_endpoints and
                        data.builtin_endpoint_set & tl_mod.server_endpoints == tl_mod.server_endpoints;
                    const removed = old.builtins & ~data.builtin_endpoint_set;
                    if (removed != 0) {
                        if (self.wlp) |w| w.pair.unmatchWithdrawn(data.guid.prefix, removed);
                        if (self.type_lookup) |t| t.unmatchWithdrawn(data.guid.prefix, removed);
                    }
                }
                // Install services before replaying endpoints. A match may
                // immediately need to fetch a type from this participant.
                if (self.wlp) |w| WlpEndpoints.onParticipantDiscovered(w, data);
                if (self.type_lookup) |t| TypeLookupEndpoints.onParticipantDiscovered(t, data);
                const moved = self.setLocators(data);
                if (notify) down.on_participant_discovered(down.ctx, data);
                // The broker's endpoints of it, which its view does not
                // repeat.
                self.replay(down, data.guid.prefix.bytes, moved);
                // Already installed endpoints may be waiting on a type.
                // With unchanged locators there is no replay to retry them.
                if (gained_server and self.type_lookup != null) {
                    if (down.on_type_server_available) |retry| retry(down.ctx, data.guid.prefix);
                }
            },
            .uninstall => self.participantGone(down, data.guid),
            .none, .conflict => {},
        }
    }

    /// Whether they changed.
    fn setLocators(self: *Gate, data: *const iface.ParticipantData) bool {
        const new_uc = data.default_unicast_locators_for_data;
        const new_mc = data.default_multicast_locators_for_data;
        if (self.locators.getPtr(data.guid.prefix.bytes)) |old| {
            old.builtins = data.builtin_endpoint_set;
            if (sameLocators(old.data.unicast, new_uc) and sameLocators(old.data.multicast, new_mc)) return false;
        }
        const uc = self.alloc.dupe(Locator, new_uc) catch return false;
        const mc = self.alloc.dupe(Locator, new_mc) catch {
            self.alloc.free(uc);
            return false;
        };
        const gop = self.locators.getOrPut(self.alloc, data.guid.prefix.bytes) catch {
            self.alloc.free(uc);
            self.alloc.free(mc);
            return false;
        };
        if (gop.found_existing) gop.value_ptr.data.deinit(self.alloc);
        gop.value_ptr.* = .{ .data = .{ .unicast = uc, .multicast = mc }, .builtins = data.builtin_endpoint_set };
        return true;
    }

    /// Installs the kept broker endpoints of `prefix` not installed and,
    /// if its locators `moved`, delivers again those installed from the
    /// broker, as SEDP does its own: their matches move to the new
    /// locators.
    fn replay(self: *Gate, down: Callbacks, prefix: [12]u8, moved: bool) void {
        const locs = self.locators.get(prefix);
        var it = self.kept.iterator();
        while (it.next()) |kv| {
            if (!std.mem.eql(u8, kv.key_ptr[0..12], &prefix)) continue;
            const from = self.table.installedFrom(kv.key_ptr.*) orelse {
                self.putKept(down, kv.key_ptr.*, kv.value_ptr.*);
                continue;
            };
            if (moved and from == .broker) if (locs) |l| {
                _ = self.deliver(down, kv.value_ptr.*, l);
            };
        }
    }

    fn endpointWithdrawn(self: *Gate, guid: Guid, is_writer: bool, source: evidence.Source) void {
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        self.endpointWithdrawnLocked(down, guid, is_writer, source);
    }

    fn endpointWithdrawnLocked(self: *Gate, down: Callbacks, guid: Guid, is_writer: bool, source: evidence.Source) void {
        if (self.table.withdraw(bytesOf(guid), source) == .uninstall) {
            if (is_writer) down.on_writer_lost(down.ctx, guid) else down.on_reader_lost(down.ctx, guid);
        }
    }

    fn endpointRemovedLocked(self: *Gate, down: Callbacks, guid: Guid, is_writer: bool, removal: origin.Version) void {
        // A kept broker record the removal defeats is not replayed, even
        // after the removal's guard goes with its participant.
        if (self.kept.get(bytesOf(guid))) |k| {
            if (std.mem.eql(u8, &k.version.incarnation, &removal.incarnation) and k.version.revision <= removal.revision) self.forget(bytesOf(guid));
        }
        const d = self.table.remove(bytesOf(guid), if (is_writer) .writer else .reader, removal) catch {
            // Without room for its guard, its evidence goes all the same.
            if (is_writer) down.on_writer_lost(down.ctx, guid) else down.on_reader_lost(down.ctx, guid);
            return;
        };
        if (d == .uninstall) {
            if (is_writer) down.on_writer_lost(down.ctx, guid) else down.on_reader_lost(down.ctx, guid);
        }
    }

    /// `source` no longer holds `prefix`'s participant nor, with it, its
    /// endpoints: those no other source holds are lost, the participant
    /// last.
    fn withdrawParticipant(self: *Gate, down: Callbacks, prefix: [12]u8, source: evidence.Source) void {
        if (source == .broker) {
            if (self.waiting.fetchOrderedRemove(prefix)) |kv| self.alloc.free(kv.value.payload);
            var it = self.kept.iterator();
            while (it.next()) |kv| {
                if (!std.mem.eql(u8, kv.key_ptr[0..12], &prefix)) continue;
                self.alloc.free(kv.value_ptr.payload);
                // Removal leaves a tombstone in the slot: iteration goes on.
                self.kept.removeByPtr(kv.key_ptr);
            }
        }
        const held = self.table.heldBy(self.alloc, prefix, source) catch &.{};
        defer self.alloc.free(held);
        var participant: ?[16]u8 = null;
        for (held) |h| {
            if (h[1] == .participant) {
                participant = h[0];
                continue;
            }
            if (self.table.withdraw(h[0], source) != .uninstall) continue;
            const g = guidOf(h[0]);
            if (h[1] == .writer) down.on_writer_lost(down.ctx, g) else down.on_reader_lost(down.ctx, g);
        }
        const p = participant orelse return;
        if (self.table.withdraw(p, source) == .uninstall) self.participantGone(down, guidOf(p));
    }

    /// The participant is uninstalled: told, and its endpoints with it.
    fn participantGone(self: *Gate, down: Callbacks, guid: Guid) void {
        self.table.uninstallParticipant(guid.prefix.bytes);
        if (self.locators.fetchRemove(guid.prefix.bytes)) |kv| kv.value.data.deinit(self.alloc);
        if (self.wlp) |w| WlpEndpoints.onParticipantLost(w, guid.prefix);
        if (self.type_lookup) |t| TypeLookupEndpoints.onParticipantLost(t, guid.prefix);
        down.on_participant_lost(down.ctx, guid);
        // Room, perhaps, for one waiting.
        if (self.waiting.count() != 0) self.room = true;
    }
};

fn told(d: evidence.Decision, kind: evidence.Kind, guid: [16]u8) void {
    if (d == .conflict) log.spdp.warn("discovery: conflicting evidence of {s} {x}: keeping what is installed", .{ @tagName(kind), guid });
}

fn sameLocators(a: []const Locator, b: []const Locator) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

fn heldOf(version: ?origin.Version, raw: []const u8) evidence.Held {
    return .{ .version = version, .digest = digest(raw) };
}

/// Zero when there is nothing to digest: then any content matches.
fn digest(bytes: []const u8) u64 {
    if (bytes.len == 0) return 0;
    return std.hash.Wyhash.hash(0, bytes) | 1;
}

fn bytesOf(g: Guid) [16]u8 {
    return std.mem.toBytes(g);
}

fn guidOf(b: [16]u8) Guid {
    return std.mem.bytesToValue(Guid, &b);
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const mock = @import("../transport/mock.zig");

/// A gate over real SPDP and SEDP on a mock network, and what it told.
const Harness = struct {
    net: *mock.MockNetwork,
    mt: *mock.MockTransport,
    sp: *spdp.SpdpEndpoints,
    se: *sedp.SedpEndpoints,
    gate: Gate,
    up: *const Callbacks,
    heard: Heard = .{},
    down: Callbacks = undefined,

    const Heard = struct {
        participants: u32 = 0,
        participants_lost: u32 = 0,
        writers: u32 = 0,
        writers_lost: u32 = 0,
        writer_port: u32 = 0,
        readers: u32 = 0,
        readers_lost: u32 = 0,
        alive: u32 = 0,
        rejudged: u32 = 0,
        dropped: u32 = 0,
    };

    const prefix: GuidPrefix = .{ .bytes = @splat(0x71) };
    const participant: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0xc1 } };
    const writer: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    const reader: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x07 } };
    const incarnation: [16]u8 = @splat(0x5a);

    fn init(self: *Harness) !void {
        const alloc = testing.allocator;
        self.net = try mock.MockNetwork.init(alloc);
        self.mt = try mock.MockTransport.init(alloc, self.net, &.{});
        self.sp = try spdp.SpdpEndpoints.init(alloc, self.mt.transport(), 0, 3000);
        self.se = try sedp.SedpEndpoints.init(alloc, self.mt.transport());
        self.gate.init(alloc, self.sp, self.se);
        self.heard = .{};
        self.down = .{
            .ctx = self,
            .on_participant_discovered = onParticipant,
            .on_participant_lost = onParticipantLost,
            .on_writer_discovered = onWriter,
            .on_writer_lost = onWriterLost,
            .on_reader_discovered = onReader,
            .on_reader_lost = onReaderLost,
            .on_wlp_alive = onAlive,
            .on_type_server_available = onServerAvailable,
            .on_endpoint_dropped = onDropped,
        };
        self.up = self.gate.start(&self.down);
    }

    fn deinit(self: *Harness) void {
        self.gate.stop();
        self.gate.deinit();
        self.se.deinit();
        self.sp.deinit();
        self.mt.deinit();
        self.net.deinit();
    }

    fn version(revision: u64) origin.Version {
        return .{ .incarnation = incarnation, .revision = revision };
    }

    /// The participant's SPDP record, its data at `port`.
    fn participantRecord(port: u16) ![]u8 {
        return recordWithBuiltins(port, 0);
    }

    fn recordWithBuiltins(port: u16, bits: u32) ![]u8 {
        const data = [_]Locator{Locator.udp4(.{ 127, 0, 0, 1 }, port)};
        return spdp.encodeSpdpParticipant(testing.allocator, &.{
            .guid = participant,
            .domain_id = 0,
            .name = "",
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &data,
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = bits,
        });
    }

    fn writerRecord(topic: []const u8) ![]u8 {
        return sedp.encodeWriterData(testing.allocator, &.{
            .guid = writer,
            .participant_guid = participant,
            .topic_name = topic,
            .type_name = if (topic.len == 0) "" else "Ty",
            .qos = .{},
            .type_object = &.{},
            .type_info_cdr = &.{},
        });
    }

    fn readerRecord() ![]u8 {
        return sedp.encodeReaderData(testing.allocator, &.{
            .guid = reader,
            .participant_guid = participant,
            .topic_name = "T",
            .type_name = "Ty",
            .qos = .{},
            .type_info_cdr = &.{},
        });
    }

    fn brokerReader(self: *Harness, revision: u64, record: []const u8) void {
        self.gate.broker(&.{ .kind = .reader, .guid = bytesOf(reader), .change = .{ .upsert = .{ .version = version(revision), .vendor_id = VENDOR_ID, .payload = record } } });
    }

    /// The broker's view no longer holds `guid`, or its origin removed it.
    fn brokerGone(self: *Harness, kind: iface.BrokerEvidence.Kind, guid: Guid, removal: ?u64) void {
        const change: @FieldType(iface.BrokerEvidence, "change") = if (removal) |r| .{ .remove = version(r) } else .withdraw;
        self.gate.broker(&.{ .kind = kind, .guid = bytesOf(guid), .change = change });
    }

    fn brokerParticipant(self: *Harness, revision: u64, record: []const u8) void {
        self.gate.broker(&.{ .kind = .participant, .guid = bytesOf(participant), .change = .{ .upsert = .{ .version = version(revision), .vendor_id = VENDOR_ID, .payload = record } } });
    }

    fn brokerWriter(self: *Harness, revision: u64, record: []const u8) void {
        self.gate.broker(&.{ .kind = .writer, .guid = bytesOf(writer), .change = .{ .upsert = .{ .version = version(revision), .vendor_id = VENDOR_ID, .payload = record } } });
    }

    /// Direct SPDP's announcement of the participant, at `revision`, with
    /// the content of `record` and its data at `port`.
    fn directParticipant(self: *Harness, revision: u64, record: []const u8, port: u16) void {
        const data = [_]Locator{Locator.udp4(.{ 127, 0, 0, 1 }, port)};
        self.up.on_participant_discovered(self.up.ctx, &.{
            .guid = participant,
            .domain_id = 0,
            .name = "",
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &data,
            .default_multicast_locators = &.{},
            .default_unicast_locators_for_data = &data,
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
            .vendor_id = VENDOR_ID,
            .origin = version(revision),
            .raw_parameter_list = record,
        });
    }

    fn directWriter(self: *Harness, revision: u64, record: []const u8) void {
        const qos: iface.DiscoveredWriterData = .{};
        self.up.on_writer_discovered(self.up.ctx, &.{
            .guid = writer,
            .participant_guid = participant,
            .topic_name = "T",
            .type_name = "Ty",
            .qos = &qos,
            .unicast_locators = &.{},
            .multicast_locators = &.{},
            .origin = version(revision),
            .raw_parameter_list = record,
        });
    }

    fn of(ctx: *anyopaque) *Harness {
        return @ptrCast(@alignCast(ctx));
    }
    fn onParticipant(ctx: *anyopaque, _: *const iface.ParticipantData) void {
        of(ctx).heard.participants += 1;
    }
    fn onParticipantLost(ctx: *anyopaque, _: Guid) void {
        of(ctx).heard.participants_lost += 1;
    }
    fn onWriter(ctx: *anyopaque, data: *const iface.WriterData) void {
        const self = of(ctx);
        self.heard.writers += 1;
        self.heard.writer_port = if (data.unicast_locators.len > 0 and data.unicast_locators[0] == .udp_v4) data.unicast_locators[0].udp_v4.port else 0;
    }
    fn onWriterLost(ctx: *anyopaque, _: Guid) void {
        of(ctx).heard.writers_lost += 1;
    }
    fn onReader(ctx: *anyopaque, _: *const iface.ReaderData) void {
        of(ctx).heard.readers += 1;
    }
    fn onReaderLost(ctx: *anyopaque, _: Guid) void {
        of(ctx).heard.readers_lost += 1;
    }
    fn onServerAvailable(ctx: *anyopaque, _: GuidPrefix) void {
        of(ctx).heard.rejudged += 1;
    }
    fn onAlive(ctx: *anyopaque, _: GuidPrefix, _: u8) void {
        of(ctx).heard.alive += 1;
    }
    fn onDropped(ctx: *anyopaque, _: Guid, _: bool) void {
        of(ctx).heard.dropped += 1;
    }
};

test "a TypeLookup server survives loss of either source until the participant or service goes away" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const tl = try TypeLookupEndpoints.init(testing.allocator, h.mt.transport());
    defer tl.deinit();
    h.gate.type_lookup = tl;
    const bits = tl_mod.advertised_endpoints;
    const record = try Harness.recordWithBuiltins(7400, bits);
    defer testing.allocator.free(record);
    const plain = try Harness.participantRecord(7400);
    defer testing.allocator.free(plain);
    var peer = h.sp.decodeBrokerParticipant(Harness.prefix, record, VENDOR_ID, Harness.version(1)) orelse return error.InvalidParticipant;
    defer peer.deinit();

    h.brokerParticipant(1, record);
    try testing.expectEqual(1, tl.servers.items.len);
    h.up.on_participant_discovered(h.up.ctx, &peer.data);
    h.up.on_participant_lost(h.up.ctx, Harness.participant);
    try testing.expectEqual(1, tl.servers.items.len);
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expectEqual(0, tl.servers.items.len);

    h.up.on_participant_discovered(h.up.ctx, &peer.data);
    h.brokerParticipant(1, record);
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expectEqual(1, tl.servers.items.len);
    const heard = h.heard.participants;
    peer.data.builtin_endpoint_set = 0;
    peer.data.origin = Harness.version(2);
    peer.data.raw_parameter_list = plain;
    h.up.on_participant_routes_changed.?(h.up.ctx, &peer.data);
    try testing.expectEqual(heard, h.heard.participants);
    try testing.expectEqual(0, tl.servers.items.len);
    try testing.expectEqual(0, h.heard.rejudged);
    h.brokerParticipant(3, record);
    try testing.expectEqual(1, tl.servers.items.len);
    try testing.expectEqual(1, h.heard.rejudged);
}

test "a participant installed again brings back the broker's endpoints of it" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p7 = try Harness.participantRecord(7400);
    defer testing.allocator.free(p7);
    const p10 = try Harness.participantRecord(7410);
    defer testing.allocator.free(p10);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);

    h.brokerParticipant(7, p7);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    h.brokerWriter(8, w);
    try testing.expectEqual(@as(u32, 1), h.heard.writers);
    // Direct discovery brings revision 10, then its lease ends: the broker
    // holds only 7, and the participant goes, its writer with it (the
    // participant's loss is its endpoints'). Its new locators moved the
    // writer first.
    h.directParticipant(10, p10, 7410);
    try testing.expectEqual(@as(u32, 2), h.heard.writers);
    h.up.on_participant_lost(h.up.ctx, Harness.participant);
    try testing.expectEqual(@as(u32, 1), h.heard.participants_lost);
    try testing.expect(!h.gate.table.isInstalled(bytesOf(Harness.writer)));
    // The broker catches up. Its view does not repeat the unchanged writer.
    h.brokerParticipant(10, p10);
    try testing.expectEqual(@as(u32, 3), h.heard.participants);
    try testing.expectEqual(@as(u32, 3), h.heard.writers);
}

test "a broker participant record not installed does not give its endpoints its locators" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p7 = try Harness.participantRecord(7400);
    defer testing.allocator.free(p7);
    const p10 = try Harness.participantRecord(7410);
    defer testing.allocator.free(p10);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);

    h.directParticipant(10, p10, 7410);
    // A delayed, older record: not installed.
    h.brokerParticipant(7, p7);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    h.brokerWriter(8, w);
    try testing.expectEqual(@as(u32, 1), h.heard.writers);
    try testing.expectEqual(@as(u32, 7410), h.heard.writer_port);
}

test "a broker endpoint record that is no announcement leaves what is installed, and its loss told" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p10 = try Harness.participantRecord(7410);
    defer testing.allocator.free(p10);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);
    const bad = try Harness.writerRecord("");
    defer testing.allocator.free(bad);

    h.directParticipant(10, p10, 7410);
    h.directWriter(8, w);
    try testing.expectEqual(@as(u32, 1), h.heard.writers);
    // Newer, but without its topic and type: dropped.
    h.brokerWriter(9, bad);
    try testing.expectEqual(@as(u32, 1), h.heard.writers);
    try testing.expectEqual(@as(u32, 0), h.heard.writers_lost);
    // Direct discovery's writer goes: nothing else holds it.
    h.up.on_writer_lost(h.up.ctx, Harness.writer);
    try testing.expectEqual(@as(u32, 1), h.heard.writers_lost);
}

test "a broker endpoint record its origin removed is not replayed when its participant returns" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p7 = try Harness.participantRecord(7400);
    defer testing.allocator.free(p7);
    const p10 = try Harness.participantRecord(7410);
    defer testing.allocator.free(p10);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);

    h.brokerParticipant(7, p7);
    h.brokerWriter(8, w);
    h.directParticipant(10, p10, 7410);
    // Direct discovery hears the origin dispose the writer at 11.
    h.up.on_endpoint_removed.?(h.up.ctx, Harness.writer, true, Harness.version(11));
    try testing.expectEqual(@as(u32, 1), h.heard.writers_lost);
    // Its lease ends, and the broker catches up to the participant's 10.
    try testing.expectEqual(@as(u32, 2), h.heard.writers);
    h.up.on_participant_lost(h.up.ctx, Harness.participant);
    h.brokerParticipant(10, p10);
    try testing.expectEqual(@as(u32, 2), h.heard.writers);
}

test "the broker's readers, withdrawals and removals, and direct liveliness, as the participant hears them" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p7 = try Harness.participantRecord(7400);
    defer testing.allocator.free(p7);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);
    const r = try Harness.readerRecord();
    defer testing.allocator.free(r);

    h.brokerParticipant(7, p7);
    h.brokerReader(8, r);
    h.brokerWriter(8, w);
    try testing.expectEqual(@as(u32, 1), h.heard.readers);
    // Direct discovery's reader at the same revision and content: held, not
    // told again; its loss leaves the broker's.
    const qos: iface.DiscoveredReaderData = .{};
    h.up.on_reader_discovered(h.up.ctx, &.{
        .guid = Harness.reader,
        .participant_guid = Harness.participant,
        .topic_name = "T",
        .type_name = "Ty",
        .qos = &qos,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .origin = Harness.version(8),
        .raw_parameter_list = r,
    });
    h.up.on_reader_lost(h.up.ctx, Harness.reader);
    try testing.expectEqual(@as(u32, 1), h.heard.readers);
    try testing.expectEqual(@as(u32, 0), h.heard.readers_lost);
    // The broker withdraws it: nothing holds it now.
    h.brokerGone(.reader, Harness.reader, null);
    try testing.expectEqual(@as(u32, 1), h.heard.readers_lost);
    // Direct liveliness passes through.
    h.up.on_wlp_alive(h.up.ctx, Harness.prefix, 1);
    try testing.expectEqual(@as(u32, 1), h.heard.alive);
    // The view's removal of the participant takes the writer it kept.
    h.brokerGone(.participant, Harness.participant, 9);
    try testing.expectEqual(@as(u32, 1), h.heard.writers_lost);
    try testing.expectEqual(@as(u32, 1), h.heard.participants_lost);
    try testing.expectEqual(@as(usize, 0), h.gate.kept.count());
    // A broker endpoint's removal, while its participant is away.
    h.brokerParticipant(7, p7);
    h.brokerWriter(10, w);
    try testing.expectEqual(@as(u32, 2), h.heard.writers);
    h.brokerGone(.writer, Harness.writer, 11);
    try testing.expectEqual(@as(u32, 2), h.heard.writers_lost);
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expectEqual(@as(u32, 2), h.heard.participants_lost);
}

test "evidence not admitted uninstalls what it held; records SPDP drops are no evidence" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const Deny = struct {
        broker: bool = false,
        fn admit(ctx: *anyopaque, source: evidence.Source, _: evidence.Kind, _: [16]u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return !(self.broker and source == .broker);
        }
    };
    var deny: Deny = .{};
    h.gate.authorizer = .{ .ctx = &deny, .admit = Deny.admit };
    const p7 = try Harness.participantRecord(7400);
    defer testing.allocator.free(p7);
    const p8 = try Harness.participantRecord(7408);
    defer testing.allocator.free(p8);

    h.brokerParticipant(7, p7);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    deny.broker = true;
    h.brokerParticipant(8, p8);
    try testing.expectEqual(@as(u32, 1), h.heard.participants_lost);
    // Its withdrawal, with nothing installed, changes nothing.
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expectEqual(@as(u32, 1), h.heard.participants_lost);
    deny.broker = false;

    // Not a participant record; another domain's.
    h.brokerParticipant(9, &.{ 1, 2, 3 });
    const elsewhere = try spdp.encodeSpdpParticipant(testing.allocator, &.{
        .guid = Harness.participant,
        .domain_id = 1,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    });
    defer testing.allocator.free(elsewhere);
    h.brokerParticipant(9, elsewhere);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
}

test "a participant's new locators reach its endpoints' matches, from either source" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p7 = try Harness.participantRecord(7400);
    defer testing.allocator.free(p7);
    const p8 = try Harness.participantRecord(7408);
    defer testing.allocator.free(p8);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);

    // The broker's: a new participant record moves them.
    h.brokerParticipant(7, p7);
    h.brokerWriter(8, w);
    try testing.expectEqual(@as(u32, 7400), h.heard.writer_port);
    h.brokerParticipant(8, p8);
    try testing.expectEqual(@as(u32, 2), h.heard.writers);
    try testing.expectEqual(@as(u32, 7408), h.heard.writer_port);
    // A record with the same locators does not.
    h.brokerParticipant(9, p8);
    try testing.expectEqual(@as(u32, 2), h.heard.writers);

    // Direct discovery's: SEDP repeats the writer, at its revision.
    h.directParticipant(10, p8, 7408);
    h.directWriter(11, w);
    try testing.expectEqual(@as(u32, 3), h.heard.writers);
    h.directWriter(11, w);
    try testing.expectEqual(@as(u32, 4), h.heard.writers);
}

test "max_remote_participants bounds the participants the broker installs" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.gate.setRemoteParticipantLimit(1);
    const p = try Harness.participantRecord(7400);
    defer testing.allocator.free(p);
    h.brokerParticipant(1, p);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    // Another is refused, before the table holds it.
    const other: Guid = .{ .prefix = .{ .bytes = @splat(0x77) }, .entity_id = Harness.participant.entity_id };
    const data = [_]Locator{Locator.udp4(.{ 127, 0, 0, 1 }, 7402)};
    const q = try spdp.encodeSpdpParticipant(testing.allocator, &.{
        .guid = other,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &data,
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    });
    defer testing.allocator.free(q);
    h.gate.broker(&.{ .kind = .participant, .guid = bytesOf(other), .change = .{ .upsert = .{ .version = Harness.version(1), .vendor_id = VENDOR_ID, .payload = q } } });
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    try testing.expectEqual(@as(u64, 1), h.gate.remote_participant_drops);
    try testing.expect(!h.gate.table.entries.contains(bytesOf(other)));
    // The one installed is still refreshed.
    h.brokerParticipant(2, p);
    try testing.expectEqual(@as(u32, 2), h.heard.participants);
    // A writer of the waiting participant is kept, undelivered, until it
    // installs.
    const w_other = try sedp.encodeWriterData(testing.allocator, &.{
        .guid = .{ .prefix = other.prefix, .entity_id = Harness.writer.entity_id },
        .participant_guid = other,
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    defer testing.allocator.free(w_other);
    var w_guid: [16]u8 = undefined;
    w_guid[0..12].* = other.prefix.bytes;
    w_guid[12..16].* = bytesOf(Harness.writer)[12..16].*;
    h.gate.broker(&.{ .kind = .writer, .guid = w_guid, .change = .{ .upsert = .{ .version = Harness.version(1), .vendor_id = VENDOR_ID, .payload = w_other } } });
    const writers = h.heard.writers;
    // Once the first goes, the other, waiting, installs, though the view
    // does not repeat it, and its writer with it.
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expectEqual(writers + 1, h.heard.writers);
    try testing.expectEqual(@as(u32, 3), h.heard.participants);
    try testing.expect(h.gate.table.entries.contains(bytesOf(other)));
    try testing.expect(!h.gate.room);
    try testing.expectEqual(@as(usize, 0), h.gate.waiting.count());
    // Now the first waits, and is forgotten once the view drops it.
    h.brokerParticipant(3, p);
    try testing.expectEqual(@as(usize, 1), h.gate.waiting.count());
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expectEqual(@as(usize, 0), h.gate.waiting.count());
    h.brokerGone(.participant, other, null);
    try testing.expectEqual(@as(u32, 3), h.heard.participants);
    try testing.expectEqual(@as(u32, 2), h.heard.participants_lost);
}

test "a broker participant waiting for room installs once a direct participant is lost" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.gate.setRemoteParticipantLimit(1);
    const p = try Harness.participantRecord(7400);
    defer testing.allocator.free(p);
    h.directParticipant(1, p, 7400);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    const other: Guid = .{ .prefix = .{ .bytes = @splat(0x78) }, .entity_id = Harness.participant.entity_id };
    const data = [_]Locator{Locator.udp4(.{ 127, 0, 0, 1 }, 7404)};
    const q = try spdp.encodeSpdpParticipant(testing.allocator, &.{
        .guid = other,
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &data,
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    });
    defer testing.allocator.free(q);
    h.gate.broker(&.{ .kind = .participant, .guid = bytesOf(other), .change = .{ .upsert = .{ .version = Harness.version(1), .vendor_id = VENDOR_ID, .payload = q } } });
    try testing.expectEqual(@as(usize, 1), h.gate.waiting.count());
    h.up.on_participant_lost(h.up.ctx, Harness.participant);
    try testing.expectEqual(@as(u32, 2), h.heard.participants);
    try testing.expect(h.gate.table.entries.contains(bytesOf(other)));
    try testing.expectEqual(@as(usize, 0), h.gate.waiting.count());
}

/// Two participants for the admission races: the first installed at a cap
/// of one, the second refused, waiting.
const AdmissionRace = struct {
    const other: Guid = .{ .prefix = .{ .bytes = @splat(0x79) }, .entity_id = Harness.participant.entity_id };

    fn record(port: u16) ![]u8 {
        const data = [_]Locator{Locator.udp4(.{ 127, 0, 0, 1 }, port)};
        return spdp.encodeSpdpParticipant(testing.allocator, &.{
            .guid = other,
            .domain_id = 0,
            .name = "",
            .metatraffic_unicast_locators = &.{},
            .metatraffic_multicast_locators = &.{},
            .default_unicast_locators = &data,
            .default_multicast_locators = &.{},
            .lease_duration_ms = 10_000,
            .builtin_endpoint_set = 0,
        });
    }

    fn upsert(gate: *Gate, revision: u64, payload: []const u8) void {
        gate.broker(&.{ .kind = .participant, .guid = bytesOf(other), .change = .{ .upsert = .{ .version = Harness.version(revision), .vendor_id = VENDOR_ID, .payload = payload } } });
    }

    fn setUp(h: *Harness, first: []const u8, waiting: []const u8) !void {
        h.gate.setRemoteParticipantLimit(1);
        h.brokerParticipant(1, first);
        upsert(&h.gate, 1, waiting);
        try testing.expectEqual(@as(usize, 1), h.gate.waiting.count());
    }

    /// The broker withdraws the waiting one while it is decoded.
    fn withdraw(gate: *Gate) void {
        gate.broker(&.{ .kind = .participant, .guid = bytesOf(other), .change = .withdraw });
    }

    var newer: []const u8 = &.{};
    /// A newer record of the waiting one is kept, as if refused elsewhere
    /// before this admission took the lock.
    fn replace(gate: *Gate) void {
        gate.mu.lock();
        defer gate.mu.unlock();
        gate.wait(other, newer, VENDOR_ID, Harness.version(2));
    }
};

test "a broker participant withdrawn while admitted does not install" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p = try Harness.participantRecord(7400);
    defer testing.allocator.free(p);
    const q = try AdmissionRace.record(7406);
    defer testing.allocator.free(q);
    try AdmissionRace.setUp(&h, p, q);
    h.gate.test_hooks.while_admitting = AdmissionRace.withdraw;
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expect(h.gate.test_hooks.while_admitting == null);
    try testing.expectEqual(@as(u32, 1), h.heard.participants);
    try testing.expect(!h.gate.table.entries.contains(bytesOf(AdmissionRace.other)));
    try testing.expectEqual(@as(usize, 0), h.gate.waiting.count());
}

test "a broker participant replaced while admitted installs as replaced" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p = try Harness.participantRecord(7400);
    defer testing.allocator.free(p);
    const q1 = try AdmissionRace.record(7406);
    defer testing.allocator.free(q1);
    const q2 = try AdmissionRace.record(7408);
    defer testing.allocator.free(q2);
    try AdmissionRace.setUp(&h, p, q1);
    AdmissionRace.newer = q2;
    h.gate.test_hooks.while_admitting = AdmissionRace.replace;
    h.brokerGone(.participant, Harness.participant, null);
    try testing.expect(h.gate.test_hooks.while_admitting == null);
    // Installed once, at the newer revision, and nothing left waiting.
    try testing.expectEqual(@as(u32, 2), h.heard.participants);
    const e = h.gate.table.entries.get(bytesOf(AdmissionRace.other)).?;
    try testing.expectEqual(@as(u64, 2), e.installed.?.version.?.revision);
    try testing.expectEqual(@as(usize, 0), h.gate.waiting.count());
}

test "max_remote_endpoints bounds direct and broker retention without growing table or kept" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const local_prefix: GuidPrefix = .{ .bytes = @splat(0x11) };
    h.gate.setRemoteEndpointLimit(1, local_prefix);
    try testing.expectEqual(@as(usize, 2), h.gate.table.max_guards);

    const p = try Harness.participantRecord(7400);
    defer testing.allocator.free(p);
    const w = try Harness.writerRecord("T");
    defer testing.allocator.free(w);
    const r = try Harness.readerRecord();
    defer testing.allocator.free(r);

    h.directParticipant(1, p, 7400);
    // First remote endpoint is admitted; refreshes of it continue to succeed.
    h.directWriter(2, w);
    try testing.expectEqual(@as(u32, 1), h.heard.writers);
    h.directWriter(2, w);
    try testing.expectEqual(@as(u32, 2), h.heard.writers);

    // Second distinct remote endpoint (direct reader) is dropped before table insertion.
    const r_qos: iface.DiscoveredReaderData = .{};
    h.up.on_reader_discovered(h.up.ctx, &.{
        .guid = Harness.reader,
        .participant_guid = Harness.participant,
        .topic_name = "T",
        .type_name = "Ty",
        .qos = &r_qos,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .origin = Harness.version(3),
        .raw_parameter_list = r,
    });
    try testing.expectEqual(@as(u32, 0), h.heard.readers);
    try testing.expectEqual(@as(u32, 1), h.heard.dropped);
    try testing.expect(!h.gate.table.entries.contains(bytesOf(Harness.reader)));

    // Same over the broker path: dropped before `kept` or `table` insertion.
    h.brokerReader(4, r);
    try testing.expectEqual(@as(u32, 0), h.heard.readers);
    try testing.expectEqual(@as(u32, 2), h.heard.dropped);
    try testing.expectEqual(@as(usize, 0), h.gate.kept.count());
    try testing.expect(!h.gate.table.entries.contains(bytesOf(Harness.reader)));

    // Local endpoints (matching local_prefix) are never blocked by the remote cap.
    const local_reader: Guid = .{ .prefix = local_prefix, .entity_id = .{ .entity_key = .{ 0, 0, 9 }, .entity_kind = 0x07 } };
    h.up.on_reader_discovered(h.up.ctx, &.{
        .guid = local_reader,
        .participant_guid = .{ .prefix = local_prefix, .entity_id = Harness.participant.entity_id },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = &r_qos,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .origin = Harness.version(5),
        .raw_parameter_list = r,
    });
    try testing.expectEqual(@as(u32, 1), h.heard.readers);

    // Clearing preserves the configured guard cap; resetting limit to 0 restores default.
    h.gate.clear();
    try testing.expectEqual(@as(usize, 2), h.gate.table.max_guards);
    h.gate.setRemoteEndpointLimit(0, local_prefix);
    try testing.expectEqual(evidence.default_max_guards, h.gate.table.max_guards);
}
