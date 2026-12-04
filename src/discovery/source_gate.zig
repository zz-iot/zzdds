//! Between discovery's sources and the participant (docs/design/broker/
//! coexistence.md "One graph, separately retained evidence"): direct SPDP
//! and SEDP report through the gate's callbacks, the broker's view through
//! `broker`, and the participant hears one reconciled account of each remote
//! entity, as `evidence.Table` decides it.
//!
//! Evidence is admitted per source before it counts (`authorize`): today
//! all of it, as it arrives. Authentication and permissions decide it
//! here, for direct and broker evidence alike.
//!
//! A participant known only through the broker is told to the participant
//! with the locators its record announces; SPDP and SEDP do not learn it,
//! so no direct discovery traffic starts toward it.
//!
//! Lock order: a source's own locks, then the gate's, then the
//! participant's. Broker participant records are decoded before the gate's
//! lock, since decoding takes SPDP's.

const std = @import("std");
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
const VENDOR_ID = @import("../rtps/message/header.zig").VENDOR_ID;

/// Admits a source's evidence of an entity. Null admits all of it.
pub const Authorizer = struct {
    ctx: *anyopaque,
    admit: *const fn (ctx: *anyopaque, source: evidence.Source, kind: evidence.Kind, guid: [16]u8) bool,
};

pub const Gate = struct {
    alloc: std.mem.Allocator,
    spdp: *spdp.SpdpEndpoints,
    sedp: *sedp.SedpEndpoints,
    authorizer: ?Authorizer = null,
    mu: Mutex = .{},
    /// The participant's callbacks, while discovery runs.
    down: ?Callbacks = null,
    table: evidence.Table,
    /// Broker participants' data locators, for their endpoints' records.
    broker_locators: std.AutoHashMapUnmanaged([12]u8, spdp.SpdpEndpoints.DataLocators) = .empty,
    /// What sources report to: the gate.
    up: Callbacks,

    pub fn init(self: *Gate, alloc: std.mem.Allocator, sp: *spdp.SpdpEndpoints, se: *sedp.SedpEndpoints) void {
        self.* = .{
            .alloc = alloc,
            .spdp = sp,
            .sedp = se,
            .table = .init(alloc),
            .up = .{
                .ctx = self,
                .on_participant_discovered = onParticipantDiscovered,
                .on_participant_lost = onParticipantLost,
                .on_writer_discovered = onWriterDiscovered,
                .on_writer_lost = onWriterLost,
                .on_reader_discovered = onReaderDiscovered,
                .on_reader_lost = onReaderLost,
                .on_wlp_alive = onWlpAlive,
                .on_endpoint_removed = onEndpointRemoved,
            },
        };
    }

    pub fn deinit(self: *Gate) void {
        self.clear();
        self.table.deinit();
        self.broker_locators.deinit(self.alloc);
        self.mu.deinit();
    }

    fn clear(self: *Gate) void {
        var it = self.broker_locators.valueIterator();
        while (it.next()) |l| l.deinit(self.alloc);
        self.broker_locators.clearRetainingCapacity();
        self.table.deinit();
        self.table = .init(self.alloc);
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
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const guid = bytesOf(data.guid);
        const d = self.table.put(guid, .participant, .direct, heldOf(data.origin, data.raw_parameter_list), self.admitted(.direct, .participant, guid)) catch return;
        self.told(d, .participant, guid);
        if (d == .install) down.on_participant_discovered(down.ctx, data);
        if (d == .uninstall) self.participantGone(down, data.guid);
    }

    fn onParticipantLost(ctx: *anyopaque, guid: Guid) void {
        const self = fromCtx(ctx);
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
        const d = self.table.put(guid, .writer, .direct, heldOf(data.origin, data.raw_parameter_list), self.admitted(.direct, .writer, guid)) catch return;
        self.told(d, .writer, guid);
        if (d == .install) down.on_writer_discovered(down.ctx, data);
        if (d == .uninstall) down.on_writer_lost(down.ctx, data.guid);
    }

    fn onReaderDiscovered(ctx: *anyopaque, data: *const iface.ReaderData) void {
        const self = fromCtx(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        const guid = bytesOf(data.guid);
        const d = self.table.put(guid, .reader, .direct, heldOf(data.origin, data.raw_parameter_list), self.admitted(.direct, .reader, guid)) catch return;
        self.told(d, .reader, guid);
        if (d == .install) down.on_reader_discovered(down.ctx, data);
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

    // ── Broker source ────────────────────────────────────────────────────

    /// A change to what the broker's view holds. Not under a lock the
    /// sources' callbacks take.
    pub fn broker(self: *Gate, ev: *const iface.BrokerEvidence) void {
        const prefix: [12]u8 = ev.guid[0..12].*;
        const guid = guidOf(ev.guid);
        switch (ev.change) {
            .upsert => |u| switch (ev.kind) {
                .participant => self.brokerParticipant(guid, u.payload, u.vendor_id, u.version),
                .writer, .reader => {
                    self.mu.lock();
                    defer self.mu.unlock();
                    const down = self.down orelse return;
                    const kind: evidence.Kind = if (ev.kind == .writer) .writer else .reader;
                    // Its participant's record comes first in the view.
                    const locs = self.broker_locators.get(prefix) orelse return;
                    const d = self.table.put(ev.guid, kind, .broker, .{ .version = u.version, .digest = digest(u.payload) }, self.admitted(.broker, kind, ev.guid)) catch return;
                    self.told(d, kind, ev.guid);
                    switch (d) {
                        .install => {
                            var sink: Delivered = .{ .down = down };
                            self.sedp.deliverBrokerEndpoint(u.payload, kind == .writer, .{ .broker = .{
                                .version = u.version,
                                .unicast_for_data = locs.unicast,
                                .multicast_for_data = locs.multicast,
                                .zzdds = u.vendor_id.eql(VENDOR_ID),
                            } }, &sink.callbacks());
                            // A record its decoder drops is no evidence.
                            if (!sink.delivered) _ = self.table.withdraw(ev.guid, .broker);
                        },
                        .uninstall => if (kind == .writer) down.on_writer_lost(down.ctx, guid) else down.on_reader_lost(down.ctx, guid),
                        .none, .conflict => {},
                    }
                },
            },
            .remove => |removal| {
                self.mu.lock();
                defer self.mu.unlock();
                const down = self.down orelse return;
                switch (ev.kind) {
                    // A participant's removal is its departure: as a
                    // withdrawal of all the broker holds of it.
                    .participant => self.withdrawParticipant(down, prefix, .broker),
                    .writer, .reader => self.endpointRemovedLocked(down, guid, ev.kind == .writer, removal),
                }
            },
            .withdraw => switch (ev.kind) {
                .participant => {
                    self.mu.lock();
                    defer self.mu.unlock();
                    const down = self.down orelse return;
                    self.withdrawParticipant(down, prefix, .broker);
                },
                .writer, .reader => self.endpointWithdrawn(guid, ev.kind == .writer, .broker),
            },
        }
    }

    fn brokerParticipant(self: *Gate, guid: Guid, payload: []const u8, vendor_id: iface.VendorId, version: origin.Version) void {
        // Decoded before the gate's lock: decoding takes SPDP's.
        var kp = self.spdp.decodeBrokerParticipant(guid.prefix, payload, vendor_id, version) orelse return;
        defer kp.deinit();
        const locs: spdp.SpdpEndpoints.DataLocators = blk: {
            const uc = self.alloc.dupe(Locator, kp.data.default_unicast_locators_for_data) catch return;
            const mc = self.alloc.dupe(Locator, kp.data.default_multicast_locators_for_data) catch {
                self.alloc.free(uc);
                return;
            };
            break :blk .{ .unicast = uc, .multicast = mc };
        };
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return locs.deinit(self.alloc);
        const gop = self.broker_locators.getOrPut(self.alloc, guid.prefix.bytes) catch return locs.deinit(self.alloc);
        if (gop.found_existing) gop.value_ptr.deinit(self.alloc);
        gop.value_ptr.* = locs;
        const bytes = bytesOf(guid);
        const d = self.table.put(bytes, .participant, .broker, .{ .version = version, .digest = digest(payload) }, self.admitted(.broker, .participant, bytes)) catch return;
        self.told(d, .participant, bytes);
        if (d == .install) down.on_participant_discovered(down.ctx, &kp.data);
        if (d == .uninstall) self.participantGone(down, guid);
    }

    // ── Shared ───────────────────────────────────────────────────────────

    fn endpointWithdrawn(self: *Gate, guid: Guid, is_writer: bool, source: evidence.Source) void {
        self.mu.lock();
        defer self.mu.unlock();
        const down = self.down orelse return;
        if (self.table.withdraw(bytesOf(guid), source) == .uninstall) {
            if (is_writer) down.on_writer_lost(down.ctx, guid) else down.on_reader_lost(down.ctx, guid);
        }
    }

    fn endpointRemovedLocked(self: *Gate, down: Callbacks, guid: Guid, is_writer: bool, removal: origin.Version) void {
        const d = self.table.remove(bytesOf(guid), if (is_writer) .writer else .reader, removal) catch {
            // Without room for its guard, its source's evidence goes all
            // the same.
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
        if (source == .broker) if (self.broker_locators.fetchRemove(prefix)) |kv| kv.value.deinit(self.alloc);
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
        down.on_participant_lost(down.ctx, guid);
    }

    fn told(self: *const Gate, d: evidence.Decision, kind: evidence.Kind, guid: [16]u8) void {
        _ = self;
        if (d == .conflict) log.spdp.warn("discovery: conflicting evidence of {s} {x}: keeping what is installed", .{ @tagName(kind), guid });
    }
};

/// Learns whether a broker record's decoder delivered it.
const Delivered = struct {
    down: Callbacks,
    delivered: bool = false,

    fn callbacks(self: *Delivered) Callbacks {
        var c = self.down;
        c.ctx = self;
        c.on_writer_discovered = writer;
        c.on_reader_discovered = reader;
        return c;
    }

    fn writer(ctx: *anyopaque, data: *const iface.WriterData) void {
        const self: *Delivered = @ptrCast(@alignCast(ctx));
        self.delivered = true;
        self.down.on_writer_discovered(self.down.ctx, data);
    }

    fn reader(ctx: *anyopaque, data: *const iface.ReaderData) void {
        const self: *Delivered = @ptrCast(@alignCast(ctx));
        self.delivered = true;
        self.down.on_reader_discovered(self.down.ctx, data);
    }
};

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
