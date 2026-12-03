//! The shared-memory inbox (`docs/design/shmem-inbox-transport.md`): one per
//! participant, which other participants on the host write RTPS messages
//! into. It is a header, a lane table and the lanes, each lane a
//! single-producer, single-consumer byte ring that one producer participant
//! claims. This file knows only the layout and the lock-free protocol over
//! it; mapping the inbox and ringing the doorbell belong to the platform
//! layer and the transport.
//!
//! The owner formats the inbox and is its only consumer (`Consumer`). A
//! producer attaches to it, claims a lane, and writes records into that lane
//! alone (`Producer`). Every access to the shared bytes is an atomic or a
//! copy, and nothing a producer writes can make the consumer read outside
//! the inbox, so a broken producer spoils only its own lane.
//!
//! Every atomic is of 32 bits, which every target with shared memory has
//! lock-free, 32-bit ones included: the lane holders are 32-bit participant
//! keys, and the rings count bytes modulo 2^32.

const std = @import("std");
const iface = @import("../interface.zig");

pub const IoVec = iface.IoVec;

/// A participant key, as the lane table holds it: nonzero.
pub const Key = u32;

/// The layout version, which a participant's `shmem` locator also carries.
/// Bump it whenever the layout or the protocol over it changes.
pub const version: u32 = 2;

/// "zzib", little-endian.
const magic: u32 = 0x6269_7a7a;

/// The largest message a record holds.
pub const max_message = iface.Transport.max_flattened_send;

/// Fields that different parties write sit on separate lines of this size:
/// 128 bytes, the larger of the common cache line sizes, so the layout is
/// the same on every target.
const line = 128;

/// Records, and so positions in a ring, are multiples of this.
const record_align = 8;
/// A record's header: its message length, then padding to `record_align`.
const record_header = 8;
/// A record length that means "skip to the start of the ring".
const wrap_marker: u32 = std.math.maxInt(u32);

const sleeping_offset = line;
const holders_offset = 2 * line;

pub const Config = struct {
    /// The most producer participants the inbox takes at once.
    lanes: u32 = 32,
    /// Each lane's ring, in bytes: a power of two, so that a position in the
    /// ring is a count modulo its size, even across the count's wrap.
    lane_bytes: u32 = 256 * 1024,

    pub const max_lanes = 1024;
    pub const min_lane_bytes = 4 * max_message;
    pub const max_lane_bytes = 64 * 1024 * 1024;

    comptime {
        std.debug.assert(std.math.isPowerOfTwo(min_lane_bytes));
    }

    /// Within the limits, and small enough to map: on a 32-bit target, a
    /// whole inbox at the limits wouldn't fit in the address space.
    pub fn valid(self: Config) bool {
        if (!(self.lanes >= 1 and self.lanes <= max_lanes and
            self.lane_bytes >= min_lane_bytes and self.lane_bytes <= max_lane_bytes and
            std.math.isPowerOfTwo(self.lane_bytes))) return false;
        // At most 1024 lanes of 64 MiB and their controls: well within 64 bits.
        const total = @as(u64, dataOffset(self.lanes)) + @as(u64, self.lanes) * self.lane_bytes;
        return total <= std.math.maxInt(usize);
    }

    /// The bytes an inbox with this configuration takes.
    pub fn size(self: Config) usize {
        std.debug.assert(self.valid());
        return dataOffset(self.lanes) + @as(usize, self.lanes) * self.lane_bytes;
    }
};

fn controlsOffset(lanes: u32) usize {
    return std.mem.alignForward(usize, holders_offset + @as(usize, lanes) * @sizeOf(Key), line);
}

fn dataOffset(lanes: u32) usize {
    return controlsOffset(lanes) + @as(usize, lanes) * 2 * line;
}

const A32 = std.atomic.Value(u32);

/// A view of an inbox's bytes. Every party that maps the inbox has its own.
pub const Inbox = struct {
    base: [*]align(line) u8,
    lanes: u32,
    lane_bytes: u32,

    /// Formats `bytes` as an empty inbox. Only its owner does this, once,
    /// before anyone else can know of it. `bytes` must be zeroed, as a new
    /// mapping is, and at least `config.size()` long.
    pub fn format(bytes: []align(line) u8, config: Config) Inbox {
        std.debug.assert(bytes.len >= config.size());
        const self: Inbox = .{ .base = bytes.ptr, .lanes = config.lanes, .lane_bytes = config.lane_bytes };
        std.mem.writeInt(u32, bytes[4..8], version, .little);
        std.mem.writeInt(u32, bytes[8..12], config.lanes, .little);
        std.mem.writeInt(u32, bytes[12..16], config.lane_bytes, .little);
        // Last, so a reader that sees the magic sees the rest.
        self.at(A32, 0).store(magic, .release);
        return self;
    }

    pub const AttachError = error{
        /// Not an inbox, or one with another layout version.
        BadInbox,
    };

    /// Views an inbox that its owner formatted.
    pub fn attach(bytes: []align(line) u8) AttachError!Inbox {
        if (bytes.len < holders_offset) return error.BadInbox;
        const probe: Inbox = .{ .base = bytes.ptr, .lanes = 0, .lane_bytes = 0 };
        if (probe.at(A32, 0).load(.acquire) != magic) return error.BadInbox;
        if (std.mem.readInt(u32, bytes[4..8], .little) != version) return error.BadInbox;
        const config: Config = .{
            .lanes = std.mem.readInt(u32, bytes[8..12], .little),
            .lane_bytes = std.mem.readInt(u32, bytes[12..16], .little),
        };
        if (!config.valid() or config.size() > bytes.len) return error.BadInbox;
        return .{ .base = bytes.ptr, .lanes = config.lanes, .lane_bytes = config.lane_bytes };
    }

    fn at(self: Inbox, comptime T: type, offset: usize) *T {
        return @ptrCast(@alignCast(self.base + offset));
    }

    fn sleeping(self: Inbox) *A32 {
        return self.at(A32, sleeping_offset);
    }

    /// Lane `i`'s holder: 0 when free, otherwise the producer's key.
    fn holder(self: Inbox, i: u32) *A32 {
        return self.at(A32, holders_offset + @as(usize, i) * @sizeOf(Key));
    }

    /// Lane `i`'s `head`: bytes the consumer has taken, ever, modulo 2^32.
    /// Only the consumer writes it.
    fn head(self: Inbox, i: u32) *A32 {
        return self.at(A32, controlsOffset(self.lanes) + @as(usize, i) * 2 * line);
    }

    /// Lane `i`'s `tail`: bytes producers have published, ever, modulo
    /// 2^32. Only the lane's holder writes it.
    fn tail(self: Inbox, i: u32) *A32 {
        return self.at(A32, controlsOffset(self.lanes) + @as(usize, i) * 2 * line + line);
    }

    fn ring(self: Inbox, i: u32) []u8 {
        const start = dataOffset(self.lanes) + @as(usize, i) * self.lane_bytes;
        return self.base[start..][0..self.lane_bytes];
    }

    /// Claims a lane for the producer `key`: the one it already holds, or
    /// else a free one. Null when every lane is held by someone else.
    pub fn claim(self: Inbox, key: Key) ?Producer {
        std.debug.assert(key != 0);
        var i: u32 = 0;
        while (i < self.lanes) : (i += 1) {
            if (self.holder(i).load(.acquire) == key) return self.producer(i);
        }
        i = 0;
        while (i < self.lanes) : (i += 1) {
            // Acquire: the consumer reset the lane's counters before it freed
            // it.
            if (self.holder(i).cmpxchgStrong(0, key, .acq_rel, .acquire) == null) return self.producer(i);
        }
        return null;
    }

    fn producer(self: Inbox, i: u32) Producer {
        return .{
            .inbox = self,
            .lane = i,
            .tail = self.tail(i).load(.monotonic),
            .head = self.head(i).load(.acquire),
        };
    }
};

/// The bytes a record of a `len`-byte message takes.
fn recordSize(len: usize) usize {
    return record_header + std.mem.alignForward(usize, len, record_align);
}

pub const Publish = enum {
    /// The lane hadn't room, and the message was dropped.
    full,
    /// Published, and the consumer is awake or about to look again.
    published,
    /// Published, and the consumer is asleep: ring its doorbell.
    ring,
};

/// A producer's hold on one lane. Only one `Producer` may write a lane at a
/// time: the transport serializes sends from its threads to one inbox.
pub const Producer = struct {
    inbox: Inbox,
    lane: u32,
    /// This producer's own `tail`, which only it writes.
    tail: u32,
    /// The consumer's `head` as last seen: free space is at least what it
    /// shows, so it is reloaded only when a record wouldn't fit.
    head: u32,

    /// Copies `iovecs` into the lane as one record and publishes it. A lane
    /// whose counters make no sense, which only a broken consumer leaves,
    /// is full.
    pub fn publish(self: *Producer, iovecs: []const IoVec) error{MessageTooLarge}!Publish {
        var len: usize = 0;
        for (iovecs) |iov| len += iov.len;
        if (len > max_message) return error.MessageTooLarge;
        const ring = self.inbox.ring(self.lane);
        if (self.tail % record_align != 0) return .full;
        const size = recordSize(len);
        const pos: usize = @intCast(self.tail % ring.len);
        const to_end = ring.len - pos;
        const wraps = size > to_end;
        const need = if (wraps) to_end + size else size;
        if (need > self.room(ring.len)) {
            self.head = self.inbox.head(self.lane).load(.acquire);
            if (need > self.room(ring.len)) return .full;
        }
        var at = pos;
        if (wraps) {
            std.mem.writeInt(u32, ring[pos..][0..4], wrap_marker, .little);
            at = 0;
        }
        std.mem.writeInt(u32, ring[at..][0..4], @intCast(len), .little);
        var dst = at + record_header;
        for (iovecs) |iov| {
            @memcpy(ring[dst..][0..iov.len], iov.base[0..iov.len]);
            dst += iov.len;
        }
        self.tail +%= @intCast(need);
        // The handshake (see `Consumer.sleep`): publish, then look.
        self.inbox.tail(self.lane).store(self.tail, .seq_cst);
        return if (self.inbox.sleeping().load(.seq_cst) != 0) .ring else .published;
    }

    fn room(self: *const Producer, ring_len: usize) usize {
        const used = self.tail -% self.head;
        return if (used > ring_len) 0 else ring_len - used;
    }
};

/// A record the consumer is reading, in place in its lane.
pub const Record = struct {
    lane: u32,
    message: []const u8,
    /// The lane's `head` once this record is taken.
    next: u32,
};

pub const Next = union(enum) {
    empty,
    record: Record,
    /// The lane's holder published something that isn't records. What it
    /// held was discarded; the transport should hang up on that producer.
    corrupt: u32,
};

/// The owner's side of its inbox. There is one, in one thread.
pub const Consumer = struct {
    inbox: Inbox,
    /// The lane `next` looks at first, so lanes take turns.
    cursor: u32 = 0,
    /// Whether this consumer has set `sleeping`.
    asleep: bool = false,

    pub fn init(inbox: Inbox) Consumer {
        return .{ .inbox = inbox };
    }

    /// The next record, taking lanes in turn. It stays in its lane until
    /// `take`; until then, `next` returns it again.
    pub fn next(self: *Consumer) Next {
        var n: u32 = 0;
        while (n < self.inbox.lanes) : (n += 1) {
            const i = (self.cursor + n) % self.inbox.lanes;
            const head = self.inbox.head(i).load(.monotonic);
            const tail = self.inbox.tail(i).load(.acquire);
            if (tail == head) continue;
            if (self.record(i, head, tail)) |r| {
                self.cursor = i;
                return .{ .record = r };
            }
            self.inbox.head(i).store(tail, .release);
            return .{ .corrupt = i };
        }
        return .empty;
    }

    fn record(self: *Consumer, i: u32, head: u32, tail: u32) ?Record {
        const ring = self.inbox.ring(i);
        // An aligned head keeps every header read inside the ring.
        const avail = tail -% head;
        if (head % record_align != 0 or avail > ring.len or avail % record_align != 0) return null;
        var pos: usize = @intCast(head % ring.len);
        var skip: usize = 0;
        var len = std.mem.readInt(u32, ring[pos..][0..4], .little);
        if (len == wrap_marker) {
            skip = ring.len - pos;
            if (skip >= avail) return null;
            pos = 0;
            len = std.mem.readInt(u32, ring[0..4], .little);
        }
        if (len > max_message) return null;
        const size = recordSize(len);
        if (size > ring.len - pos or skip + size > avail) return null;
        return .{
            .lane = i,
            .message = ring[pos + record_header ..][0..len],
            .next = head +% @as(u32, @intCast(skip + size)),
        };
    }

    /// Frees `r`'s space for its producer, and moves on to the next lane.
    pub fn take(self: *Consumer, r: Record) void {
        self.inbox.head(r.lane).store(r.next, .release);
        self.cursor = (r.lane + 1) % self.inbox.lanes;
    }

    /// Lane `i`'s holder: the producer's key, or 0 when the lane is free.
    pub fn holderOf(self: *const Consumer, i: u32) Key {
        return self.inbox.holder(i).load(.acquire);
    }

    /// Whether lane `i` holds anything not yet taken.
    pub fn pending(self: *const Consumer, i: u32) bool {
        return self.inbox.tail(i).load(.acquire) != self.inbox.head(i).load(.monotonic);
    }

    /// The lane `key` holds, if any.
    pub fn laneOf(self: *const Consumer, key: Key) ?u32 {
        std.debug.assert(key != 0);
        var i: u32 = 0;
        while (i < self.inbox.lanes) : (i += 1) {
            if (self.inbox.holder(i).load(.acquire) == key) return i;
        }
        return null;
    }

    /// Frees lane `i` for another producer, discarding whatever it still
    /// holds. Its producer must have stopped: it hung up or died. A record
    /// of this lane from `next` must not be taken afterwards.
    ///
    /// The lane's counters start again from 0, whatever its last producer
    /// left in them. The next producer sees them once it claims the lane.
    pub fn free(self: *Consumer, i: u32) void {
        const inbox = self.inbox;
        inbox.head(i).store(0, .monotonic);
        inbox.tail(i).store(0, .monotonic);
        inbox.holder(i).store(0, .release);
    }

    /// Before waiting for the doorbell: says the consumer is asleep, then
    /// looks at every lane once more. True when all are empty, so it may
    /// wait. False when a record arrived meanwhile: it is awake again and
    /// should carry on.
    ///
    /// With `Producer.publish` this is a handshake. The consumer stores
    /// `sleeping` then loads each `tail`; a producer stores its `tail` then
    /// loads `sleeping`. All four are sequentially consistent, so either
    /// this sees the record or the producer sees `sleeping` and rings.
    pub fn sleep(self: *Consumer) bool {
        self.inbox.sleeping().store(1, .seq_cst);
        self.asleep = true;
        var i: u32 = 0;
        while (i < self.inbox.lanes) : (i += 1) {
            if (self.inbox.tail(i).load(.seq_cst) != self.inbox.head(i).load(.monotonic)) {
                self.wake();
                return false;
            }
        }
        return true;
    }

    /// Says the consumer is awake, before it reads again. Only the consumer
    /// clears `sleeping`: a producer that cleared it could die before
    /// ringing, and no later producer would ring.
    pub fn wake(self: *Consumer) void {
        if (!self.asleep) return;
        self.inbox.sleeping().store(0, .seq_cst);
        self.asleep = false;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const platform = @import("platform.zig");

const small: Config = .{ .lanes = 4, .lane_bytes = Config.min_lane_bytes };

fn newInbox(config: Config) ![]align(line) u8 {
    const bytes = try testing.allocator.alignedAlloc(u8, .fromByteUnits(line), config.size());
    @memset(bytes, 0);
    return bytes;
}

fn piece(bytes: []const u8) IoVec {
    return .{ .base = bytes.ptr, .len = bytes.len };
}

fn pattern(buf: []u8, seed: u64) []u8 {
    for (buf, 0..) |*b, i| b.* = @truncate(seed *% 31 +% i);
    return buf;
}

/// Takes the next record, which must hold `want`.
fn expectNext(c: *Consumer, want: []const u8) !void {
    const n = c.next();
    try testing.expect(n == .record);
    try testing.expectEqualSlices(u8, want, n.record.message);
    c.take(n.record);
}

test "an inbox attaches only when formatted with this layout" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    try testing.expectError(error.BadInbox, Inbox.attach(bytes));
    const owner = Inbox.format(bytes, small);
    const other = try Inbox.attach(bytes);
    try testing.expectEqual(owner, other);
    try testing.expectError(error.BadInbox, Inbox.attach(bytes[0 .. bytes.len - 8]));
    std.mem.writeInt(u32, bytes[4..8], version + 1, .little);
    try testing.expectError(error.BadInbox, Inbox.attach(bytes));
}

test "configurations outside the limits are invalid" {
    try testing.expect((Config{}).valid());
    try testing.expectEqual(8 * 1024 * 1024 + dataOffset(32), (Config{}).size());
    try testing.expect(!(Config{ .lanes = 0 }).valid());
    try testing.expect(!(Config{ .lanes = Config.max_lanes + 1 }).valid());
    try testing.expect(!(Config{ .lane_bytes = Config.min_lane_bytes - 8 }).valid());
    try testing.expect(!(Config{ .lane_bytes = Config.min_lane_bytes + 4 }).valid());
    // Record-aligned, but not a power of two.
    try testing.expect(!(Config{ .lane_bytes = Config.min_lane_bytes + 8 }).valid());
    try testing.expect((Config{ .lane_bytes = 2 * Config.min_lane_bytes }).valid());
    try testing.expect(!(Config{ .lane_bytes = 2 * Config.max_lane_bytes }).valid());
    // 4 GiB of lanes: too much for a 32-bit address space.
    try testing.expectEqual(@bitSizeOf(usize) > 32, (Config{ .lanes = 64, .lane_bytes = Config.max_lane_bytes }).valid());
}

test "records arrive whole and in order, gathered from several pieces" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    var p = (try Inbox.attach(bytes)).claim(7).?;
    try testing.expect(c.next() == .empty);
    try testing.expectEqual(Publish.published, try p.publish(&.{ piece("RTPS"), piece(""), piece("-one") }));
    try testing.expectEqual(Publish.published, try p.publish(&.{piece("two")}));
    try testing.expectEqual(Publish.published, try p.publish(&.{}));
    try expectNext(&c, "RTPS-one");
    try expectNext(&c, "two");
    try expectNext(&c, "");
    try testing.expect(c.next() == .empty);
}

test "a record stays in place until taken" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    var p = (try Inbox.attach(bytes)).claim(7).?;
    _ = try p.publish(&.{piece("held")});
    const first = c.next();
    try testing.expectEqualSlices(u8, "held", first.record.message);
    try testing.expectEqual(first, c.next());
    c.take(first.record);
    try testing.expect(c.next() == .empty);
}

test "a message larger than the largest is refused" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    _ = Inbox.format(bytes, small);
    var p = (try Inbox.attach(bytes)).claim(7).?;
    var big: [max_message + 1]u8 = undefined;
    try testing.expectError(error.MessageTooLarge, p.publish(&.{piece(&big)}));
    _ = try p.publish(&.{piece(big[0..max_message])});
}

test "a lane fills exactly, drops past full, and takes more once drained" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    var p = (try Inbox.attach(bytes)).claim(7).?;
    // Records of 8 KiB exactly fill the 256 KiB lane.
    var buf: [8 * 1024 - record_header]u8 = undefined;
    const per_lane = small.lane_bytes / (8 * 1024);
    var i: u64 = 0;
    while (i < per_lane) : (i += 1) {
        try testing.expectEqual(Publish.published, try p.publish(&.{piece(pattern(&buf, i))}));
    }
    try testing.expectEqual(Publish.full, try p.publish(&.{piece("")}));
    var want: [buf.len]u8 = undefined;
    try expectNext(&c, pattern(&want, 0));
    try testing.expectEqual(Publish.published, try p.publish(&.{piece(pattern(&buf, per_lane))}));
    try testing.expectEqual(Publish.full, try p.publish(&.{piece("")}));
    i = 1;
    while (i <= per_lane) : (i += 1) try expectNext(&c, pattern(&want, i));
    try testing.expect(c.next() == .empty);
}

test "records that don't fit before the ring's end wrap, many times over" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    var p = (try Inbox.attach(bytes)).claim(7).?;
    var buf: [max_message]u8 = undefined;
    var want: [max_message]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    const rand = prng.random();
    var sent: u64 = 0;
    var got: u64 = 0;
    var wraps: u64 = 0;
    var last_tail: u32 = 0;
    while (got < 2000) {
        // Publish until full, then take a few, so the lane stays near full.
        const len = rand.uintAtMost(usize, max_message);
        switch (try p.publish(&.{piece(pattern(buf[0..len], sent))})) {
            .full => {
                var k = rand.intRangeAtMost(u32, 1, 3);
                while (k > 0 and got < sent) : (k -= 1) {
                    const n = c.next();
                    try testing.expectEqualSlices(u8, pattern(want[0..n.record.message.len], got), n.record.message);
                    c.take(n.record);
                    got += 1;
                }
            },
            else => {
                if (p.tail / small.lane_bytes != last_tail / small.lane_bytes) wraps += 1;
                last_tail = p.tail;
                sent += 1;
            },
        }
    }
    try testing.expect(wraps > 100);
}

test "a lane's 32-bit counts wrap past 2^32, its records with them" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    const inbox = try Inbox.attach(bytes);
    // A lane whose counts are 16 KiB short of wrapping: the ring's position
    // is the count modulo its size, which divides 2^32.
    const start: u32 = 0 -% @as(u32, 16 * 1024);
    inbox.head(0).store(start, .release);
    inbox.tail(0).store(start, .release);
    var p = inbox.claim(1).?;
    var buf: [6000]u8 = undefined;
    var want: [buf.len]u8 = undefined;
    var i: u64 = 0;
    while (i < 40) : (i += 1) {
        try testing.expectEqual(Publish.published, try p.publish(&.{piece(pattern(&buf, i))}));
        try expectNext(&c, pattern(&want, i));
    }
    try testing.expect(p.tail < start); // wrapped
    try testing.expectEqual(p.tail, inbox.head(0).load(.monotonic));
    try testing.expect(c.next() == .empty);
}

test "lanes are claimed once per producer, and freed for another" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    const inbox = try Inbox.attach(bytes);
    var lanes: [small.lanes]u32 = undefined;
    for (&lanes, 1..) |*l, key| l.* = inbox.claim(@intCast(key)).?.lane;
    for (lanes, 0..) |l, i| try testing.expectEqual(@as(u32, @intCast(i)), l);
    try testing.expectEqual(@as(?Producer, null), inbox.claim(99));
    try testing.expectEqual(@as(u32, 2), inbox.claim(3).?.lane); // already held
    try testing.expectEqual(@as(?u32, 2), c.laneOf(3));
    try testing.expectEqual(@as(?u32, null), c.laneOf(99));

    // Freeing discards what the lane held, and its next holder starts the
    // lane afresh.
    var p = inbox.claim(3).?;
    _ = try p.publish(&.{piece("left behind")});
    c.free(2);
    try testing.expectEqual(@as(?u32, null), c.laneOf(3));
    try testing.expect(c.next() == .empty);
    var q = inbox.claim(99).?;
    try testing.expectEqual(@as(u32, 2), q.lane);
    try testing.expectEqual(@as(u32, 0), q.tail);
    _ = try q.publish(&.{piece("new holder")});
    try expectNext(&c, "new holder");
}

test "lanes take turns, one record each" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    const inbox = try Inbox.attach(bytes);
    var a = inbox.claim(1).?;
    var b = inbox.claim(2).?;
    _ = try a.publish(&.{piece("a1")});
    _ = try a.publish(&.{piece("a2")});
    _ = try a.publish(&.{piece("a3")});
    _ = try b.publish(&.{piece("b1")});
    try expectNext(&c, "a1");
    try expectNext(&c, "b1");
    try expectNext(&c, "a2");
    try expectNext(&c, "a3");
    try testing.expect(c.next() == .empty);
}

test "a lane holding something other than records is discarded and reported" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    const inbox = try Inbox.attach(bytes);
    var p = inbox.claim(1).?;
    var q = inbox.claim(2).?;
    _ = try q.publish(&.{piece("fine")});

    // A length past the largest message.
    _ = try p.publish(&.{piece("x")});
    std.mem.writeInt(u32, inbox.ring(0)[0..4], max_message + 1, .little);
    try testing.expectEqual(Next{ .corrupt = 0 }, c.next());
    try expectNext(&c, "fine");
    try testing.expect(c.next() == .empty);

    // A tail more than a ring ahead of the head.
    inbox.tail(0).store(inbox.head(0).load(.monotonic) + small.lane_bytes + 8, .release);
    try testing.expectEqual(Next{ .corrupt = 0 }, c.next());
    try testing.expect(c.next() == .empty);

    // A record that runs past what was published.
    p = inbox.claim(1).?;
    _ = try p.publish(&.{piece("12345678")});
    inbox.tail(0).store(p.tail - 8, .release);
    try testing.expectEqual(Next{ .corrupt = 0 }, c.next());
    try testing.expect(c.next() == .empty);
}

test "broken counters never lead outside the ring, and a freed lane starts afresh" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    const inbox = try Inbox.attach(bytes);
    const end: u32 = small.lane_bytes;

    // A tail one byte short of the ring's end becomes the head, then one
    // that would leave a header read only one byte of ring.
    var p = inbox.claim(1).?;
    inbox.tail(0).store(end - 1, .release);
    try testing.expectEqual(Next{ .corrupt = 0 }, c.next());
    inbox.tail(0).store(end - 1 + 8, .release);
    try testing.expectEqual(Next{ .corrupt = 0 }, c.next());
    // The producer still holding the lane writes from its own tail, which
    // the consumer can't read from its broken head.
    try testing.expectEqual(Publish.published, try p.publish(&.{piece("x")}));
    try testing.expectEqual(Next{ .corrupt = 0 }, c.next());

    // A producer that finds a misaligned tail, or a head ahead of it, finds
    // the lane full rather than writing past its end.
    inbox.tail(0).store(end - 1, .release);
    var q = inbox.claim(1).?;
    try testing.expectEqual(Publish.full, try q.publish(&.{piece("x")}));
    inbox.tail(0).store(0, .release);
    inbox.head(0).store(1000, .release);
    q = inbox.claim(1).?;
    try testing.expectEqual(Publish.full, try q.publish(&.{piece("x")}));

    c.free(0);
    var r = inbox.claim(2).?;
    try testing.expectEqual(@as(u32, 0), r.lane);
    try testing.expectEqual(Publish.published, try r.publish(&.{piece("again")}));
    try expectNext(&c, "again");
}

test "a producer rings only when the consumer said it was asleep" {
    const bytes = try newInbox(small);
    defer testing.allocator.free(bytes);
    var c: Consumer = .init(Inbox.format(bytes, small));
    var p = (try Inbox.attach(bytes)).claim(1).?;
    try testing.expectEqual(Publish.published, try p.publish(&.{piece("1")}));
    try testing.expect(!c.sleep()); // a record is waiting
    try expectNext(&c, "1");
    try testing.expect(c.sleep());
    try testing.expectEqual(Publish.ring, try p.publish(&.{piece("2")}));
    // A producer doesn't clear the flag, so the next send rings too.
    try testing.expectEqual(Publish.ring, try p.publish(&.{piece("3")}));
    c.wake();
    try testing.expectEqual(Publish.published, try p.publish(&.{piece("4")}));
    try expectNext(&c, "2");
    try expectNext(&c, "3");
    try expectNext(&c, "4");
}

test "the sleeping handshake never strands a record, raced from threads" {
    const Mutex = @import("../../util/mutex.zig").Mutex;
    const Condvar = @import("../../util/condvar.zig").Condvar;
    const config: Config = .{ .lanes = 4, .lane_bytes = Config.min_lane_bytes };
    const bytes = try newInbox(config);
    defer testing.allocator.free(bytes);
    const Doorbell = struct {
        mu: Mutex = .{},
        cv: Condvar = .{},
        rings: u32 = 0,

        fn ring(self: *@This()) void {
            self.mu.lock();
            defer self.mu.unlock();
            self.rings += 1;
            self.cv.signal();
        }

        /// Waits for a ring. A wait this long means a record was stranded.
        fn wait(self: *@This()) !void {
            self.mu.lock();
            defer self.mu.unlock();
            while (self.rings == 0) self.cv.timedWaitNs(&self.mu, 5 * std.time.ns_per_s) catch return error.Stranded;
            self.rings = 0;
        }
    };
    // Each producer sends a record only once its last one is taken, so every
    // send races the consumer going to sleep, and a missed ring stalls them
    // all rather than being rescued by a later one. Every `checkpoint`
    // records, each producer also waits until the consumer has slept, so it
    // sleeps however the threads are scheduled, and the next sends ring.
    const per_producer = 10_000;
    const checkpoint = 1000;
    const Shared = struct {
        bell: Doorbell = .{},
        /// Records taken from each lane.
        taken: [config.lanes]std.atomic.Value(u32) = @splat(.init(0)),
        /// Times the consumer has gone to sleep.
        sleeps: std.atomic.Value(u32) = .init(0),
        /// Set on failure, so producers stop waiting.
        stop: std.atomic.Value(bool) = .init(false),

        /// Waits until `done` is true. False if the test failed meanwhile.
        fn until(self: *@This(), comptime done: fn (*@This(), u32, u32) bool, n: u32, lane: u32) bool {
            while (!done(self, n, lane)) {
                if (self.stop.load(.monotonic)) return false;
                std.Thread.yield() catch {};
            }
            return true;
        }

        fn wasTaken(self: *@This(), n: u32, lane: u32) bool {
            return self.taken[lane].load(.acquire) > n;
        }

        fn hasSlept(self: *@This(), n: u32, _: u32) bool {
            return self.sleeps.load(.monotonic) >= n / checkpoint;
        }

        fn produce(self: *@This(), inbox: Inbox, key: Key) void {
            var p = inbox.claim(key).?;
            var n: u32 = 0;
            while (n < per_producer) : (n += 1) {
                if (n % checkpoint == 0 and !self.until(hasSlept, n, p.lane)) return;
                const v = std.mem.toBytes(n);
                if (p.publish(&.{piece(&v)}) catch unreachable == .ring) self.bell.ring();
                if (!self.until(wasTaken, n, p.lane)) return;
            }
        }
    };
    var c: Consumer = .init(Inbox.format(bytes, config));
    const inbox = try Inbox.attach(bytes);
    var s: Shared = .{};
    var threads: [3]std.Thread = undefined;
    // Whatever fails, the producers started so far stop and are joined
    // before `s` and the inbox go away.
    var started: usize = 0;
    defer for (threads[0..started]) |th| th.join();
    errdefer s.stop.store(true, .monotonic);
    for (&threads, 1..) |*th, i| {
        th.* = try std.Thread.spawn(.{}, Shared.produce, .{ &s, inbox, @as(Key, @intCast(i)) });
        started += 1;
    }
    var got: u64 = 0;
    while (got < threads.len * per_producer) {
        switch (c.next()) {
            .record => |r| {
                try testing.expectEqual(s.taken[r.lane].load(.monotonic), std.mem.bytesToValue(u32, r.message));
                c.take(r);
                _ = s.taken[r.lane].fetchAdd(1, .release);
                got += 1;
            },
            .corrupt => return error.Corrupt,
            .empty => if (c.sleep()) {
                _ = s.sleeps.fetchAdd(1, .monotonic);
                try s.bell.wait();
                c.wake();
            },
        }
    }
    try testing.expect(s.sleeps.load(.monotonic) >= (per_producer - 1) / checkpoint);
}

test "two mappings of one inbox behave as two processes would" {
    if (!platform.supported) return error.SkipZigTest;
    var t = try platform.TestDir.init();
    defer t.deinit();
    const dir = &t.dir;
    const key = platform.randomKey();
    const owner = try platform.Mapping.create(dir, key, .inbox, small.size());
    defer {
        platform.removeObject(dir, key, .inbox);
        owner.unmap();
    }
    var c: Consumer = .init(Inbox.format(owner.bytes, small));
    const peer = try platform.Mapping.open(dir, key, .inbox);
    defer peer.unmap();
    var p = (try Inbox.attach(peer.bytes)).claim(platform.randomKey()).?;
    try testing.expect(c.sleep());
    try testing.expectEqual(Publish.ring, try p.publish(&.{piece("across")}));
    c.wake();
    try expectNext(&c, "across");
}
