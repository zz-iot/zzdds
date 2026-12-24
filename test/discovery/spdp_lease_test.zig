//! SPDP lease-expiry tests using ManualClock.
//!
//! These tests exercise the participant-discovery and lease-eviction paths of
//! SpdpEndpoints without starting the timer thread or a real network. The
//! ManualClock lets us jump forward in time deterministically.

const std = @import("std");
const zzdds = @import("zzdds");

const spdp_mod = zzdds.spdp_discovery;
const iface = zzdds.discovery;
const time_mod = zzdds.util.time;
const mock_tr = zzdds.mock_transport;

const SpdpEndpoints = spdp_mod.SpdpEndpoints;
const ManualClock = time_mod.ManualClock;
const MockNetwork = mock_tr.MockNetwork;
const MockTransport = mock_tr.MockTransport;
const Locator = mock_tr.Locator;
const GuidPrefix = iface.GuidPrefix;
const Guid = iface.Guid;
const Callbacks = iface.Callbacks;
const ParticipantAnnouncement = iface.ParticipantAnnouncement;
const ParticipantData = iface.ParticipantData;
const WriterData = iface.WriterData;
const ReaderData = iface.ReaderData;

const testing = std.testing;

// ── Helpers ───────────────────────────────────────────────────────────────────

fn prefix(b: u8) GuidPrefix {
    return .{ .bytes = @as([12]u8, @splat(b)) };
}

/// Build a minimal PL-CDR-LE SPDP participant payload with the given GUID
/// prefix and lease duration.
fn buildPayload(alloc: std.mem.Allocator, p: GuidPrefix, lease_ms: u32) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    // PL_CDR_LE encapsulation header
    try buf.appendSlice(alloc, &.{ 0x00, 0x03, 0x00, 0x00 });

    // PID_PARTICIPANT_GUID (0x0050), length = 16
    try buf.appendSlice(alloc, &.{ 0x50, 0x00, 0x10, 0x00 });
    try buf.appendSlice(alloc, &p.bytes);
    try buf.appendSlice(alloc, &.{ 0x00, 0x00, 0x01, 0xc1 }); // participant entity_id

    // PID_PARTICIPANT_LEASE_DURATION (0x0002), length = 8: RTPS seconds + fraction.
    const lease = time_mod.RtpsDuration.fromDuration(.{
        .sec = @intCast(lease_ms / 1000),
        .nanosec = (lease_ms % 1000) * 1_000_000,
    });
    try buf.appendSlice(alloc, &.{ 0x02, 0x00, 0x08, 0x00 });
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(i32, &tmp, lease.seconds, .little);
    try buf.appendSlice(alloc, &tmp);
    std.mem.writeInt(u32, &tmp, lease.fraction, .little);
    try buf.appendSlice(alloc, &tmp);

    // PID_SENTINEL (0x0001), length = 0
    try buf.appendSlice(alloc, &.{ 0x01, 0x00, 0x00, 0x00 });

    return buf.toOwnedSlice(alloc);
}

/// Like buildPayload, but also encodes a single PID_METATRAFFIC_UNICAST_LOCATOR
/// (0x0032, length 24: kind[4] + port[4] + address[16]) so the decoded
/// KnownParticipant has a real locator to target for a unicast retransmit.
fn buildPayloadWithLocator(alloc: std.mem.Allocator, p: GuidPrefix, lease_ms: u32, loc: Locator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    try buf.appendSlice(alloc, &.{ 0x00, 0x03, 0x00, 0x00 });

    try buf.appendSlice(alloc, &.{ 0x50, 0x00, 0x10, 0x00 });
    try buf.appendSlice(alloc, &p.bytes);
    try buf.appendSlice(alloc, &.{ 0x00, 0x00, 0x01, 0xc1 });

    const lease = time_mod.RtpsDuration.fromDuration(.{
        .sec = @intCast(lease_ms / 1000),
        .nanosec = (lease_ms % 1000) * 1_000_000,
    });
    try buf.appendSlice(alloc, &.{ 0x02, 0x00, 0x08, 0x00 });
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(i32, &tmp, lease.seconds, .little);
    try buf.appendSlice(alloc, &tmp);
    std.mem.writeInt(u32, &tmp, lease.fraction, .little);
    try buf.appendSlice(alloc, &tmp);

    // PID_METATRAFFIC_UNICAST_LOCATOR (0x0032), length = 24
    try buf.appendSlice(alloc, &.{ 0x32, 0x00, 0x18, 0x00 });
    const wire = loc.toRtpsWire();
    var tmp4: [4]u8 = undefined;
    std.mem.writeInt(i32, &tmp4, wire.kind, .little);
    try buf.appendSlice(alloc, &tmp4);
    std.mem.writeInt(u32, &tmp4, wire.port, .little);
    try buf.appendSlice(alloc, &tmp4);
    try buf.appendSlice(alloc, &wire.address);

    try buf.appendSlice(alloc, &.{ 0x01, 0x00, 0x00, 0x00 });

    return buf.toOwnedSlice(alloc);
}

// ── Event tracker ─────────────────────────────────────────────────────────────

const Tracker = struct {
    routes_changed: u32 = 0,
    discovered: u32 = 0,
    lost: u32 = 0,
    lost_guid: ?Guid = null,

    fn cbs(self: *Tracker) Callbacks {
        return .{
            .ctx = self,
            .on_participant_discovered = onDiscovered,
            .on_participant_routes_changed = onRoutesChanged,
            .on_participant_lost = onLost,
            .on_writer_discovered = noopWd,
            .on_writer_lost = noopGuid,
            .on_reader_discovered = noopRd,
            .on_reader_lost = noopGuid,
            .on_wlp_alive = noopWlpAlive,
        };
    }

    fn noopWlpAlive(_: *anyopaque, _: GuidPrefix, _: u8) void {}

    fn onRoutesChanged(ctx: *anyopaque, _: *const ParticipantData) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.routes_changed += 1;
    }

    fn onDiscovered(ctx: *anyopaque, _: *const ParticipantData) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.discovered += 1;
    }

    fn onLost(ctx: *anyopaque, guid: Guid) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.lost += 1;
        self.lost_guid = guid;
    }

    fn noopWd(_: *anyopaque, _: *const WriterData) void {}
    fn noopRd(_: *anyopaque, _: *const ReaderData) void {}
    fn noopGuid(_: *anyopaque, _: Guid) void {}
};

// ── Tests ─────────────────────────────────────────────────────────────────────

test "SPDP: processSpdpPayload fires on_participant_discovered" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const peer = prefix(0xCC);
    const payload = try buildPayload(alloc, peer, 500);
    defer alloc.free(payload);

    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });

    try testing.expectEqual(@as(u32, 1), tr.discovered);
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: an announcement relayed before start is dropped, and its peer discovered when it announces again" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());

    const peer = prefix(0xCD);
    const payload = try buildPayload(alloc, peer, 5000);
    defer alloc.free(payload);

    // SEDP listens before SPDP starts, and relays a peer's unicast
    // announcement that arrives meanwhile.
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });

    var tr = Tracker{};
    const c = tr.cbs();
    const ann: ParticipantAnnouncement = .{
        .guid = .{ .prefix = prefix(0x11), .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0xc1 } },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 5000,
        .builtin_endpoint_set = 0,
    };
    try spdp.start(&ann, &c);
    try testing.expectEqual(@as(u32, 0), tr.discovered);

    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);
}

test "SPDP: lease expiry fires on_participant_lost" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const peer = prefix(0xDD);
    // lease_ms = 100 → expires_ns = clock(0) + 100ms = 100_000_000 ns
    const payload = try buildPayload(alloc, peer, 100);
    defer alloc.free(payload);

    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);

    // T=99ms: not yet expired
    clock.set(99 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 0), tr.lost);

    // T=100ms: at expiry boundary → evicted
    clock.set(100 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), tr.lost);
    try testing.expect(tr.lost_guid != null);
    try testing.expect(tr.lost_guid.?.prefix.eql(peer));
}

test "SPDP: re-announcement before expiry refreshes lease" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const peer = prefix(0xEE);
    const payload = try buildPayload(alloc, peer, 100);
    defer alloc.free(payload);

    // Initial announcement at T=0: expires at T=100.
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // At T=80ms the peer re-announces: expires_ns refreshed to 80ms+100ms=180ms.
    clock.set(80 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=110ms: would have expired under old lease but not the refreshed one.
    clock.set(110 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 0), tr.lost);

    // T=180ms: now expired.
    clock.set(180 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), tr.lost);
}

test "SPDP: removePeer fires on_participant_lost" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const peer = prefix(0xAA);
    const payload = try buildPayload(alloc, peer, 1000);
    defer alloc.free(payload);

    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);

    spdp_mod.SpdpEndpoints.removePeer(spdp, peer);
    try testing.expectEqual(@as(u32, 1), tr.lost);
    try testing.expect(tr.lost_guid.?.prefix.eql(peer));

    // Removing again (not found) is a no-op.
    spdp_mod.SpdpEndpoints.removePeer(spdp, peer);
    try testing.expectEqual(@as(u32, 1), tr.lost);
}

test "SPDP: checkLeases triggers probe when silence exceeds threshold" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    // Start at 1ms so last_seen_ns is positive (avoids the guard in checkLeases).
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const ProbeTracker = struct {
        count: u32 = 0,
        last_prefix: ?GuidPrefix = null,
        fn start(ctx: *anyopaque, pfx: GuidPrefix, _: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            self.last_prefix = pfx;
        }
    };
    var pt = ProbeTracker{};
    spdp.setBeginProbeFn(&pt, ProbeTracker.start);

    // Peer announces at T=1ms with 60-second lease.
    const peer = prefix(0xBB);
    const payload = try buildPayload(alloc, peer, 60_000);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);

    // Re-announce at T=1001ms: interval=1000ms → observed_interval_ns=1000ms.
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=4001ms: silence = 4001-1001 = 3000ms = 3×1s → probe fires.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);
    try testing.expect(pt.last_prefix.?.eql(peer));
    // Peer is NOT evicted (lease is 60s, only ~4s elapsed).
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: same-SN redelivery does not skew observed interval or last_seen_ns" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const ProbeTracker = struct {
        count: u32 = 0,
        fn start(ctx: *anyopaque, _: GuidPrefix, _: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var pt = ProbeTracker{};
    spdp.setBeginProbeFn(&pt, ProbeTracker.start);

    // Peer announces at T=1ms with 60-second lease.
    const peer = prefix(0xEE);
    const payload = try buildPayload(alloc, peer, 60_000);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // Genuine re-announce at T=1001ms (SN=2): interval=1000ms → observed_interval_ns=1000ms.
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // A redundant copy of the same sample (same SN=2) arrives late, at T=1050ms,
    // as if via a slower secondary interface. If last_seen_ns were bumped to this
    // duplicate's arrival time instead of staying anchored to T=1001ms, the next
    // silence calculation below would be shifted by 49ms.
    clock.set(1050 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=4001ms: silence from the *genuine* announcement at T=1001ms is exactly
    // 3000ms = 3×1000ms → probe fires. Under the bug (anchor shifted to 1050ms)
    // silence would only be 2951ms and the probe would not fire yet.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: implausibly-short interval floor does not skew last_seen_ns either" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const ProbeTracker = struct {
        count: u32 = 0,
        fn start(ctx: *anyopaque, _: GuidPrefix, _: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var pt = ProbeTracker{};
    spdp.setBeginProbeFn(&pt, ProbeTracker.start);

    // Peer announces at T=1ms with 60-second lease.
    const peer = prefix(0xFF);
    const payload = try buildPayload(alloc, peer, 60_000);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // Genuine re-announce at T=1001ms (SN=2): interval=1000ms → observed_interval_ns=1000ms.
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // A peer that bumps the SN on every redundant per-interface copy (rather than
    // reusing it) resends with a NEW SN=3 at T=1011ms — only 10ms later, well under
    // MIN_PLAUSIBLE_INTERVAL_NS (50ms). If last_seen_ns were bumped to this arrival
    // time instead of staying anchored to T=1001ms, the silence calculation below
    // would be shifted by 10ms.
    clock.set(1011 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 3, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=4001ms: silence from the *genuine* announcement at T=1001ms is exactly
    // 3000ms = 3×1000ms → probe fires. Under the bug (anchor shifted to 1011ms)
    // silence would only be 2990ms and the probe would not fire yet.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: checkLeases uses 5s fallback when no interval observed" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    // Start at 1ms so last_seen_ns is positive.
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const ProbeTracker = struct {
        count: u32 = 0,
        fn start(ctx: *anyopaque, _: GuidPrefix, _: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var pt = ProbeTracker{};
    spdp.setBeginProbeFn(&pt, ProbeTracker.start);

    // Single announcement at T=1ms with 60s lease (no re-announce → observed_interval_ns stays 0).
    const peer = prefix(0xCC);
    const payload = try buildPayload(alloc, peer, 60_000);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=4900ms: silence = 4899ms < 5000ms → no probe yet.
    clock.set(4_900 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 0), pt.count);

    // T=5001ms: silence = 5000ms >= 5s → probe fires.
    clock.set(5_001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: onProbeResult alive refreshes expiry and clears probe" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const ProbeTracker = struct {
        count: u32 = 0,
        fn start(ctx: *anyopaque, _: GuidPrefix, _: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var pt = ProbeTracker{};
    spdp.setBeginProbeFn(&pt, ProbeTracker.start);

    const peer = prefix(0xDD);
    const payload = try buildPayload(alloc, peer, 600_000);
    defer alloc.free(payload);

    // Announce at T=1ms, re-announce at T=1001ms → interval = 1000ms.
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=4001ms: silence = 3000ms = 3×1s → probe fires.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);
    try testing.expectEqual(@as(u32, 0), tr.lost);

    // Probe result: alive=true → peer stays, probe_active cleared.
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, true);
    try testing.expectEqual(@as(u32, 0), tr.lost);

    // Another checkLeases at T=4001ms: last_seen_ns updated to T=4001ms,
    // silence resets to 0 → no new probe.
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);

    // Stale result (probe_active is false) → silently ignored.
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: a participant is lost when the last attempt of its liveness probe fails" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const ProbeTracker = struct {
        count: u32 = 0,
        fn start(ctx: *anyopaque, _: GuidPrefix, _: i64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var pt = ProbeTracker{};
    spdp.setBeginProbeFn(&pt, ProbeTracker.start);

    const peer = prefix(0xFF);
    const payload = try buildPayload(alloc, peer, 600_000);
    defer alloc.free(payload);

    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // T=4001ms: probe fires (silence=3000ms=3×1s); its attempt fails at 5001ms.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pt.count);

    // Each failed attempt but the last starts another, failing 1s later.
    comptime std.debug.assert(spdp_mod.PROBE_ATTEMPTS == 3);
    clock.set(5001 * std.time.ns_per_ms);
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 2), pt.count);
    try testing.expectEqual(@as(u32, 0), tr.lost);
    // The other SEDP writer's report of the same attempt: not another.
    clock.set(5100 * std.time.ns_per_ms);
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 2), pt.count);
    clock.set(6001 * std.time.ns_per_ms);
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 3), pt.count);
    try testing.expectEqual(@as(u32, 0), tr.lost);

    // The last attempt fails: participant evicted.
    clock.set(7001 * std.time.ns_per_ms);
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 3), pt.count);
    try testing.expectEqual(@as(u32, 1), tr.lost);
    try testing.expect(tr.lost_guid.?.prefix.eql(peer));

    // Stale dead result for unknown prefix → no-op.
    spdp_mod.SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 1), tr.lost);
}

test "SPDP: SEDP-traffic-seen heuristic retransmits unicast on re-announcement until SEDP is seen" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();

    // "self": the SpdpEndpoints under test, sending real StatelessWriter traffic.
    const self_loc = Locator.udp4(.{ 127, 0, 0, 1 }, 7411);
    const self_locs = [_]Locator{self_loc};
    const self_mt = try MockTransport.init(alloc, net, &self_locs);
    defer self_mt.deinit();

    // "peer": only used to observe what self_mt sends it. IP-based routing in
    // MockNetwork means any packet addressed to this IP lands in its queue,
    // regardless of destination port, so no receive handler is needed.
    const peer_loc = Locator.udp4(.{ 127, 0, 0, 2 }, 7412);
    const peer_locs = [_]Locator{peer_loc};
    const peer_mt = try MockTransport.init(alloc, net, &peer_locs);
    defer peer_mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, self_mt.transport(), 0, 3000);
    defer spdp.deinit();

    // Start at 1ms (not 0) and advance by 100ms between re-announcements so
    // each one clears MIN_PLAUSIBLE_INTERVAL_NS (50ms) and is recognized as a
    // genuine re-announcement, not a same-timestamp/implausible-interval
    // duplicate — see "same-SN duplicate" test below for that path.
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();

    const local = ParticipantAnnouncement{
        .guid = .{ .prefix = prefix(0x01), .entity_id = iface.EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &self_locs,
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    // No multicast locators and no initial_peers → the writer starts with zero
    // registered reader locators, so start()'s own initial sendAll() sends
    // nothing. The 100ms per-step clock advances below stay far short of the
    // 3000ms announcement period, so the background timer thread never fires a
    // periodic/fast-announce reannounce() during this test either — every
    // observed send below comes from the heuristic under test.
    try spdp.start(&local, &c);
    defer spdp.stop();

    const peer = prefix(0xCC);
    const payload = try buildPayloadWithLocator(alloc, peer, 60_000, peer_loc);
    defer alloc.free(payload);

    // First announcement (is_new): registers the peer's locator and arms
    // fast-announce, but does not itself send anything.
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);
    try testing.expectEqual(@as(usize, 0), peer_mt.queueLen());

    // Genuine re-announcement (100ms later) while sedp_seen is still false →
    // targeted unicast retransmit.
    clock.set(101 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 1), peer_mt.queueLen());

    // Still no SEDP traffic observed → retransmits again on the next genuine re-announcement.
    clock.set(201 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 3, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 2), peer_mt.queueLen());

    // SEDP finally observes real endpoint traffic from this peer.
    spdp_mod.SpdpEndpoints.markSedpSeen(spdp, peer);

    // Further re-announcements no longer trigger a retransmit.
    clock.set(301 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 4, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(401 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 5, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 2), peer_mt.queueLen());
}

test "SPDP: SEDP-traffic-seen heuristic does not retransmit on same-SN duplicate redelivery" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();

    const self_loc = Locator.udp4(.{ 127, 0, 0, 1 }, 7421);
    const self_locs = [_]Locator{self_loc};
    const self_mt = try MockTransport.init(alloc, net, &self_locs);
    defer self_mt.deinit();

    const peer_loc = Locator.udp4(.{ 127, 0, 0, 2 }, 7422);
    const peer_locs = [_]Locator{peer_loc};
    const peer_mt = try MockTransport.init(alloc, net, &peer_locs);
    defer peer_mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, self_mt.transport(), 0, 3000);
    defer spdp.deinit();

    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();

    const local = ParticipantAnnouncement{
        .guid = .{ .prefix = prefix(0x02), .entity_id = iface.EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &self_locs,
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };
    try spdp.start(&local, &c);
    defer spdp.stop();

    const peer = prefix(0xDD);
    const payload = try buildPayloadWithLocator(alloc, peer, 60_000, peer_loc);
    defer alloc.free(payload);

    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 0), peer_mt.queueLen());

    // Genuine re-announcement (SN=2) at T=101ms → one retransmit.
    clock.set(101 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 1), peer_mt.queueLen());

    // A multi-homed peer's redundant copy of the SAME sample (same SN=2)
    // arrives moments later via a second local interface. This must NOT be
    // treated as a genuine re-announcement, so no second retransmit fires.
    clock.set(105 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 1), peer_mt.queueLen());

    // An implausibly-fast "new" SN (peer bumps SN per redundant copy instead of
    // reusing it) arrives 10ms later — well under MIN_PLAUSIBLE_INTERVAL_NS
    // (50ms). Also must not trigger a second retransmit.
    clock.set(115 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 3, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(@as(usize, 1), peer_mt.queueLen());
}

// ── Regression: start() must not leak the writer on partial-init failure ──
//
// Greptile review (PR #86): the self.writer-publish race fix (see spdp.zig's
// `start()`) restructured writer setup to build a local `new_writer` and only
// publish it to `self.writer` (under `self.mu`) once fully configured. That
// left a gap: if a `try` between `StatelessWriter.init` and the publish
// fails (encodeSpdpParticipant, the initial cache write, or a reader-locator
// registration are all allocation points), `new_writer` was already
// allocated but never reachable from `self.writer` and never freed. Fixed
// with an ownership-transfer `errdefer` (`writer_published` guard). This
// test forces the allocation immediately after the writer's own `create`
// (i.e. the first allocation start() makes on its behalf, inside
// encodeSpdpParticipant) to fail, and relies on `testing.allocator`'s
// leak detection to catch a regression.
test "SPDP: start() does not leak the writer when a later allocation fails" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    var tr = Tracker{};
    const c = tr.cbs();

    const local = ParticipantAnnouncement{
        .guid = .{ .prefix = prefix(0x03), .entity_id = iface.EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 10_000,
        .builtin_endpoint_set = 0,
    };

    // alloc_index 0 is StatelessWriter.init's own `alloc.create(Self)` (its
    // HistoryCache/reader_locators fields don't allocate until first used) --
    // that must succeed so `new_writer` exists and this test actually
    // exercises the post-creation failure path. alloc_index 1 is the next
    // allocation start() makes (inside encodeSpdpParticipant), which must
    // fail and trigger the errdefer.
    var fa = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    spdp.alloc = fa.allocator();
    defer spdp.alloc = alloc;

    try testing.expectError(error.OutOfMemory, spdp.start(&local, &c));
}

test "SPDP: foreign explicit domain neither installs nor refreshes a participant" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;
    const peer = prefix(0xCC);
    const payload = try buildPayload(alloc, peer, 500);
    defer alloc.free(payload);
    var foreign: std.ArrayList(u8) = .empty;
    defer foreign.deinit(alloc);
    try foreign.appendSlice(alloc, payload[0..4]);
    try foreign.appendSlice(alloc, &.{ 0x0f, 0, 4, 0, 7, 0, 0, 0 });
    try foreign.appendSlice(alloc, payload[4..]);
    spdp.processSpdpPayload(peer, 1, foreign.items, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(@as(u32, 0), tr.discovered);
    try testing.expectEqual(@as(usize, 0), spdp.known.count());
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0, 0 } });
    const expiry = spdp.known.get(peer).?.expires_ns;
    spdp.processSpdpPayload(peer, 2, foreign.items, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(expiry, spdp.known.get(peer).?.expires_ns);
    try testing.expectEqual(@as(i64, 1), spdp.known.get(peer).?.last_writer_sn);
    try testing.expectEqual(@as(u32, 1), tr.discovered);
}

/// `payload` with a PID_DOMAIN_TAG of `tag` (at most 7 bytes) after its
/// encapsulation header.
fn withDomainTag(alloc: std.mem.Allocator, payload: []const u8, tag: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, payload[0..4]);
    try out.appendSlice(alloc, &.{ 0x14, 0x40, 12, 0, @intCast(tag.len + 1), 0, 0, 0 });
    var value: [8]u8 = @splat(0);
    @memcpy(value[0..tag.len], tag);
    try out.appendSlice(alloc, &value);
    try out.appendSlice(alloc, payload[4..]);
    return out.toOwnedSlice(alloc);
}

test "SPDP: a different domain tag neither installs nor refreshes a participant" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(0);
    spdp.setClock(clock.clock());
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;
    spdp.domain_tag = try alloc.dupe(u8, "blue");

    const peer = prefix(0xCD);
    const untagged = try buildPayload(alloc, peer, 500);
    defer alloc.free(untagged);
    const blue = try withDomainTag(alloc, untagged, "blue");
    defer alloc.free(blue);
    const blue_upper = try withDomainTag(alloc, untagged, "Blue");
    defer alloc.free(blue_upper);
    const red = try withDomainTag(alloc, untagged, "red");
    defer alloc.free(red);

    // Untagged and differently tagged (case included) peers are not ours.
    spdp.processSpdpPayload(peer, 1, untagged, .{ .bytes = .{ 0, 0 } });
    spdp.processSpdpPayload(peer, 1, blue_upper, .{ .bytes = .{ 0, 0 } });
    spdp.processSpdpPayload(peer, 1, red, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(@as(u32, 0), tr.discovered);
    try testing.expectEqual(@as(usize, 0), spdp.known.count());

    spdp.processSpdpPayload(peer, 1, blue, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);
    try testing.expectEqualStrings("blue", spdp.known.get(peer).?.data.domain_tag);
    const expiry = spdp.known.get(peer).?.expires_ns;

    // Another tag later does not refresh its lease.
    clock.advance(100 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, red, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(expiry, spdp.known.get(peer).?.expires_ns);
    try testing.expectEqual(@as(i64, 1), spdp.known.get(peer).?.last_writer_sn);
}

test "SPDP: an untagged participant ignores a tagged one" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    const peer = prefix(0xCE);
    const untagged = try buildPayload(alloc, peer, 500);
    defer alloc.free(untagged);
    const tagged = try withDomainTag(alloc, untagged, "x");
    defer alloc.free(tagged);
    spdp.processSpdpPayload(peer, 1, tagged, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(@as(usize, 0), spdp.known.count());
    spdp.processSpdpPayload(peer, 2, untagged, .{ .bytes = .{ 0, 0 } });
    try testing.expectEqual(@as(u32, 1), tr.discovered);
}

test "SPDP: every way of losing a participant reports it to SEDP, then to DCPS, in order" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());

    // Both layers append to one log, so the order they hear it in shows.
    // Every report must also come with lifecycle_mu held, which is what keeps
    // a loss and the rediscovery after it from reaching them out of order.
    const Log = struct {
        buf: [8]u8 = undefined,
        len: usize = 0,
        sedp_prefix: ?GuidPrefix = null,
        spdp: *SpdpEndpoints,
        reported_unordered: bool = false,
        fn add(self: *@This(), c: u8) void {
            if (self.spdp.lifecycle_mu.tryLock()) {
                self.spdp.lifecycle_mu.unlock();
                self.reported_unordered = true;
            }
            self.buf[self.len] = c;
            self.len += 1;
        }
        fn discovered(ctx: *anyopaque, _: *const ParticipantData) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.add('+');
        }
        fn sedpLost(ctx: *anyopaque, pfx: GuidPrefix) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sedp_prefix = pfx;
            self.add('S');
        }
        fn dcpsLost(ctx: *anyopaque, _: Guid) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.add('D');
        }
        fn take(self: *@This()) []const u8 {
            defer self.len = 0;
            return self.buf[0..self.len];
        }
    };
    var log = Log{ .spdp = spdp };
    var tr = Tracker{};
    var c = tr.cbs();
    c.ctx = &log;
    c.on_participant_lost = Log.dcpsLost;
    c.on_participant_discovered = Log.discovered;
    spdp.callbacks = &c;
    spdp.setSedp(&log, Log.discovered, Log.sedpLost);
    const NoProbe = struct {
        fn start(_: *anyopaque, _: GuidPrefix, _: i64) void {}
    };
    var no_probe: u8 = 0;
    spdp.setBeginProbeFn(&no_probe, NoProbe.start);

    const peer = prefix(0xE1);
    const payload = try buildPayload(alloc, peer, 1_000);
    defer alloc.free(payload);

    // Lease expiry.
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqualStrings("++", log.take());
    clock.set(2_000 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqualStrings("SD", log.take());
    try testing.expect(log.sedp_prefix.?.eql(peer));

    // BYE.
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });
    _ = log.take();
    SpdpEndpoints.removePeer(spdp, peer);
    try testing.expectEqualStrings("SD", log.take());

    // A liveness probe that fails. Marked outstanding directly: with this
    // 1s lease, the lease would run out before checkLeases' 5s probe
    // fallback (no interval observed yet) started one.
    spdp.processSpdpPayload(peer, 3, payload, .{ .bytes = .{ 0x00, 0x00 } });
    _ = log.take();
    spdp.known.getPtr(peer).?.probe_active = true;
    // Its last attempt.
    spdp.known.getPtr(peer).?.probe_failures = spdp_mod.PROBE_ATTEMPTS - 1;
    SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqualStrings("SD", log.take());

    try testing.expect(!log.reported_unordered);
}

test "SPDP: a failed probe that a re-announcement already answered loses nothing" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;
    const NoProbe = struct {
        fn start(_: *anyopaque, _: GuidPrefix, _: i64) void {}
    };
    var no_probe: u8 = 0;
    spdp.setBeginProbeFn(&no_probe, NoProbe.start);

    const peer = prefix(0xE2);
    const payload = try buildPayload(alloc, peer, 60_000);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // Silence starts a probe; the peer re-announces before the SEDP writers'
    // probe deadline passes, and their failure report arrives afterwards.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expect(spdp.known.get(peer).?.probe_active);
    clock.set(4100 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 3, payload, .{ .bytes = .{ 0x00, 0x00 } });
    SpdpEndpoints.onProbeResult(spdp, peer, false);

    try testing.expectEqual(@as(u32, 0), tr.lost);
    try testing.expect(spdp.known.contains(peer));
}

/// Counts the liveness probes SPDP starts.
const ProbeCounter = struct {
    count: u32 = 0,
    fn start(ctx: *anyopaque, _: GuidPrefix, _: i64) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.count += 1;
    }
};

test "SPDP: a failed probe attempt is not tried again once the participant's lease has run out" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;
    var pc = ProbeCounter{};
    spdp.setBeginProbeFn(&pc, ProbeCounter.start);

    // A 4.5s lease, last renewed at 1001ms: it runs out at 5501ms.
    const peer = prefix(0xE3);
    const payload = try buildPayload(alloc, peer, 4_500);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 1), pc.count);

    // Its first attempt fails after the lease has run out.
    clock.set(5600 * std.time.ns_per_ms);
    SpdpEndpoints.onProbeResult(spdp, peer, false);
    try testing.expectEqual(@as(u32, 1), pc.count);
    try testing.expectEqual(@as(u32, 1), tr.lost);
}

test "SPDP: a probe answered after a failed attempt keeps the participant, and the next probe has every attempt" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;
    var pc = ProbeCounter{};
    spdp.setBeginProbeFn(&pc, ProbeCounter.start);

    const peer = prefix(0xE4);
    const payload = try buildPayload(alloc, peer, 600_000);
    defer alloc.free(payload);
    spdp.processSpdpPayload(peer, 1, payload, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(1001 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, payload, .{ .bytes = .{ 0x00, 0x00 } });

    // Probed at 4001ms; its first attempt fails, the second is answered.
    clock.set(4001 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    clock.set(5001 * std.time.ns_per_ms);
    SpdpEndpoints.onProbeResult(spdp, peer, false);
    clock.set(5500 * std.time.ns_per_ms);
    SpdpEndpoints.onProbeResult(spdp, peer, true);
    try testing.expectEqual(@as(u32, 2), pc.count);
    try testing.expect(!spdp.known.get(peer).?.probe_active);

    // Silent again: the next probe (at 5500 + 3s) fails only after all its
    // attempts.
    clock.set(8500 * std.time.ns_per_ms);
    _ = spdp.checkLeases();
    try testing.expectEqual(@as(u32, 3), pc.count);
    var t_ms: i64 = 9500;
    for (0..spdp_mod.PROBE_ATTEMPTS) |_| {
        try testing.expectEqual(@as(u32, 0), tr.lost);
        clock.set(t_ms * std.time.ns_per_ms);
        SpdpEndpoints.onProbeResult(spdp, peer, false);
        t_ms += 1000;
    }
    try testing.expectEqual(@as(u32, 1), tr.lost);
}

test "SPDP: checkLeases returns when the next check is due -- the earliest lease expiry or probe start -- and null once no participant remains" {
    const alloc = testing.allocator;

    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();

    const ms = std.time.ns_per_ms;
    // Not at 0: a participant last seen at 0 counts as never timed.
    const t0 = 1_000 * ms;
    var clock = ManualClock.init(t0);
    spdp.setClock(clock.clock());

    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;

    // Short: its lease expires before any probe would start.
    const short = try buildPayload(alloc, prefix(0xA1), 100);
    defer alloc.free(short);
    // Long: silent past the 5 s probe trigger long before its lease ends.
    const long = try buildPayload(alloc, prefix(0xA2), 60_000);
    defer alloc.free(long);
    spdp.processSpdpPayload(prefix(0xA1), 1, short, .{ .bytes = .{ 0x00, 0x00 } });
    spdp.processSpdpPayload(prefix(0xA2), 1, long, .{ .bytes = .{ 0x00, 0x00 } });

    try testing.expectEqual(@as(?i64, t0 + 100 * ms), spdp.checkLeases());

    clock.set(t0 + 100 * ms);
    try testing.expectEqual(@as(?i64, t0 + 5_000 * ms), spdp.checkLeases());
    try testing.expectEqual(@as(u32, 1), tr.lost);

    // The probe starts; the lease is all that is left to check.
    clock.set(t0 + 5_000 * ms);
    try testing.expectEqual(@as(?i64, t0 + 60_000 * ms), spdp.checkLeases());

    clock.set(t0 + 60_000 * ms);
    try testing.expectEqual(@as(?i64, null), spdp.checkLeases());
    try testing.expectEqual(@as(u32, 2), tr.lost);
}

// ── Locator changes ───────────────────────────────────────────────────────────

/// Counts what SPDP reports to SEDP.
const SedpTracker = struct {
    discovered: u32 = 0,
    lost: u32 = 0,
    fn onDiscovered(ctx: *anyopaque, _: *const ParticipantData) void {
        const self: *SedpTracker = @ptrCast(@alignCast(ctx));
        self.discovered += 1;
    }
    fn onLost(ctx: *anyopaque, _: GuidPrefix) void {
        const self: *SedpTracker = @ptrCast(@alignCast(ctx));
        self.lost += 1;
    }
};

/// The SPDP announcement of participant `p`, received at `meta`.
fn encodeAnnouncement(alloc: std.mem.Allocator, p: GuidPrefix, meta: Locator) ![]u8 {
    const metas = [_]Locator{meta};
    return spdp_mod.encodeSpdpParticipant(alloc, &.{
        .guid = .{ .prefix = p, .entity_id = iface.EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &metas,
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 60_000,
        .builtin_endpoint_set = 0,
    });
}

test "SPDP: a known participant announcing new locators has SEDP match it afresh, and only then" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const spdp = try SpdpEndpoints.init(alloc, mt.transport(), 0, 3000);
    defer spdp.deinit();
    var clock = ManualClock.init(std.time.ns_per_ms);
    spdp.setClock(clock.clock());
    var tr = Tracker{};
    const c = tr.cbs();
    spdp.callbacks = &c;
    var st = SedpTracker{};
    spdp.setSedp(&st, SedpTracker.onDiscovered, SedpTracker.onLost);

    const peer = prefix(0xA1);
    const old_loc = Locator.udp4(.{ 127, 0, 0, 0xA1 }, 7410);
    const new_loc = Locator.udp4(.{ 127, 0, 1, 0xA1 }, 7410);
    const at_old = try encodeAnnouncement(alloc, peer, old_loc);
    defer alloc.free(at_old);
    const at_new = try encodeAnnouncement(alloc, peer, new_loc);
    defer alloc.free(at_new);

    spdp.processSpdpPayload(peer, 1, at_old, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 1 }, st);
    // The same locators again: nothing for SEDP.
    clock.set(101 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, at_old, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 1 }, st);

    // New ones: SEDP drops its proxies and matches it again.
    clock.set(201 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 3, at_new, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 2, .lost = 1 }, st);
    try testing.expectEqualSlices(Locator, &.{new_loc}, spdp.known.get(peer).?.data.metatraffic_unicast_locators);

    // Its duplicate, and later announcements with them: nothing more.
    spdp.processSpdpPayload(peer, 3, at_new, .{ .bytes = .{ 0x00, 0x00 } });
    clock.set(301 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 4, at_new, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 2, .lost = 1 }, st);

    // An older announcement delivered late, from the old interface: out of
    // date, it changes nothing.
    clock.set(351 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 2, at_old, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 2, .lost = 1 }, st);
    try testing.expectEqualSlices(Locator, &.{new_loc}, spdp.known.get(peer).?.data.metatraffic_unicast_locators);
    try testing.expectEqual(@as(i64, 4), spdp.known.get(peer).?.last_writer_sn);

    // One whose sequence number is unknown cannot be placed, so it counts as
    // current; a newer one is processed as usual.
    clock.set(401 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, -1, at_old, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 3, .lost = 2 }, st);
    clock.set(501 * std.time.ns_per_ms);
    spdp.processSpdpPayload(peer, 5, at_new, .{ .bytes = .{ 0x00, 0x00 } });
    try testing.expectEqual(SedpTracker{ .discovered = 4, .lost = 3 }, st);
    try testing.expectEqualSlices(Locator, &.{new_loc}, spdp.known.get(peer).?.data.metatraffic_unicast_locators);

    // Each change also reaches the service proxies.
    try testing.expectEqual(@as(u32, 3), tr.routes_changed);
    // DCPS heard of it once, and never lost it.
    try testing.expectEqual(@as(u32, 1), tr.discovered);
    try testing.expectEqual(@as(u32, 0), tr.lost);
}

test "SPDP: new locators are announced at once, and a peer learns them" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const group = [_]Locator{Locator.udp4(.{ 239, 255, 0, 1 }, 7400)};

    const Side = struct {
        mt: *MockTransport,
        spdp: *SpdpEndpoints,
        tr: Tracker = .{},
        cbs: Callbacks = undefined,
    };
    var sides: [2]Side = undefined;
    for (&sides, [_]u8{ 0xB1, 0xB2 }) |*s, p| {
        s.* = .{
            .mt = try MockTransport.init(alloc, net, &.{Locator.udp4(.{ 127, 0, 0, p }, 7410)}),
            .spdp = try SpdpEndpoints.init(alloc, s.mt.transport(), 0, 3000),
        };
        s.cbs = s.tr.cbs();
    }
    defer for (&sides) |*s| {
        s.spdp.stop();
        s.spdp.deinit();
        s.mt.deinit();
    };
    // B first: an announcement sent before a peer joins the group is lost,
    // and A sends its first as it starts.
    const prefixes = [_]u8{ 0xB1, 0xB2 };
    for ([_]usize{ 1, 0 }) |i| {
        const s = &sides[i];
        const p = prefixes[i];
        const meta = [_]Locator{Locator.udp4(.{ 127, 0, 0, p }, 7410)};
        const data = [_]Locator{Locator.udp4(.{ 127, 0, 0, p }, 7411)};
        try s.spdp.start(&.{
            .guid = .{ .prefix = prefix(p), .entity_id = iface.EntityIds.participant },
            .domain_id = 0,
            .name = "",
            .metatraffic_unicast_locators = &meta,
            .metatraffic_multicast_locators = &group,
            .default_unicast_locators = &data,
            .default_multicast_locators = &.{},
            .lease_duration_ms = 60_000,
            .builtin_endpoint_set = 0,
        }, &s.cbs);
    }
    net.deliverAll();
    const b = sides[1].spdp;
    try testing.expect(b.known.contains(prefix(0xB1)));

    // A's host moved: one call announces it, with no timer.
    const new_meta = Locator.udp4(.{ 127, 0, 1, 0xB1 }, 7410);
    const new_data = Locator.udp4(.{ 127, 0, 1, 0xB1 }, 7411);
    try sides[0].spdp.updateLocators(&.{new_meta}, &.{new_data});
    net.deliverAll();
    const seen = b.known.get(prefix(0xB1)).?.data;
    try testing.expectEqualSlices(Locator, &.{new_meta}, seen.metatraffic_unicast_locators);
    try testing.expectEqualSlices(Locator, &.{new_data}, seen.default_unicast_locators);
    try testing.expectEqual(@as(u32, 1), sides[1].tr.discovered);
}

test "SPDP: a participant's USER_DATA is announced, a change at once, and a peer reports each change to DCPS" {
    const alloc = testing.allocator;
    const net = try MockNetwork.init(alloc);
    defer net.deinit();
    const group = [_]Locator{Locator.udp4(.{ 239, 255, 0, 1 }, 7400)};

    const Side = struct {
        mt: *MockTransport,
        spdp: *SpdpEndpoints,
        tr: Tracker = .{},
        cbs: Callbacks = undefined,
    };
    var sides: [2]Side = undefined;
    for (&sides, [_]u8{ 0xC1, 0xC2 }) |*s, p| {
        s.* = .{
            .mt = try MockTransport.init(alloc, net, &.{Locator.udp4(.{ 127, 0, 0, p }, 7410)}),
            .spdp = try SpdpEndpoints.init(alloc, s.mt.transport(), 0, 3000),
        };
        s.cbs = s.tr.cbs();
    }
    defer for (&sides) |*s| {
        s.spdp.stop();
        s.spdp.deinit();
        s.mt.deinit();
    };
    // B first, as in the locators test above.
    const prefixes = [_]u8{ 0xC1, 0xC2 };
    for ([_]usize{ 1, 0 }) |i| {
        const s = &sides[i];
        const p = prefixes[i];
        const meta = [_]Locator{Locator.udp4(.{ 127, 0, 0, p }, 7410)};
        try s.spdp.start(&.{
            .guid = .{ .prefix = prefix(p), .entity_id = iface.EntityIds.participant },
            .domain_id = 0,
            .name = "",
            .user_data = if (i == 0) "u-1" else "",
            .metatraffic_unicast_locators = &meta,
            .metatraffic_multicast_locators = &group,
            .default_unicast_locators = &.{},
            .default_multicast_locators = &.{},
            .lease_duration_ms = 60_000,
            .builtin_endpoint_set = 0,
        }, &s.cbs);
    }
    net.deliverAll();
    const b = sides[1].spdp;
    try testing.expectEqualSlices(u8, "u-1", b.known.get(prefix(0xC1)).?.data.user_data);
    try testing.expectEqual(@as(u32, 1), sides[1].tr.discovered);

    // A change: one call announces it, and B reports the participant again.
    try sides[0].spdp.updateUserData(&.{ 0, 0xfa, 'u' });
    net.deliverAll();
    try testing.expectEqualSlices(u8, &.{ 0, 0xfa, 'u' }, b.known.get(prefix(0xC1)).?.data.user_data);
    try testing.expectEqual(@as(u32, 2), sides[1].tr.discovered);

    // Announced again unchanged: nothing to report.
    try sides[0].spdp.updateUserData(&.{ 0, 0xfa, 'u' });
    net.deliverAll();
    try testing.expectEqual(@as(u32, 2), sides[1].tr.discovered);

    // Cleared: sent without the PID, and reported empty.
    try sides[0].spdp.updateUserData(&.{});
    net.deliverAll();
    try testing.expectEqual(@as(usize, 0), b.known.get(prefix(0xC1)).?.data.user_data.len);
    try testing.expectEqual(@as(u32, 3), sides[1].tr.discovered);
    try testing.expectEqual(@as(u32, 0), sides[1].tr.lost);
}
