//! Payload handles (docs/design/shmem-payload-segments.md, Payload handles).
//!
//! A `PayloadRef` is a change's serialized payload: its bytes, and an owner
//! that counts its holders. Each layer that keeps a payload (a writer's
//! history and its send snapshots, a reader's out-of-order buffer, the
//! participant's cache of samples from unmatched writers, the DCPS store)
//! retains the handle where it once copied the bytes, and releases it where it
//! once freed them. The last release frees the payload.
//!
//! A `PayloadRef` with no owner borrows its bytes: a received change, valid
//! for the call that delivers it. `keep` turns a borrowed payload into an
//! owned one, copying it once, and retains an owned one.
//!
//! The count is an ordinary atomic of this process, of 32 bits. The heap is
//! the only owner so far; shared-memory chunks come with phase 5's segment.

const std = @import("std");

/// What a payload's holders share: the count, and how to free the payload
/// when it reaches zero.
pub const Owner = struct {
    refs: std.atomic.Value(u32),
    vtable: *const VTable,

    pub const VTable = struct {
        /// Frees the payload, and the owner with it. Called once, by the
        /// last release.
        free: *const fn (*Owner) void,
    };
};

/// A payload allocated on the heap: `buf`, at `alignment`, of which the
/// handle's bytes are the first part. A separate allocation from `buf`, so
/// that the last holder can take `buf` itself (see `takeBuf`).
const Heap = struct {
    owner: Owner,
    alloc: std.mem.Allocator,
    buf: []u8,
    alignment: std.mem.Alignment,

    const vtable: Owner.VTable = .{ .free = free };

    fn free(o: *Owner) void {
        const self: *Heap = @fieldParentPtr("owner", o);
        const alloc = self.alloc;
        if (self.buf.len > 0) alloc.rawFree(self.buf, self.alignment, @returnAddress());
        alloc.destroy(self);
    }

    fn of(o: *Owner) ?*Heap {
        if (o.vtable != &vtable) return null;
        return @fieldParentPtr("owner", o);
    }
};

pub const PayloadRef = struct {
    /// The payload: encapsulation header and CDR. Empty for a change with
    /// no payload.
    bytes: []const u8 = &.{},
    /// Null when the bytes are borrowed, or empty.
    owner: ?*Owner = null,

    pub const empty: PayloadRef = .{};

    /// Borrows `bytes`: the caller keeps them alive while the handle is used.
    pub fn borrowed(bytes: []const u8) PayloadRef {
        return .{ .bytes = bytes };
    }

    /// A heap copy of `bytes`, with one holder. An empty payload allocates
    /// nothing.
    pub fn copy(alloc: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!PayloadRef {
        if (bytes.len == 0) return .empty;
        const buf = try alloc.dupe(u8, bytes);
        return adopt(alloc, buf, .@"1", buf.len) catch |err| {
            alloc.free(buf);
            return err;
        };
    }

    /// A handle owning `buf`, allocated with `alloc` at `alignment`, whose
    /// first `len` bytes are the payload. On failure the caller keeps `buf`.
    pub fn adopt(
        alloc: std.mem.Allocator,
        buf: []u8,
        alignment: std.mem.Alignment,
        len: usize,
    ) error{OutOfMemory}!PayloadRef {
        std.debug.assert(len <= buf.len);
        const h = try alloc.create(Heap);
        h.* = .{
            .owner = .{ .refs = .init(1), .vtable = &Heap.vtable },
            .alloc = alloc,
            .buf = buf,
            .alignment = alignment,
        };
        return .{ .bytes = buf[0..len], .owner = &h.owner };
    }

    /// A handle owning all of `buf`, allocated with `alloc`. Takes `buf`
    /// whatever it returns: on failure it is freed.
    pub fn owned(alloc: std.mem.Allocator, buf: []u8) error{OutOfMemory}!PayloadRef {
        if (buf.len == 0) {
            alloc.free(buf);
            return .empty;
        }
        return adopt(alloc, buf, .@"1", buf.len) catch |err| {
            alloc.free(buf);
            return err;
        };
    }

    /// A handle the caller may keep: this one retained if it has an owner,
    /// else a heap copy of the borrowed bytes.
    pub fn keep(self: PayloadRef, alloc: std.mem.Allocator) error{OutOfMemory}!PayloadRef {
        if (self.owner != null) return self.retain();
        return copy(alloc, self.bytes);
    }

    /// Another holder of the same payload. A borrowed handle stays borrowed.
    pub fn retain(self: PayloadRef) PayloadRef {
        if (self.owner) |o| _ = o.refs.fetchAdd(1, .monotonic);
        return self;
    }

    /// Lets go of the payload: the last holder frees it. Nothing for a
    /// borrowed handle.
    pub fn release(self: PayloadRef) void {
        const o = self.owner orelse return;
        // Release, so this holder's reads happen before the free; acquire
        // in the last holder, so the free happens after every holder's.
        if (o.refs.fetchSub(1, .acq_rel) == 1) o.vtable.free(o);
    }

    /// Whether `takeBuf` would succeed.
    pub fn canTake(self: PayloadRef, alloc: std.mem.Allocator) bool {
        const h = Heap.of(self.owner orelse return false) orelse return false;
        return h.alignment == .@"1" and
            h.buf.len == self.bytes.len and
            h.alloc.ptr == alloc.ptr and h.alloc.vtable == alloc.vtable and
            h.owner.refs.load(.acquire) == 1;
    }

    /// The payload as an allocation of `alloc`'s that the caller frees, with
    /// no copy, ending the handle. Only for the last holder of a heap payload
    /// that is exactly its allocation, at alignment 1; null otherwise, and
    /// the handle is unchanged.
    pub fn takeBuf(self: PayloadRef, alloc: std.mem.Allocator) ?[]u8 {
        if (!self.canTake(alloc)) return null;
        const h = Heap.of(self.owner.?).?;
        const buf = h.buf;
        h.alloc.destroy(h);
        return buf;
    }
};

const testing = std.testing;

test "PayloadRef: the last release frees a copy" {
    const p = try PayloadRef.copy(testing.allocator, "payload");
    const q = p.retain();
    p.release();
    try testing.expectEqualStrings("payload", q.bytes);
    q.release();
}

test "PayloadRef: keep copies a borrowed payload once and retains an owned one" {
    var bytes = [_]u8{ 1, 2, 3 };
    const kept = try PayloadRef.borrowed(&bytes).keep(testing.allocator);
    defer kept.release();
    bytes[0] = 9;
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, kept.bytes);
    const again = try kept.keep(testing.allocator);
    defer again.release();
    try testing.expectEqual(kept.bytes.ptr, again.bytes.ptr);
}

test "PayloadRef: an empty payload allocates nothing" {
    const p = try PayloadRef.copy(testing.allocator, &.{});
    try testing.expect(p.owner == null);
    p.release();
}

test "PayloadRef: a handle that can't be made frees what it was to own" {
    // FailingAllocator checks that nothing leaks: index 0 is the bytes, and
    // index 1 the owner, which fails.
    var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, PayloadRef.copy(fa.allocator(), "bytes"));

    fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    const buf = try fa.allocator().dupe(u8, "bytes");
    try testing.expectError(error.OutOfMemory, PayloadRef.owned(fa.allocator(), buf));

    // An empty buffer becomes the empty payload, and is freed.
    const empty = try PayloadRef.owned(testing.allocator, try testing.allocator.alloc(u8, 0));
    try testing.expect(empty.owner == null);
}

test "PayloadRef: only the sole holder of an exact heap payload takes its buffer" {
    const alloc = testing.allocator;
    const p = try PayloadRef.copy(alloc, "abc");
    const q = p.retain();
    try testing.expect(p.takeBuf(alloc) == null);
    q.release();
    const buf = p.takeBuf(alloc).?;
    defer alloc.free(buf);
    try testing.expectEqualStrings("abc", buf);

    // A payload shorter than its allocation, or at another alignment, stays.
    const loan = try alloc.alignedAlloc(u8, .@"8", 8);
    const r = try PayloadRef.adopt(alloc, loan, .@"8", 5);
    defer r.release();
    try testing.expect(r.takeBuf(alloc) == null);
}
