//! Aggregate freshness (docs/design/broker/protocol.md "Ordered aggregate
//! freshness"): the broker's capture of how long each member of a view
//! stays valid, and the client's deadlines from the markers it applies.
//!
//! The broker answers a FRESHNESS_QUERY with one marker: a common horizon H
//! that every member not listed holds at least, and an exception for each
//! member below it, with its own remaining lease. H is the largest value up
//! to the target whose exceptions fit both the client's exception count and
//! its marker byte budget; it drops, to zero if need be, rather than leave
//! a required exception out.
//!
//! The client grants each member a deadline from the query's send time and
//! its remaining duration, shortened for clock rate (`conservative`). A
//! deadline only moves later; a member holds its grant until the expiry is
//! taken, and is inactive without one.
//!
//! Not thread-safe: the owner serializes calls.

const std = @import("std");
const wire = @import("wire.zig");

const schema = wire.schema;

/// A member's origin: a participant incarnation.
pub const Origin = struct {
    participant_guid: [16]u8,
    incarnation: [16]u8,
};

// ── Broker: capture ──────────────────────────────────────────────────────

pub const Member = struct {
    origin: Origin,
    /// Until its registration's deadline, from the capture.
    remaining_ns: u64,
};

pub const Bounds = struct {
    /// The client's `maximum_freshness_exceptions`.
    max_exceptions: u32,
    /// The client's `maximum_freshness_marker_bytes`, of the marker body.
    max_marker_bytes: u64,
    /// The client's frame limit.
    max_frame_bytes: u64,
    /// The largest horizon granted.
    target_ns: u64,
};

/// The encoded FreshnessMarker body with `n` exceptions: three u64s and the
/// nonce, the sequence's DHEADER and count, then 40 bytes each.
pub fn markerBodyLen(n: usize) u64 {
    return 48 + 40 * @as(u64, n);
}

/// The established Frame a marker with `n` exceptions takes.
pub fn markerFrameLen(n: usize) u64 {
    return wire.frameLen(24 + markerBodyLen(n)) catch std.math.maxInt(u64);
}

/// The most exceptions a marker within `bounds` holds; null when not even
/// an empty one fits.
pub fn exceptionRoom(bounds: Bounds) ?usize {
    var n: usize = @min(bounds.max_exceptions, max_exceptions);
    while (true) : (n -= 1) {
        if (markerBodyLen(n) <= bounds.max_marker_bytes and markerFrameLen(n) <= bounds.max_frame_bytes) return n;
        if (n == 0) return null;
    }
}

/// What the wire's exception sequence holds at most.
pub const max_exceptions = 256;

pub const Capture = struct {
    horizon_ns: u64,
    /// The members below the horizon, least remaining first; a prefix of
    /// the sorted members.
    exceptions: []const Member,
};

/// Sorts `members` by remaining lease and picks the horizon and its
/// exceptions. Fails when `bounds` hold no marker at all.
pub fn capture(members: []Member, bounds: Bounds) error{MarkerTooLarge}!Capture {
    const room = exceptionRoom(bounds) orelse return error.MarkerTooLarge;
    std.mem.sort(Member, members, {}, struct {
        fn lt(_: void, a: Member, b: Member) bool {
            return a.remaining_ns < b.remaining_ns;
        }
    }.lt);
    // Below the target, each member is an exception.
    var below: usize = 0;
    while (below < members.len and members[below].remaining_ns < bounds.target_ns) below += 1;
    if (below <= room) return .{ .horizon_ns = bounds.target_ns, .exceptions = members[0..below] };
    // Too many: the horizon drops to the first member past the room, and
    // only those strictly below it are listed.
    const horizon = members[room].remaining_ns;
    var n: usize = 0;
    while (members[n].remaining_ns < horizon) n += 1;
    return .{ .horizon_ns = horizon, .exceptions = members[0..n] };
}

// ── Client: grants ───────────────────────────────────────────────────────

/// The relative clock-rate tolerance the client assumes, in parts per
/// million: the broker's clock runs at most this much faster than its own
/// over a grant (protocol.md "Query and marker").
pub const clock_tolerance_ppm = 1000;

/// `remaining_ns` on the broker's clock as a duration on the client's,
/// rounded down: remaining / (1 + epsilon).
pub fn conservative(remaining_ns: u64) u64 {
    return @intCast(@as(u128, remaining_ns) * 1_000_000 / (1_000_000 + clock_tolerance_ppm));
}

pub const Grants = struct {
    alloc: std.mem.Allocator,
    deadlines: std.AutoHashMapUnmanaged(Origin, u64) = .empty,

    pub fn init(alloc: std.mem.Allocator) Grants {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Grants) void {
        self.deadlines.deinit(self.alloc);
    }

    /// Whether `origin` holds a grant: from the one that activated it until
    /// its expiry is taken, or it is dropped.
    pub fn holds(self: *const Grants, origin: Origin) bool {
        return self.deadlines.contains(origin);
    }

    /// Grants `origin` validity until `t0` plus the conservative
    /// `remaining_ns`, if that is later than what it holds. A grant that
    /// gives nothing past `now` changes nothing. Returns whether `origin`
    /// holds a grant by it that it did not hold before.
    pub fn grant(self: *Grants, origin: Origin, t0: u64, remaining_ns: u64, now: u64) error{OutOfMemory}!bool {
        const d = conservative(remaining_ns);
        if (d == 0) return false;
        const at = t0 +| d;
        if (at <= now) return false;
        const gop = try self.deadlines.getOrPut(self.alloc, origin);
        if (gop.found_existing) {
            gop.value_ptr.* = @max(gop.value_ptr.*, at);
            return false;
        }
        gop.value_ptr.* = at;
        return true;
    }

    /// The member left the view: what it held goes, and a later member of
    /// the same incarnation starts without it.
    pub fn drop(self: *Grants, origin: Origin) void {
        _ = self.deadlines.remove(origin);
    }

    /// Removes one grant past `now` and returns its origin, if any.
    pub fn takeExpired(self: *Grants, now: u64) ?Origin {
        var it = self.deadlines.iterator();
        while (it.next()) |e| if (e.value_ptr.* <= now) {
            const o = e.key_ptr.*;
            self.deadlines.removeByPtr(e.key_ptr);
            return o;
        };
        return null;
    }

    /// The earliest deadline held.
    pub fn nextExpiry(self: *const Grants) ?u64 {
        var next: ?u64 = null;
        var it = self.deadlines.valueIterator();
        while (it.next()) |at| next = if (next) |n| @min(n, at.*) else at.*;
        return next;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn originOf(n: u8) Origin {
    return .{ .participant_guid = @splat(n), .incarnation = @splat(n +% 0x80) };
}

const ms = std.time.ns_per_ms;
const roomy: Bounds = .{ .max_exceptions = 8, .max_marker_bytes = 4096, .max_frame_bytes = 8192, .target_ns = 30_000 * ms };

test "marker body length matches the encoder" {
    var m: schema.FreshnessMarker = .{ .view_generation = 1, .challenge_nonce = @splat(3), .view_delivery_seq = 2, .common_remaining_lease_ns = 5 };
    var buf: [1024]u8 = undefined;
    for (0..4) |n| {
        const frame = try wire.writeEnvelope(&buf, .freshness_marker, @splat(1), &.{}, m);
        try testing.expectEqual(markerFrameLen(n), frame.len);
        m.exceptions.appendAssumeCapacity(.{ .participant_guid = @splat(4), .incarnation_id = @splat(5), .remaining_lease_ns = 7 });
    }
}

test "every member at or past the target: no exceptions, the target as horizon" {
    var members = [_]Member{
        .{ .origin = originOf(1), .remaining_ns = 40_000 * ms },
        .{ .origin = originOf(2), .remaining_ns = 30_000 * ms },
    };
    const c = try capture(&members, roomy);
    try testing.expectEqual(roomy.target_ns, c.horizon_ns);
    try testing.expectEqual(@as(usize, 0), c.exceptions.len);
}

test "members below the target are exceptions while they fit" {
    var members = [_]Member{
        .{ .origin = originOf(1), .remaining_ns = 40_000 * ms },
        .{ .origin = originOf(2), .remaining_ns = 0 },
        .{ .origin = originOf(3), .remaining_ns = 2_000 * ms },
    };
    const c = try capture(&members, roomy);
    try testing.expectEqual(roomy.target_ns, c.horizon_ns);
    try testing.expectEqual(@as(usize, 2), c.exceptions.len);
    try testing.expectEqual(originOf(2), c.exceptions[0].origin);
    try testing.expectEqual(@as(u64, 0), c.exceptions[0].remaining_ns);
    try testing.expectEqual(originOf(3), c.exceptions[1].origin);
}

test "past the exception room, the horizon drops to the first member that does not fit, and ties are not listed" {
    var bounds = roomy;
    bounds.max_exceptions = 2;
    var members = [_]Member{
        .{ .origin = originOf(1), .remaining_ns = 1_000 * ms },
        .{ .origin = originOf(2), .remaining_ns = 5_000 * ms },
        .{ .origin = originOf(3), .remaining_ns = 2_000 * ms },
        .{ .origin = originOf(4), .remaining_ns = 2_000 * ms },
    };
    const c = try capture(&members, bounds);
    // Sorted 1, 2, 2, 5 s: the third (2 s) is the horizon; only the 1 s
    // member is below it.
    try testing.expectEqual(@as(u64, 2_000 * ms), c.horizon_ns);
    try testing.expectEqual(@as(usize, 1), c.exceptions.len);
    try testing.expectEqual(originOf(1), c.exceptions[0].origin);
    // No room at all: the horizon is the least remaining.
    bounds.max_exceptions = 0;
    const none = try capture(&members, bounds);
    try testing.expectEqual(@as(u64, 1_000 * ms), none.horizon_ns);
    try testing.expectEqual(@as(usize, 0), none.exceptions.len);
}

test "the marker byte budget and frame limit bound the exceptions too" {
    var bounds = roomy;
    bounds.max_marker_bytes = markerBodyLen(1);
    var members = [_]Member{
        .{ .origin = originOf(1), .remaining_ns = 1_000 * ms },
        .{ .origin = originOf(2), .remaining_ns = 2_000 * ms },
        .{ .origin = originOf(3), .remaining_ns = 3_000 * ms },
    };
    const c = try capture(&members, bounds);
    try testing.expectEqual(@as(u64, 2_000 * ms), c.horizon_ns);
    try testing.expectEqual(@as(usize, 1), c.exceptions.len);
    bounds = roomy;
    bounds.max_frame_bytes = markerFrameLen(2);
    try testing.expectEqual(@as(?usize, 2), exceptionRoom(bounds));
    bounds.max_marker_bytes = markerBodyLen(0) - 1;
    try testing.expectError(error.MarkerTooLarge, capture(&members, bounds));
}

test "an empty view has a marker at the target" {
    const c = try capture(&.{}, roomy);
    try testing.expectEqual(roomy.target_ns, c.horizon_ns);
    try testing.expectEqual(@as(usize, 0), c.exceptions.len);
}

test "conservative durations round down for the clock tolerance" {
    try testing.expectEqual(@as(u64, 0), conservative(0));
    try testing.expectEqual(@as(u64, 0), conservative(1));
    try testing.expectEqual(@as(u64, 999_002_997), conservative(1_000_002_000));
    try testing.expectEqual(@as(u64, 1_000_000_000), conservative(1_001_000_000));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64) / 1001 * 1000), conservative(std.math.maxInt(u64) / 1001 * 1001));
}

test "grants only move later, a zero or elapsed one grants nothing, and expiry takes each" {
    var g = Grants.init(testing.allocator);
    defer g.deinit();
    const a = originOf(1);
    const b = originOf(2);
    const s = std.time.ns_per_s;
    try testing.expect(!try g.grant(a, 10 * s, 0, 10 * s));
    // Elapsed by the time it applies.
    try testing.expect(!try g.grant(a, 10 * s, 1_001 * ms, 12 * s));
    try testing.expect(!g.holds(a));
    try testing.expect(try g.grant(a, 10 * s, 5_005 * ms, 12 * s));
    try testing.expect(g.holds(a));
    try testing.expectEqual(@as(?u64, 15 * s), g.nextExpiry());
    // Held already: a shorter grant does not shorten it, a longer one
    // extends it, and neither is new.
    try testing.expect(!try g.grant(a, 11 * s, 1_001 * ms, 11 * s));
    try testing.expectEqual(@as(?u64, 15 * s), g.nextExpiry());
    try testing.expect(!try g.grant(a, 12 * s, 7_007 * ms, 12 * s));
    try testing.expectEqual(@as(?u64, 19 * s), g.nextExpiry());
    try testing.expect(try g.grant(b, 12 * s, 2_002 * ms, 12 * s));
    try testing.expectEqual(@as(?Origin, null), g.takeExpired(13 * s));
    // Past its deadline, still held until its expiry is taken; a grant
    // then extends it without being new.
    try testing.expect(!try g.grant(b, 14 * s, 1_001 * ms, 14 * s + 1));
    try testing.expectEqual(@as(?Origin, null), g.takeExpired(14 * s + 1));
    try testing.expectEqual(@as(?Origin, b), g.takeExpired(15 * s));
    try testing.expectEqual(@as(?Origin, null), g.takeExpired(15 * s));
    try testing.expect(!g.holds(b));
    g.drop(a);
    try testing.expect(!g.holds(a));
    try testing.expectEqual(@as(?u64, null), g.nextExpiry());
}

test "out of memory grants nothing" {
    var g = Grants.init(testing.failing_allocator);
    defer g.deinit();
    try testing.expectError(error.OutOfMemory, g.grant(originOf(1), 0, std.time.ns_per_s, 0));
    try testing.expect(!g.holds(originOf(1)));
}
