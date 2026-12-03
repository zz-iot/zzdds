//! Payloads by reference (`docs/design/shmem-payload-segments.md`): a
//! participant's own segment, which its writers serialize large payloads
//! into and lend to same-host readers, and the holds it takes as a reader on
//! other participants' segments.
//!
//! One `Payloads` per shared-memory transport. It is counted: the transport
//! holds it, and so does every chunk handle of its own segment and every hold
//! on another's. The last of them releases it, so a sample the application
//! still reads keeps what it needs mapped, and keeps the participant's lock
//! file, after the transport has closed (design: Liveness, "Holds outlive
//! their participant"). Its segment and mappings go with it, and then the
//! lock file.
//!
//! The writer side is a `payload.Lender` for the participant's writers. The
//! reader side resolves the references a message carries into handles, and
//! gives back whatever it doesn't keep.

const std = @import("std");
const platform = @import("platform.zig");
const segment_mod = @import("segment.zig");
const payload_mod = @import("../../rtps/payload.zig");
const parser = @import("../../rtps/message/parser.zig");
const sub = @import("../../rtps/message/submessage.zig");
const iface = @import("../interface.zig");
const Mutex = @import("../../util/mutex.zig").Mutex;
const log = @import("../../log.zig");

const Key = platform.Key;
const Segment = segment_mod.Segment;
const Remote = segment_mod.Remote;
const Chunk = segment_mod.Chunk;
const Ref = segment_mod.Ref;
const PayloadRef = payload_mod.PayloadRef;
const Owner = payload_mod.Owner;
const Lender = payload_mod.Lender;
const PayloadRefParam = sub.PayloadRefParam;
const Locator = iface.Locator;

pub const Options = struct {
    /// Lend payloads by reference at all: without, the participant still
    /// takes references as a reader.
    payloads: bool = true,
    /// Smaller payloads stay on the heap, and go inline.
    inline_below: u32 = 4096,
    segment: segment_mod.Config = .{},
    /// The most bytes lent to one reader participant at once.
    reader_quota_bytes: u32 = 64 * 1024 * 1024,
};

pub const Payloads = struct {
    gpa: std.mem.Allocator,
    dir: platform.Dir,
    host: u64,
    /// This participant's key: its segment's, and its readers' holder key in
    /// others'.
    key: Key,
    inline_below: u32,
    quota: u32,
    /// Null when lending is off, or the segment couldn't be created.
    segment: ?*Segment,
    /// The transport, and each chunk handle and hold.
    refs: std.atomic.Value(u32) = .init(1),
    /// The participant's lock file, once its transport has closed: released
    /// last.
    lock: ?platform.LockFile = null,

    /// Over all that follows.
    mu: Mutex = .{},
    /// Other participants' segments this one's readers match writers of.
    writers: std.AutoHashMapUnmanaged(Key, *Writer) = .empty,
    /// Readers that hung up on this participant while alive: lent nothing
    /// more until they are found dead and reset.
    no_refs: std.AutoHashMapUnmanaged(Key, void) = .empty,

    // For diagnostics and tests.
    /// References lent: sent, or taken back if dropped.
    lent: std.atomic.Value(u32) = .init(0),
    /// References resolved to a payload held.
    resolved: std.atomic.Value(u32) = .init(0),
    /// References dropped and given back: refused, or to an entry gone
    /// copies-only.
    refused: std.atomic.Value(u32) = .init(0),
    /// Readers reset after they died.
    resets: std.atomic.Value(u32) = .init(0),

    /// Creates the participant's payloads, with its segment when lending is
    /// on. A segment that can't be created leaves payloads inline, with a
    /// warning. `dir`'s token must be set.
    pub fn create(gpa: std.mem.Allocator, dir: *const platform.Dir, key: Key, options: Options) error{OutOfMemory}!*Payloads {
        const self = try gpa.create(Payloads);
        errdefer gpa.destroy(self);
        const seg: ?*Segment = if (!options.payloads) null else Segment.create(gpa, dir, key, options.segment) catch |err| blk: {
            log.transport.warn("shared memory: no payload segment ({s}); payloads go inline", .{@errorName(err)});
            break :blk null;
        };
        self.* = .{
            .gpa = gpa,
            .dir = dir.*,
            .host = dir.token,
            .key = key,
            .inline_below = options.inline_below,
            .quota = options.reader_quota_bytes,
            .segment = seg,
        };
        return self;
    }

    pub fn retain(self: *Payloads) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// The last release removes the segment, unmaps others', and then
    /// releases the lock file, if the transport handed it over.
    pub fn release(self: *Payloads) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.segment) |s| s.destroy();
        var it = self.writers.valueIterator();
        while (it.next()) |w| {
            // Nothing held: only matches keep it. Leaves its entry for
            // the owner to free.
            std.debug.assert(w.*.live == 0);
            w.*.detach(self.gpa);
            self.gpa.destroy(w.*);
        }
        self.writers.deinit(self.gpa);
        self.no_refs.deinit(self.gpa);
        self.mu.deinit();
        const lock = self.lock;
        const dir = self.dir;
        self.gpa.destroy(self);
        if (lock) |l| l.release(&dir);
    }

    /// The transport's close: it lets go of its hold, and of its lock file,
    /// which this releases once nothing else holds it.
    pub fn close(self: *Payloads, lock: platform.LockFile) void {
        self.lock = lock;
        self.release();
    }

    // ── The writer side ─────────────────────────────────────────────────────

    pub fn lender(self: *Payloads) Lender {
        return .{ .ctx = self, .vtable = &lender_vtable };
    }

    const lender_vtable: Lender.VTable = .{
        .loan = vtLoan,
        .adopt = vtAdopt,
        .unloan = vtUnloan,
        .lend = vtLend,
        .take_back = vtTakeBack,
    };

    fn of(ctx: *anyopaque) *Payloads {
        return @ptrCast(@alignCast(ctx));
    }

    fn vtLoan(ctx: *anyopaque, size: usize) Lender.LoanError!?[]align(Lender.chunk_alignment) u8 {
        const self = of(ctx);
        const seg = self.segment orelse return null;
        // An empty payload has nothing to share: it stays on the heap, and
        // its DATA inline, whatever `inline_below`.
        if (size == 0 or size < self.inline_below) return null;
        const ch = try seg.alloc(size);
        return @alignCast(ch.bytes);
    }

    fn vtAdopt(ctx: *anyopaque, buf: []u8, len: usize) error{OutOfMemory}!?PayloadRef {
        const self = of(ctx);
        const seg = self.segment orelse return null;
        const ch = seg.chunkAt(buf.ptr) orelse return null;
        std.debug.assert(len <= ch.size);
        const lent = self.gpa.create(Lent) catch {
            seg.release(ch);
            return error.OutOfMemory;
        };
        lent.* = .{ .owner = .{ .refs = .init(1), .vtable = &Lent.vtable }, .payloads = self, .chunk = ch };
        seg.setLength(ch, @intCast(len));
        self.retain();
        return .{ .bytes = ch.bytes[0..len], .owner = &lent.owner };
    }

    fn vtUnloan(ctx: *anyopaque, buf: []u8) bool {
        const self = of(ctx);
        const seg = self.segment orelse return false;
        const ch = seg.chunkAt(buf.ptr) orelse return false;
        seg.release(ch);
        return true;
    }

    /// The key of the participant at `loc`, if it is another on this host
    /// reached through shared memory.
    fn readerKey(self: *const Payloads, loc: *const Locator) ?Key {
        return switch (loc.*) {
            .shmem => |s| if (s.host == self.host and s.key != 0 and s.key != self.key) s.key else null,
            else => null,
        };
    }

    fn vtLend(ctx: *anyopaque, payload: PayloadRef, loc: *const Locator) ?PayloadRefParam {
        const self = of(ctx);
        const seg = self.segment orelse return null;
        const lent = Lent.of(payload.owner orelse return null) orelse return null;
        if (lent.payloads != self) return null;
        const key = self.readerKey(loc) orelse return null;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.no_refs.contains(key)) return null;
        }
        const entry = seg.entryOf(key) orelse return null;
        const ref = seg.lend(entry, key, lent.chunk, self.quota) orelse return null;
        _ = self.lent.fetchAdd(1, .monotonic);
        return .{
            .segment = self.key,
            .extent = ref.extent,
            .offset = ref.offset,
            .length = ref.length,
            .generation = ref.generation,
            .charge = ref.charge,
        };
    }

    fn vtTakeBack(ctx: *anyopaque, loc: *const Locator, param: PayloadRefParam) void {
        const self = of(ctx);
        const seg = self.segment orelse return;
        const key = self.readerKey(loc) orelse return;
        const entry = seg.entryHeldBy(key) orelse return;
        seg.takeBack(entry, key, refOf(param));
    }

    /// A reader participant hung up on this one. If it is dead, its
    /// accounting is reset; if it lives, it was hanging up on a lane it
    /// condemned, or closing, and is lent nothing more until it is found
    /// dead (design: Liveness).
    pub fn readerHungUp(self: *Payloads, key: Key) void {
        const seg = self.segment orelse return;
        if (seg.entryHeldBy(key) == null) return;
        switch (platform.probe(&self.dir, key)) {
            .alive => {
                self.mu.lock();
                defer self.mu.unlock();
                self.no_refs.put(self.gpa, key, {}) catch {};
            },
            .gone => self.resetReader(key),
            .dead => |r| {
                self.resetReader(key);
                r.reap(&self.dir);
            },
        }
    }

    /// Frees what the segment can, and resets the readers found dead among
    /// those it has no connection to: never reached, or hung up while alive.
    /// `connected` says which readers the transport reaches. On the
    /// transport's sweep.
    pub fn sweep(self: *Payloads, connected: anytype) void {
        self.leaveDeparted();
        const seg = self.segment orelse return;
        _ = seg.sweep();
        var e: u32 = 0;
        while (e < seg.entries()) : (e += 1) {
            const key = seg.holderOf(e);
            if (key == 0) continue;
            const suspect = blk: {
                self.mu.lock();
                defer self.mu.unlock();
                break :blk self.no_refs.contains(key);
            };
            if (!suspect and connected.has(key)) continue;
            switch (platform.probe(&self.dir, key)) {
                .alive => {},
                .gone => self.resetReader(key),
                .dead => |r| {
                    self.resetReader(key);
                    r.reap(&self.dir);
                },
            }
        }
    }

    /// Resets every entry `key` holds, and lends to it again.
    fn resetReader(self: *Payloads, key: Key) void {
        const seg = self.segment.?;
        var e: u32 = 0;
        while (e < seg.entries()) : (e += 1) {
            if (seg.holderOf(e) != key) continue;
            seg.reset(e);
            _ = self.resets.fetchAdd(1, .monotonic);
        }
        self.mu.lock();
        defer self.mu.unlock();
        _ = self.no_refs.remove(key);
    }

    // ── The reader side ─────────────────────────────────────────────────────

    /// One of this participant's readers matched a writer of participant
    /// `key`, reached through shared memory: claims an entry in its segment,
    /// unless one is held already. Without one, its writers send inline.
    pub fn matched(self: *Payloads, key: Key) void {
        self.mu.lock();
        defer self.mu.unlock();
        const gop = self.writers.getOrPut(self.gpa, key) catch return;
        if (!gop.found_existing) {
            const w = self.gpa.create(Writer) catch {
                self.writers.removeByPtr(gop.key_ptr);
                return;
            };
            w.* = .{ .key = key };
            gop.value_ptr.* = w;
        }
        const w = gop.value_ptr.*;
        w.matches += 1;
        w.claim(self);
    }

    /// `matched`, for a writer reached at `loc`: nothing unless it is a
    /// shared-memory locator of another participant on this host.
    pub fn matchedAt(self: *Payloads, loc: *const Locator) void {
        if (self.readerKey(loc)) |k| self.matched(k);
    }

    /// `unmatched`, for a writer `matchedAt` counted.
    pub fn unmatchedAt(self: *Payloads, loc: *const Locator) void {
        if (self.readerKey(loc)) |k| self.unmatched(k);
    }

    /// A match `matched` counted is gone. Once none is left and nothing of
    /// that segment is held, its entry is marked departing, and the segment
    /// is unmapped once no reference to it is still on its way.
    pub fn unmatched(self: *Payloads, key: Key) void {
        self.mu.lock();
        defer self.mu.unlock();
        const w = self.writers.get(key) orelse return;
        if (w.matches > 0) w.matches -= 1;
        self.leaveIfDone(w);
    }

    /// Under `mu`. Departs the entry once nothing matches or is held, but
    /// keeps the segment mapped while anything is still lent to the entry:
    /// a reference queued before the last match ended, given back when it
    /// arrives or is dropped. The owner lends only to an active entry, and
    /// checks after it charges one, so once the entry reads departing what
    /// it has lent can only shrink.
    fn leaveIfDone(self: *Payloads, w: *Writer) void {
        if (w.matches > 0 or w.live > 0) return;
        if (w.remote) |r| if (w.entry) |e| {
            if (!w.departed) {
                r.depart(e);
                w.departed = true;
            }
            if (r.outstandingOf(e) != 0) return;
        };
        w.detach(self.gpa);
        _ = self.writers.remove(w.key);
        self.gpa.destroy(w);
    }

    /// Lets go of every departed writer nothing is lent from any more: what
    /// was on its way was dropped and taken back by the owner.
    fn leaveDeparted(self: *Payloads) void {
        self.mu.lock();
        defer self.mu.unlock();
        scan: while (true) {
            var it = self.writers.valueIterator();
            while (it.next()) |w| {
                if (!w.*.departed or w.*.remote.?.outstandingOf(w.*.entry.?) != 0) continue;
                self.leaveIfDone(w.*);
                continue :scan;
            }
            return;
        }
    }

    /// The payload a reference names, held until the handle's last release,
    /// or null when it can't be had: then the reference has been given back
    /// if it was this participant's to give. `src` is the message's source.
    pub fn resolve(self: *Payloads, src: *const Locator, param: PayloadRefParam) ?PayloadRef {
        const key = self.writerKey(src, param) orelse return null;
        self.mu.lock();
        defer self.mu.unlock();
        const w = self.writers.get(key) orelse return null;
        const remote = w.remote orelse return null;
        const entry = w.entry orelse return null;
        const ref = refOf(param);
        // Departing: queued before its last match ended.
        if (remote.stateOf(entry) != .active) return self.refuse(w, ref);
        const bytes = remote.resolve(ref) catch |err| {
            // An extent it can't map: inline from now on.
            if (err == error.Unmappable) remote.markCopiesOnly(entry);
            return self.refuse(w, ref);
        };
        const at: HoldKey = .{ .extent = ref.extent, .offset = ref.offset, .generation = ref.generation };
        if (w.holds.get(at)) |h| if (h.tryRetain()) {
            // A second reader endpoint, or a retransmission: the chunk is
            // held already.
            remote.giveBack(entry, ref);
            _ = self.resolved.fetchAdd(1, .monotonic);
            return .{ .bytes = bytes, .owner = &h.owner };
        };
        w.holds.ensureUnusedCapacity(self.gpa, 1) catch return self.refuse(w, ref);
        const h = self.gpa.create(Hold) catch return self.refuse(w, ref);
        h.* = .{ .owner = .{ .refs = .init(1), .vtable = &Hold.vtable }, .payloads = self, .writer = w, .at = at, .ref = ref };
        // Replaces one being freed, which then finds itself replaced.
        w.holds.putAssumeCapacity(at, h);
        w.live += 1;
        self.retain();
        _ = self.resolved.fetchAdd(1, .monotonic);
        return .{ .bytes = bytes, .owner = &h.owner };
    }

    /// Under `mu`; `w` may be gone after.
    fn refuse(self: *Payloads, w: *Writer, ref: Ref) ?PayloadRef {
        w.remote.?.giveBack(w.entry.?, ref);
        _ = self.refused.fetchAdd(1, .monotonic);
        self.leaveIfDone(w);
        return null;
    }

    /// Gives back a reference never resolved: its message was dropped.
    pub fn giveBack(self: *Payloads, src: *const Locator, param: PayloadRefParam) void {
        const key = self.writerKey(src, param) orelse return;
        self.mu.lock();
        defer self.mu.unlock();
        const w = self.writers.get(key) orelse return;
        const remote = w.remote orelse return;
        remote.giveBack(w.entry orelse return, refOf(param));
        self.leaveIfDone(w);
    }

    /// Gives back every reference in `raw`, a message dropped before it was
    /// dispatched, from `src`. Reads it in place and allocates nothing; a
    /// message malformed before a reference keeps that one's count.
    pub fn giveBackMessage(self: *Payloads, src: *const Locator, raw: []const u8) void {
        if (src.* != .shmem) return;
        var it = parser.MessageIterator.init(raw) catch return;
        var params: [32]sub.InlineQosParam = undefined;
        while (it.next(&params) catch return) |sm| switch (sm) {
            .data => |d| if (d.payloadRef()) |p| self.giveBack(src, p),
            else => {},
        };
    }

    /// The writer participant whose segment a reference from `src` names:
    /// only a shared-memory source can send one, and only into its own
    /// segment. Any other was counted by no writer, so there is nothing to
    /// give back.
    fn writerKey(self: *const Payloads, src: *const Locator, param: PayloadRefParam) ?Key {
        return switch (src.*) {
            .shmem => |s| if (s.host == self.host and s.key != 0 and s.key == param.segment) s.key else null,
            else => null,
        };
    }
};

fn refOf(p: PayloadRefParam) Ref {
    return .{ .extent = p.extent, .offset = p.offset, .length = p.length, .generation = p.generation, .charge = p.charge };
}

/// A chunk of this participant's segment, as a payload handle: released to
/// the segment, which retires it until no reader holds it.
const Lent = struct {
    owner: Owner,
    payloads: *Payloads,
    chunk: Chunk,

    const vtable: Owner.VTable = .{ .free = free };

    fn of(o: *Owner) ?*Lent {
        if (o.vtable != &vtable) return null;
        return @fieldParentPtr("owner", o);
    }

    fn free(o: *Owner) void {
        const self: *Lent = @fieldParentPtr("owner", o);
        const p = self.payloads;
        p.segment.?.release(self.chunk);
        p.gpa.destroy(self);
        p.release();
    }
};

const HoldKey = struct { extent: u32, offset: u32, generation: u32 };

/// Another participant's segment, as this participant's readers use it.
const Writer = struct {
    key: Key,
    /// Its control area, mapped once an entry is to be claimed.
    remote: ?*Remote = null,
    /// This participant's entry in its reader table.
    entry: ?u32 = null,
    /// Matches of this participant's readers with its writers.
    matches: u32 = 0,
    /// The chunks held, by where they are and their generation.
    holds: std.AutoHashMapUnmanaged(HoldKey, *Hold) = .empty,
    /// Holds not yet freed: those in `holds`, and any replaced there while
    /// its free waited for `mu`.
    live: u32 = 0,
    /// Its entry is marked departing, while what is still lent to it comes
    /// back.
    departed: bool = false,

    /// Maps the control area and claims an entry, if not yet done. A
    /// failure leaves it to the next match. Under `mu`.
    fn claim(self: *Writer, p: *Payloads) void {
        if (self.remote == null) self.remote = Remote.attach(p.gpa, &p.dir, self.key) catch return;
        if (self.departed) {
            // Its entry again, unless the owner has freed it.
            self.departed = false;
            self.entry = null;
        }
        if (self.entry == null) self.entry = self.remote.?.claim(p.key);
    }

    /// Marks the entry departing, if not yet done, and unmaps the segment.
    /// Only once nothing is held.
    fn detach(self: *Writer, gpa: std.mem.Allocator) void {
        if (self.remote) |r| {
            if (self.entry) |e| if (!self.departed) r.depart(e);
            r.deinit();
        }
        self.remote = null;
        self.entry = null;
        self.holds.deinit(gpa);
    }
};

/// A chunk of another participant's segment, held for this participant's
/// readers: given back with the last release.
const Hold = struct {
    owner: Owner,
    payloads: *Payloads,
    writer: *Writer,
    at: HoldKey,
    /// The reference kept: the one given back.
    ref: Ref,

    const vtable: Owner.VTable = .{ .free = free };

    /// Another holder, unless the last one has let go: then it is being
    /// freed, and a new hold is taken instead.
    fn tryRetain(self: *Hold) bool {
        var n = self.owner.refs.load(.monotonic);
        while (n != 0) n = self.owner.refs.cmpxchgWeak(n, n + 1, .monotonic, .monotonic) orelse return true;
        return false;
    }

    fn free(o: *Owner) void {
        const self: *Hold = @fieldParentPtr("owner", o);
        const p = self.payloads;
        {
            p.mu.lock();
            defer p.mu.unlock();
            // Alive while this is: `live` counts it.
            const w = self.writer;
            if (w.holds.get(self.at)) |h| if (h == self) {
                _ = w.holds.remove(self.at);
            };
            w.live -= 1;
            w.remote.?.giveBack(w.entry.?, self.ref);
            p.leaveIfDone(w);
        }
        p.gpa.destroy(self);
        p.release();
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

const small: Options = .{
    .inline_below = 4096,
    .segment = .{ .extent_bytes = 2 * segment_mod.slab_bytes, .max_bytes = 8 * segment_mod.slab_bytes, .readers = 4 },
    .reader_quota_bytes = 64 * 1024,
};

/// Two participants on one host: `w` writes, `r` reads.
const Pair = struct {
    t: platform.TestDir,
    w: *Payloads,
    r: *Payloads,

    fn init(self: *Pair, options: Options) !void {
        self.t = try platform.TestDir.init();
        errdefer self.t.deinit();
        self.w = try Payloads.create(testing.allocator, &self.t.dir, 101, options);
        self.r = try Payloads.create(testing.allocator, &self.t.dir, 202, options);
    }

    fn deinit(self: *Pair) void {
        self.r.release();
        self.w.release();
        self.t.deinit();
    }

    /// The reader's locator, as the writer's proxy has it.
    fn toReader(self: *const Pair) Locator {
        return .{ .shmem = .{ .host = self.t.dir.token, .key = 202, .version = 2 } };
    }

    /// The writer's locator, as the reader's message source.
    fn fromWriter(self: *const Pair) Locator {
        return .{ .shmem = .{ .host = self.t.dir.token, .key = 101, .version = 2 } };
    }

    /// A chunk payload of `len` bytes of `fill`, from the writer's lender.
    fn payload(self: *Pair, len: usize, fill: u8) !PayloadRef {
        const l = self.w.lender();
        const buf = (try l.loan(len)).?;
        @memset(buf[0..len], fill);
        return (try l.adopt(buf, len)).?;
    }

    fn outstanding(self: *Pair) u32 {
        const seg = self.w.segment.?;
        return seg.outstandingOf(seg.entryHeldBy(202).?);
    }
};

test "a small payload stays on the heap, and a large one is a chunk lent once claimed" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    try testing.expectEqual(@as(?[]align(Lender.chunk_alignment) u8, null), try l.loan(100));
    const ch = try p.payload(10_000, 7);
    defer ch.release();
    const to = p.toReader();
    // Not claimed yet: inline.
    try testing.expectEqual(@as(?PayloadRefParam, null), l.lend(ch, &to));
    p.r.matched(101);
    const ref = l.lend(ch, &to).?;
    try testing.expectEqual(@as(u32, 101), ref.segment);
    try testing.expectEqual(@as(u32, 10_000), ref.length);
    try testing.expectEqual(@as(u32, 16 * 1024), ref.charge);
    // A heap payload is never lent.
    const heap = try PayloadRef.copy(testing.allocator, "small");
    defer heap.release();
    try testing.expectEqual(@as(?PayloadRefParam, null), l.lend(heap, &to));

    const from = p.fromWriter();
    const held = p.r.resolve(&from, ref).?;
    try testing.expectEqual(@as(usize, 10_000), held.bytes.len);
    try testing.expectEqual(@as(u8, 7), held.bytes[9_999]);
    // A duplicate gives its count back at once and shares the hold.
    const dup = p.r.resolve(&from, l.lend(ch, &to).?).?;
    try testing.expectEqual(held.owner, dup.owner);
    try testing.expectEqual(@as(u32, 16 * 1024), p.outstanding());
    dup.release();
    held.release();
    try testing.expectEqual(@as(u32, 0), p.outstanding());
    p.r.unmatched(101);
    try testing.expectEqual(@as(usize, 0), p.r.writers.count());
}

test "a loan never written goes back to the segment, and a heap buffer isn't one" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    const buf = (try l.loan(5000)).?;
    try testing.expectEqual(@as(usize, 8192), buf.len);
    try testing.expectEqual(@as(u32, 1), p.w.segment.?.live);
    try testing.expect(l.unloan(buf));
    try testing.expectEqual(@as(u32, 0), p.w.segment.?.live);
    var heap: [16]u8 = undefined;
    try testing.expect(!l.unloan(&heap));
    try testing.expectEqual(@as(?PayloadRef, null), try l.adopt(&heap, 4));
    // A payload too big for the cap fails the loan.
    try testing.expectError(error.OutOfResources, l.loan(9 * segment_mod.slab_bytes));
    // Copying into a chunk.
    const c = (try l.copy(&filled(6000, 3))).?;
    defer c.release();
    try testing.expectEqual(@as(u8, 3), c.bytes[5999]);
    try testing.expectEqual(@as(?PayloadRef, null), try l.copy("tiny"));
}

test "references are refused from another source, outside the quota, or once stale" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    const to = p.toReader();
    const from = p.fromWriter();
    p.r.matched(101);
    defer p.r.unmatched(101);
    const a = try p.payload(40 * 1024, 1);
    const b = try p.payload(40 * 1024, 2);
    defer b.release();
    const ra = l.lend(a, &to).?;
    // 64 KiB of quota, 64 KiB lent: b goes inline.
    try testing.expectEqual(@as(?PayloadRefParam, null), l.lend(b, &to));

    // Over UDP, or naming another segment: ignored, nothing given back.
    const udp = Locator.udp4(.{ 127, 0, 0, 1 }, 7411);
    try testing.expectEqual(@as(?PayloadRef, null), p.r.resolve(&udp, ra));
    var other = ra;
    other.segment = 303;
    try testing.expectEqual(@as(?PayloadRef, null), p.r.resolve(&from, other));
    try testing.expectEqual(@as(u32, 64 * 1024), p.outstanding());

    // Stale: refused, and given back.
    var stale = ra;
    stale.generation +%= 1;
    try testing.expectEqual(@as(?PayloadRef, null), p.r.resolve(&from, stale));
    try testing.expectEqual(@as(u32, 0), p.outstanding());
    try testing.expectEqual(@as(u32, 1), p.r.refused.load(.monotonic));
    a.release();
    try testing.expectEqual(@as(usize, 0), p.w.segment.?.retired.items.len);

    // A dropped message gives back its references.
    const rb = l.lend(b, &to).?;
    try testing.expectEqual(@as(u32, 64 * 1024), p.outstanding());
    const MessageBuilder = @import("../../rtps/message/builder.zig").MessageBuilder;
    var scratch: [@import("../../rtps/message/builder.zig").SCRATCH_SIZE]u8 = undefined;
    var mb = MessageBuilder.init(&scratch, .{ .bytes = @splat(1) });
    mb.addData(.{
        .reader_entity_id = .{ .entity_key = .{ 0, 0, 0 }, .entity_kind = 0 },
        .writer_entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 2 },
        .writer_sn = 1,
        .payload_ref = rb,
    }, &.{});
    var raw: [512]u8 = undefined;
    var n: usize = 0;
    for (mb.iovecs()) |io| {
        @memcpy(raw[n..][0..io.len], io.base[0..io.len]);
        n += io.len;
    }
    p.r.giveBackMessage(&from, raw[0..n]);
    try testing.expectEqual(@as(u32, 0), p.outstanding());
}

test "a reader that can't map an extent goes copies-only" {
    if (!platform.supported or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    const to = p.toReader();
    const from = p.fromWriter();
    p.r.matched(101);
    defer p.r.unmatched(101);
    const a = try p.payload(5000, 1);
    defer a.release();
    platform.removeObject(&p.t.dir, 101, .{ .extent = 0 });
    try testing.expectEqual(@as(?PayloadRef, null), p.r.resolve(&from, l.lend(a, &to).?));
    try testing.expectEqual(@as(u32, 0), p.outstanding());
    try testing.expectEqual(@as(?PayloadRefParam, null), l.lend(a, &to));
}

test "a reader that hung up alive is lent nothing more; one found dead is reset" {
    if (!platform.supported) return error.SkipZigTest;
    var t = try platform.TestDir.init();
    defer t.deinit();
    const wl = try platform.takeKey(&t.dir);
    const rl = try platform.takeKey(&t.dir);
    const w = try Payloads.create(testing.allocator, &t.dir, wl.key, small);
    defer w.close(wl);
    const r = try Payloads.create(testing.allocator, &t.dir, rl.key, small);
    const to: Locator = .{ .shmem = .{ .host = t.dir.token, .key = rl.key, .version = 2 } };
    r.matched(wl.key);
    const l = w.lender();
    const a = try l.copy(&filled(5000, 1)) orelse unreachable;
    _ = l.lend(a, &to).?;
    a.release();
    try testing.expectEqual(@as(usize, 1), w.segment.?.retired.items.len);

    w.readerHungUp(rl.key);
    const b = try l.copy(&filled(5000, 2)) orelse unreachable;
    defer b.release();
    try testing.expectEqual(@as(?PayloadRefParam, null), l.lend(b, &to));
    // Alive: a sweep that finds it connected still probes it.
    const None = struct {
        fn has(_: @This(), _: Key) bool {
            return true;
        }
    };
    w.sweep(None{});
    try testing.expectEqual(@as(u32, 0), w.resets.load(.monotonic));

    // It dies with the chunk held: its lock goes, and the reader's mappings
    // with it. A sweep resets it, freeing the chunk.
    r.unmatched(wl.key);
    r.close(rl);
    w.sweep(None{});
    try testing.expectEqual(@as(u32, 1), w.resets.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), w.segment.?.retired.items.len);
    try testing.expect(!w.no_refs.contains(rl.key));
}

test "a hold keeps the reader's payloads, and its lock file, after its transport closes" {
    if (!platform.supported) return error.SkipZigTest;
    var t = try platform.TestDir.init();
    defer t.deinit();
    const wl = try platform.takeKey(&t.dir);
    const rl = try platform.takeKey(&t.dir);
    const w = try Payloads.create(testing.allocator, &t.dir, wl.key, small);
    defer w.close(wl);
    const r = try Payloads.create(testing.allocator, &t.dir, rl.key, small);
    r.matched(wl.key);
    const l = w.lender();
    const to: Locator = .{ .shmem = .{ .host = t.dir.token, .key = rl.key, .version = 2 } };
    const from: Locator = .{ .shmem = .{ .host = t.dir.token, .key = wl.key, .version = 2 } };
    const a = (try l.copy(&filled(5000, 9))).?;
    const held = r.resolve(&from, l.lend(a, &to).?).?;
    a.release();
    r.unmatched(wl.key);
    // The reader's transport closes: its hold keeps its lock.
    r.close(rl);
    try testing.expect(platform.probe(&t.dir, rl.key) == .alive);
    w.sweep(struct {
        fn has(_: @This(), _: Key) bool {
            return false;
        }
    }{});
    try testing.expectEqual(@as(u32, 0), w.resets.load(.monotonic));
    try testing.expectEqual(@as(u8, 9), held.bytes[4999]);
    held.release();
    // Released: its lock is gone, and the writer's chunk free.
    try testing.expect(platform.probe(&t.dir, rl.key) != .alive);
    _ = w.segment.?.sweep();
    try testing.expectEqual(@as(usize, 0), w.segment.?.retired.items.len);
}

test "holds released on many threads give every count back" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(.{ .segment = small.segment, .reader_quota_bytes = std.math.maxInt(u32) });
    defer p.deinit();
    const l = p.w.lender();
    const to = p.toReader();
    const from = p.fromWriter();
    p.r.matched(101);
    defer p.r.unmatched(101);
    const a = try p.payload(5000, 1);
    defer a.release();
    const n = 64;
    var held: [n]PayloadRef = undefined;
    for (&held) |*h| h.* = p.r.resolve(&from, l.lend(a, &to).?).?;
    const Release = struct {
        fn run(hs: []PayloadRef) void {
            for (hs) |h| h.release();
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*th, i| th.* = try std.Thread.spawn(.{}, Release.run, .{held[i * n / 4 ..][0 .. n / 4]});
    for (threads) |th| th.join();
    try testing.expectEqual(@as(u32, 0), p.outstanding());
}

fn filled(comptime n: usize, v: u8) [n]u8 {
    return @splat(v);
}

test "with inline_below 0 every payload is a chunk, but an empty one stays on the heap" {
    if (!platform.supported) return error.SkipZigTest;
    var options = small;
    options.inline_below = 0;
    var p: Pair = undefined;
    try p.init(options);
    defer p.deinit();
    const l = p.w.lender();
    try testing.expectEqual(@as(?[]align(Lender.chunk_alignment) u8, null), try l.loan(0));
    const one = (try l.loan(1)).?;
    try testing.expect(l.unloan(one));
}

test "a reference queued when the last match ends is still given back, and the segment unmapped after" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    const ch = try p.payload(10_000, 3);
    defer ch.release();
    const to = p.toReader();
    const from = p.fromWriter();
    p.r.matched(101);
    // Two on their way, one dropped by the owner, when the reader leaves.
    const a = l.lend(ch, &to).?;
    const b = l.lend(ch, &to).?;
    const c = l.lend(ch, &to).?;
    p.r.unmatched(101);
    try testing.expectEqual(@as(usize, 1), p.r.writers.count());
    const entry = p.w.segment.?.entryHeldBy(202).?;
    try testing.expectEqual(segment_mod.State.departing, p.w.segment.?.stateOf(entry));
    // Departing: lent nothing more.
    try testing.expectEqual(@as(?PayloadRefParam, null), l.lend(ch, &to));
    // One arrives, and is refused and given back; one is dropped at ingress.
    try testing.expectEqual(@as(?PayloadRef, null), p.r.resolve(&from, a));
    p.r.giveBack(&from, b);
    try testing.expectEqual(@as(usize, 1), p.r.writers.count());
    // The owner takes back the last: the sweep then lets go of the writer.
    l.takeBack(&to, c);
    try testing.expectEqual(@as(u32, 0), p.outstanding());
    p.r.sweep(struct {
        fn has(_: @This(), _: Key) bool {
            return true;
        }
    }{});
    try testing.expectEqual(@as(usize, 0), p.r.writers.count());
    // And the owner frees the entry.
    try testing.expectEqual(@as(u32, 1), p.w.segment.?.sweep().entries);
}

test "a reader matching again while its entry departs takes it back" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    const ch = try p.payload(10_000, 4);
    defer ch.release();
    const to = p.toReader();
    const from = p.fromWriter();
    p.r.matched(101);
    const a = l.lend(ch, &to).?;
    p.r.unmatched(101);
    p.r.matched(101);
    const entry = p.w.segment.?.entryHeldBy(202).?;
    try testing.expectEqual(segment_mod.State.active, p.w.segment.?.stateOf(entry));
    // What was on its way resolves, and more is lent.
    const held = p.r.resolve(&from, a).?;
    defer held.release();
    const b = l.lend(ch, &to).?;
    p.r.giveBack(&from, b);
    p.r.unmatched(101);
}

test "a hold replaced while its free waits keeps the writer until that free is done" {
    if (!platform.supported) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init(small);
    defer p.deinit();
    const l = p.w.lender();
    const ch = try p.payload(10_000, 5);
    defer ch.release();
    const to = p.toReader();
    const from = p.fromWriter();
    p.r.matched(101);
    const first = p.r.resolve(&from, l.lend(ch, &to).?).?;
    // Its last release has begun, its free not yet run: as if it waited
    // for `mu`.
    try testing.expectEqual(@as(u32, 1), first.owner.?.refs.fetchSub(1, .acq_rel));
    const second = p.r.resolve(&from, l.lend(ch, &to).?).?;
    try testing.expect(second.owner != first.owner);
    p.r.unmatched(101);
    second.release();
    // The first's free still has its writer.
    try testing.expectEqual(@as(usize, 1), p.r.writers.count());
    first.owner.?.vtable.free(first.owner.?);
    try testing.expectEqual(@as(usize, 0), p.r.writers.count());
    try testing.expectEqual(@as(u32, 0), p.outstanding());
}
