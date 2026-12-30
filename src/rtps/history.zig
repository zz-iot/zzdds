//! RTPS History Cache (RTPS 2.5 §8.4.1).
//!
//! Stores a writer's CacheChange records. A reader keeps none: it hands each
//! change to its callback, and the DCPS store is its cache.
//!
//!   Writer side: call `addWriterChange` — the cache assigns the next SN.
//!   `addLoanedWriterChange` adopts a buffer from `loanPayload` instead of
//!   copying the payload.
//!
//!   KEEP_LAST (depth N): retains at most N changes; oldest is released when
//!   full.
//!   KEEP_ALL: retains all changes until explicitly removed.
//!
//! Each change's payload is a `PayloadRef`: the cache is one of its holders,
//! and a send snapshot retains it rather than copying it.
//!
//! Not thread-safe — callers must hold a lock.

const std = @import("std");
const guid_mod = @import("guid.zig");
const sn_mod = @import("sequence_number.zig");
const time_mod = @import("../util/time.zig");
const payload_mod = @import("payload.zig");

pub const PayloadRef = payload_mod.PayloadRef;
pub const PayloadOwner = payload_mod.Owner;
pub const Lender = payload_mod.Lender;
pub const Guid = guid_mod.Guid;
pub const SequenceNumber = sn_mod.SequenceNumber;
pub const RtpsTimestamp = time_mod.RtpsTimestamp;

// ── CacheChange ───────────────────────────────────────────────────────────────

/// Alignment of a payload loan (`HistoryCache.loanPayload`): 8, so a typed
/// store into a zidl reservation of elements up to 4 bytes wide is aligned
/// (the CDR stream starts 4 bytes in, after the encapsulation header). See
/// docs/design/loaned-builders.md, decision 9.
pub const payload_loan_alignment: std.mem.Alignment = .@"8";

/// A buffer from `HistoryCache.loanPayload`.
pub const PayloadLoan = []align(payload_loan_alignment.toByteUnits()) u8;

/// The padding an XCDR `payload` needs to end on a 4-byte boundary: XTypes
/// 1.3 §7.6.3.1.2 has a writer pad it and count the padding in the low two
/// bits of the options' second byte. Zero for one already aligned, or with
/// an encapsulation that isn't XCDR, whose options zzdds leaves alone.
pub fn encapsulationPadding(payload: []const u8) u2 {
    if (payload.len < 4 or payload[0] != 0) return 0;
    switch (payload[1]) {
        0x00...0x03, 0x06...0x0b => {},
        else => return 0,
    }
    return @intCast((4 - payload.len % 4) % 4);
}

/// Pads the payload in `buf[0..len]` with `pad` zero octets, which `buf` has
/// room for, and counts them in its options. Returns the padded length.
pub fn padEncapsulation(buf: []u8, len: usize, pad: u2) usize {
    @memset(buf[len..][0..pad], 0);
    buf[3] = (buf[3] & ~@as(u8, 3)) | pad;
    return len + pad;
}

/// A change's payload, as a writer hands it to its history.
pub const Payload = union(enum) {
    /// Bytes the history copies; the caller keeps them.
    copy: []const u8,
    /// A buffer from `loanPayload`, whose first `len` bytes are the payload.
    /// The history adopts it, or frees it if the write fails: either way the
    /// caller gives it up.
    loan: struct { buf: PayloadLoan, len: usize },

    /// The payload's bytes.
    pub fn bytes(self: Payload) []const u8 {
        return switch (self) {
            .copy => |d| d,
            .loan => |l| l.buf[0..l.len],
        };
    }
};

/// Opaque 16-byte instance handle.
/// For keyed types: MD5 of serialized key fields (§9.6.3.3).
/// For keyless types: all zeros.
pub const InstanceHandle = [16]u8;
pub const INSTANCE_HANDLE_NIL: InstanceHandle = std.mem.zeroes([16]u8);

/// The values are RTPS PID_STATUS_INFO's flags (StatusInfo_t): disposed is
/// 0x1, unregistered 0x2, and both is an unregister that also disposes, as
/// `unregister_instance` does under WRITER_DATA_LIFECYCLE
/// `autodispose_unregistered_instances`.
pub const ChangeKind = enum(u8) {
    alive = 0,
    not_alive_disposed = 1,
    not_alive_unregistered = 2,
    not_alive_disposed_unregistered = 3,

    /// Whether the change disposes its instance.
    pub fn disposes(self: ChangeKind) bool {
        return @backingInt(self) & 0x1 != 0;
    }

    /// Whether the change unregisters its writer from its instance.
    pub fn unregisters(self: ChangeKind) bool {
        return @backingInt(self) & 0x2 != 0;
    }
};

/// What a reader's DCPS layer did with a change the protocol reader handed it.
pub const Delivery = enum {
    /// Kept in the reader's cache, or staged in a coherent set.
    kept,
    /// Left out by the reader's own choice: a content or time filter, or
    /// exclusive ownership. Owed history may legitimately leave it out.
    filtered,
    /// Lost: RESOURCE_LIMITS rejected it, or there was no memory to keep it.
    /// History owed with it cannot complete.
    dropped,
};

/// One change stored in the history cache.
///
/// `data` contains the full serialized payload: 4-byte CDR encapsulation header
/// followed by CDR-encoded data bytes. `owner` counts its holders (see
/// `payload.zig`); a change without one borrows `data`, as a received change
/// does for the call that delivers it.
pub const CacheChange = struct {
    kind: ChangeKind,
    writer_guid: Guid,
    sequence_number: SequenceNumber,
    source_timestamp: RtpsTimestamp,
    instance_handle: InstanceHandle,
    /// MD5 of serialized key fields. All zeros for keyless types.
    key_hash: [16]u8,
    /// Serialized payload (encap header + CDR). Empty for NOT_ALIVE_* changes.
    data: []const u8,
    /// The owner of `data`, or null when it is borrowed (or empty).
    owner: ?*PayloadOwner = null,
    /// More inline QoS parameters to send with the change, encoded as
    /// `MessageBuilder.DataParams.inline_qos_params`, and held like `data`.
    /// Not sent with a change that is fragmented.
    inline_qos: []const u8 = &.{},
    /// When non-null, this change is part of a coherent set.
    /// Value = the writer SN of the set's first sample; emitted as PID_COHERENT_SET.
    coherent_set_sn: ?SequenceNumber = null,
    /// Per-publisher monotonically-increasing group sequence number for this
    /// sample; emitted as PID_GROUP_SEQ_NUM.  null = not part of a group coherent set.
    group_seq_num: ?SequenceNumber = null,
    /// The group sequence number of the first sample in this group coherent
    /// set, which identifies the set (RTPS 2.5 §8.7.6); emitted as
    /// PID_GROUP_COHERENT_SET on every sample of the set.
    group_coherent_sn: ?SequenceNumber = null,
    /// Writer side only: digest of the publisher's writers when the set was
    /// written (RTPS 2.5 §9.3.2.5); emitted as PID_WRITER_GROUP_INFO.
    writer_group_info: ?[4]u8 = null,
    /// Reader side only: this sample's PID_LIFESPAN inline QoS, if the writer sent
    /// one (RTPS §8.7.2 Table 8.85 lists LIFESPAN as eligible for in-line QoS).
    /// null = not present on this sample; the reader falls back to whatever
    /// duration it learned for this writer via SEDP discovery.
    inline_lifespan_ns: ?i64 = null,
    /// Reader side only: reassembled from DATA_FRAGs none of which carried
    /// PID_KEY_HASH, and not hashed by the reader's sample processor. The
    /// DCPS reader hashes its payload with its type's key-hash functions,
    /// as the participant does a DATA's (resolveKeyHash).
    key_hash_absent: bool = false,

    /// The change's payload as a handle (borrowed if it has no owner).
    pub fn payload(self: *const CacheChange) PayloadRef {
        return .{ .bytes = self.data, .owner = self.owner };
    }

    /// Sets the change's payload to `p`, which it then holds.
    pub fn setPayload(self: *CacheChange, p: PayloadRef) void {
        self.data = p.bytes;
        self.owner = p.owner;
    }
};

// ── HistoryCache ──────────────────────────────────────────────────────────────

pub const HistoryKind = enum { keep_last, keep_all };

/// Controls which inline QoS PIDs are emitted when a deferred coherent/ordered
/// batch is flushed.
pub const CoherentFlushMode = enum(u2) {
    /// resume_publications: flush as ordinary data, no inline QoS.
    none,
    /// ordered_access without coherent_access: emit PID_GROUP_SEQ_NUM only.
    group_seq_only,
    /// coherent_access with INSTANCE/TOPIC scope: emit PID_COHERENT_SET only.
    coherent_only,
    /// coherent_access with GROUP scope: emit PID_COHERENT_SET + PID_GROUP_SEQ_NUM + PID_GROUP_COHERENT_SET.
    full,
};

/// One GROUP coherent set across the writers of a publisher (RTPS 2.5 §8.7.6),
/// computed by the publisher before it flushes any of its writers.
pub const GroupCoherentSet = struct {
    /// Group sequence number of the set's first sample, which identifies the
    /// set: every sample's and End Coherent Set marker's PID_GROUP_COHERENT_SET.
    first_gsn: SequenceNumber,
    /// Group sequence number of the End Coherent Set markers: one past the
    /// set's last sample.
    end_gsn: SequenceNumber,
    /// Digest of the publisher's writers (PID_WRITER_GROUP_INFO).
    writer_group_info: [4]u8,
};

pub const HistoryCache = struct {
    alloc: std.mem.Allocator,
    kind: HistoryKind,
    /// For KEEP_LAST: maximum number of changes to retain.
    /// For KEEP_ALL: ignored.
    depth: u32,
    changes: std.ArrayListUnmanaged(CacheChange),
    /// Writer-side: next sequence number to assign (starts at 1).
    next_sn: SequenceNumber,
    /// Writer-side: changes `reserve` has made room for that are not yet
    /// added. `changes` always has capacity for them on top of its items.
    reserved: usize = 0,
    /// Writer-side: the participant's shared-memory segment, which holds
    /// the payloads it takes instead of the heap. Set by the writer.
    lender: ?Lender = null,

    const Self = @This();

    pub fn init(alloc: std.mem.Allocator, kind: HistoryKind, depth: u32) Self {
        return .{
            .alloc = alloc,
            .kind = kind,
            // Clamp depth to ≥1 for KEEP_LAST so the cache always holds at least one.
            .depth = if (kind == .keep_last and depth == 0) 1 else depth,
            .changes = .empty,
            .next_sn = 1,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.changes.items) |ch| self.freeData(ch);
        self.changes.deinit(self.alloc);
    }

    /// Lets go of a change's payload: freed unless a send still holds it.
    fn freeData(_: *Self, ch: CacheChange) void {
        ch.payload().release();
    }

    /// A buffer to serialize a payload into, in place, for
    /// `addLoanedWriterChange` to adopt, or `returnPayload` to free. Needs no
    /// lock: it only allocates.
    pub fn loanPayload(self: *const Self, size: usize) Lender.LoanError!PayloadLoan {
        if (self.lender) |l| if (try l.loan(size)) |chunk| return chunk[0..size];
        return self.alloc.alignedAlloc(u8, payload_loan_alignment, size);
    }

    /// Frees a `loanPayload` buffer never added. Needs no lock.
    pub fn returnPayload(self: *const Self, buf: PayloadLoan) void {
        if (self.lender) |l| if (l.unloan(buf)) return;
        self.alloc.free(buf);
    }

    /// Frees what a payload owns: a loan, never added.
    pub fn dropPayload(self: *const Self, payload: Payload) void {
        switch (payload) {
            .copy => {},
            .loan => |l| self.returnPayload(l.buf),
        }
    }

    // ── Writer-side ───────────────────────────────────────────────────────────

    /// Add a new change, copying `data`. Returns the assigned sequence number.
    /// For KEEP_LAST, trims the oldest entry for `instance_handle` when that
    /// instance's count reaches `depth`, leaving other instances untouched.
    pub fn addWriterChange(
        self: *Self,
        kind: ChangeKind,
        writer_guid: Guid,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: []const u8,
    ) !SequenceNumber {
        // Into a chunk when the segment takes one that size.
        const p = (if (self.lender) |l| try l.copy(data) else null) orelse try PayloadRef.copy(self.alloc, data);
        errdefer p.release();
        // Before the trim, so a failure leaves the instance's last change.
        try self.changes.ensureTotalCapacity(self.alloc, self.changes.items.len + self.reserved + 1);
        return self.addOwnedLocked(kind, writer_guid, source_timestamp, instance_handle, key_hash, p);
    }

    /// `addWriterChange`, adopting the first `used_len` bytes of `buf` (from
    /// `loanPayload`) instead of copying them. Takes `buf` whatever it
    /// returns: on failure it is freed. A payload that came out shorter
    /// than its loan gives back the rest when the allocator can shrink it in
    /// place, and otherwise keeps it, rather than copying.
    pub fn addLoanedWriterChange(
        self: *Self,
        kind: ChangeKind,
        writer_guid: Guid,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        buf: PayloadLoan,
        used_len: usize,
    ) !SequenceNumber {
        std.debug.assert(used_len <= buf.len);
        if (self.lender) |l| if (try l.adopt(buf, used_len)) |p| {
            errdefer p.release();
            try self.changes.ensureTotalCapacity(self.alloc, self.changes.items.len + self.reserved + 1);
            return self.addOwnedLocked(kind, writer_guid, source_timestamp, instance_handle, key_hash, p);
        };
        const kept: []u8 = if (used_len < buf.len and self.alloc.resize(buf, used_len)) buf[0..used_len] else buf;
        const p = PayloadRef.adopt(self.alloc, kept, payload_loan_alignment, used_len) catch |err| {
            self.alloc.rawFree(kept, payload_loan_alignment, @returnAddress());
            return err;
        };
        errdefer p.release();
        // Before the trim, so a failure leaves the instance's last change.
        try self.changes.ensureTotalCapacity(self.alloc, self.changes.items.len + self.reserved + 1);
        return self.addOwnedLocked(kind, writer_guid, source_timestamp, instance_handle, key_hash, p);
    }

    /// Makes room for `n` changes, added later with `addReservedWriterChange`.
    pub fn reserve(self: *Self, n: usize) !void {
        try self.changes.ensureTotalCapacity(self.alloc, self.changes.items.len + self.reserved + n);
        self.reserved += n;
    }

    /// Gives back room for `n` reserved changes never added.
    pub fn release(self: *Self, n: usize) void {
        self.reserved -= n;
    }

    /// Adds a change without allocating, taking the caller's hold on `data`.
    /// With `uses_reservation`, the change takes one reserved slot; without,
    /// it must replace a change of its instance under KEEP_LAST 1, and takes
    /// that change's slot.
    pub fn addReservedWriterChange(
        self: *Self,
        kind: ChangeKind,
        writer_guid: Guid,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: PayloadRef,
        uses_reservation: bool,
        inline_qos: []const u8,
    ) SequenceNumber {
        if (uses_reservation) self.reserved -= 1;
        const sn = self.addOwnedLocked(kind, writer_guid, source_timestamp, instance_handle, key_hash, data);
        self.changes.items[self.changes.items.len - 1].inline_qos = inline_qos;
        return sn;
    }

    /// Adds a change holding `data` into capacity already made.
    fn addOwnedLocked(
        self: *Self,
        kind: ChangeKind,
        writer_guid: Guid,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: PayloadRef,
    ) SequenceNumber {
        const sn = self.next_sn;
        self.next_sn += 1;
        self.trimForKeepLast(instance_handle);
        self.changes.appendAssumeCapacity(.{
            .kind = kind,
            .writer_guid = writer_guid,
            .sequence_number = sn,
            .source_timestamp = source_timestamp,
            .instance_handle = instance_handle,
            .key_hash = key_hash,
            .data = data.bytes,
            .owner = data.owner,
        });
        return sn;
    }

    /// Advance next_sn without creating a cache entry.
    /// Used to allocate a sequence number for a transient wire-only message
    /// (e.g. the EOC marker) that must not appear in the history cache.
    pub fn allocSn(self: *Self) SequenceNumber {
        const sn = self.next_sn;
        self.next_sn += 1;
        return sn;
    }

    // ── Lookup ────────────────────────────────────────────────────────────────

    /// Find a change by sequence number. Returns null if not in cache.
    pub fn getChange(self: *const Self, sn: SequenceNumber) ?*const CacheChange {
        for (self.changes.items) |*ch| {
            if (ch.sequence_number == sn) return ch;
        }
        return null;
    }

    /// Remove and free the change with the given sequence number.
    pub fn removeChange(self: *Self, sn: SequenceNumber) void {
        var i: usize = 0;
        while (i < self.changes.items.len) {
            if (self.changes.items[i].sequence_number == sn) {
                self.freeData(self.changes.orderedRemove(i));
                return;
            }
            i += 1;
        }
    }

    /// Remove and free all changes with SN ≤ `up_to_sn`.
    /// Called by StatefulWriter when readers acknowledge.
    pub fn removeChangesUpTo(self: *Self, up_to_sn: SequenceNumber) void {
        var i: usize = 0;
        while (i < self.changes.items.len) {
            if (self.changes.items[i].sequence_number <= up_to_sn) {
                self.freeData(self.changes.orderedRemove(i));
            } else {
                i += 1;
            }
        }
    }

    /// Remove and free a writer's changes with SN ≤ `up_to_sn`. For a
    /// writer's cache only: sorted by SN (see hasWriterChangeIn), so they are
    /// a prefix.
    pub fn removeWriterChangesUpTo(self: *Self, up_to_sn: SequenceNumber) void {
        var n: usize = 0;
        while (n < self.changes.items.len and self.changes.items[n].sequence_number <= up_to_sn) : (n += 1) {
            self.freeData(self.changes.items[n]);
        }
        self.changes.replaceRangeAssumeCapacity(0, n, &.{});
    }

    // ── SN range queries ──────────────────────────────────────────────────────

    /// Smallest SN in the cache, or 0 if empty.
    pub fn minSn(self: *const Self) SequenceNumber {
        var min: SequenceNumber = std.math.maxInt(i64);
        for (self.changes.items) |*ch| {
            if (ch.sequence_number < min) min = ch.sequence_number;
        }
        return if (min == std.math.maxInt(i64)) 0 else min;
    }

    /// Largest SN in the cache, or 0 if empty.
    pub fn maxSn(self: *const Self) SequenceNumber {
        var max: SequenceNumber = 0;
        for (self.changes.items) |*ch| {
            if (ch.sequence_number > max) max = ch.sequence_number;
        }
        return max;
    }

    /// Whether the cache holds a change with an SN in [first, last].  For a
    /// writer's cache only: addWriterChange appends in SN order and removals
    /// keep it, so the changes are sorted by SN.
    pub fn hasWriterChangeIn(self: *const Self, first: SequenceNumber, last: SequenceNumber) bool {
        if (first > last) return false;
        const items = self.changes.items;
        // The first change with SN >= first.
        var lo: usize = 0;
        var hi: usize = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].sequence_number < first) lo = mid + 1 else hi = mid;
        }
        return lo < items.len and items[lo].sequence_number <= last;
    }

    /// Number of changes currently in the cache.
    pub fn len(self: *const Self) usize {
        return self.changes.items.len;
    }

    // ── Internal ──────────────────────────────────────────────────────────────

    fn trimForKeepLast(self: *Self, ih: InstanceHandle) void {
        if (self.kind != .keep_last) return;
        if (self.depth == 0) return;
        // Count how many changes we already have for this instance.
        var count: usize = 0;
        for (self.changes.items) |*ch| {
            if (std.mem.eql(u8, &ch.instance_handle, &ih)) count += 1;
        }
        // Evict the oldest entry for this instance until count < depth.
        while (count >= self.depth) {
            var i: usize = 0;
            while (i < self.changes.items.len) : (i += 1) {
                if (std.mem.eql(u8, &self.changes.items[i].instance_handle, &ih)) {
                    self.freeData(self.changes.orderedRemove(i));
                    count -= 1;
                    break;
                }
            }
        }
    }
};

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn makeGuid(b: u8) Guid {
    return .{
        .prefix = .{ .bytes = @as([12]u8, @splat(b)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0xC1 },
    };
}

const ZERO_TS: RtpsTimestamp = .{ .seconds = 0, .fraction = 0 };
const NIL_IH: InstanceHandle = INSTANCE_HANDLE_NIL;
const NIL_KH: [16]u8 = std.mem.zeroes([16]u8);

test "HistoryCache KEEP_LAST depth=1 evicts oldest" {
    var cache = HistoryCache.init(testing.allocator, .keep_last, 1);
    defer cache.deinit();

    const g = makeGuid(1);
    const sn1 = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "hello");
    try testing.expectEqual(@as(usize, 1), cache.len());
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "world");
    // After second add, first was evicted.
    try testing.expectEqual(@as(usize, 1), cache.len());
    try testing.expectEqual(@as(?*const CacheChange, null), cache.getChange(sn1));
}

test "HistoryCache KEEP_ALL retains all" {
    var cache = HistoryCache.init(testing.allocator, .keep_all, 0);
    defer cache.deinit();

    const g = makeGuid(2);
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "a");
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "b");
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "c");
    try testing.expectEqual(@as(usize, 3), cache.len());
}

test "HistoryCache getChange and removeChange" {
    var cache = HistoryCache.init(testing.allocator, .keep_all, 0);
    defer cache.deinit();

    const g = makeGuid(3);
    const sn1 = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "data1");
    const sn2 = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "data2");

    const ch = cache.getChange(sn1).?;
    try testing.expectEqualStrings("data1", ch.data);
    try testing.expectEqual(sn1, ch.sequence_number);

    cache.removeChange(sn1);
    try testing.expectEqual(@as(?*const CacheChange, null), cache.getChange(sn1));
    try testing.expect(cache.getChange(sn2) != null);
}

test "HistoryCache removeChangesUpTo" {
    var cache = HistoryCache.init(testing.allocator, .keep_all, 0);
    defer cache.deinit();

    const g = makeGuid(4);
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "a");
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "b");
    const sn3 = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "c");

    cache.removeChangesUpTo(2);
    try testing.expectEqual(@as(usize, 1), cache.len());
    try testing.expect(cache.getChange(sn3) != null);
}

test "HistoryCache minSn maxSn" {
    var cache = HistoryCache.init(testing.allocator, .keep_all, 0);
    defer cache.deinit();

    try testing.expectEqual(@as(SequenceNumber, 0), cache.minSn());
    try testing.expectEqual(@as(SequenceNumber, 0), cache.maxSn());

    const g = makeGuid(5);
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "x");
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "y");

    try testing.expectEqual(@as(SequenceNumber, 1), cache.minSn());
    try testing.expectEqual(@as(SequenceNumber, 2), cache.maxSn());
}

test "HistoryCache KEEP_LAST per-instance: depth=1 evicts per-instance not globally" {
    var cache = HistoryCache.init(testing.allocator, .keep_last, 1);
    defer cache.deinit();

    const g = makeGuid(7);
    var ih_a: InstanceHandle = std.mem.zeroes([16]u8);
    var ih_b: InstanceHandle = std.mem.zeroes([16]u8);
    ih_a[0] = 0xAA;
    ih_b[0] = 0xBB;

    // Write one change for instance A, one for instance B.
    const sn_a1 = try cache.addWriterChange(.alive, g, ZERO_TS, ih_a, NIL_KH, "a1");
    const sn_b1 = try cache.addWriterChange(.alive, g, ZERO_TS, ih_b, NIL_KH, "b1");
    try testing.expectEqual(@as(usize, 2), cache.len()); // both retained

    // Write a second change for instance A — should evict a1 but not b1.
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, ih_a, NIL_KH, "a2");
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(@as(?*const CacheChange, null), cache.getChange(sn_a1));
    try testing.expect(cache.getChange(sn_b1) != null);
}

test "HistoryCache KEEP_LAST per-instance: depth=2 independent per instance" {
    var cache = HistoryCache.init(testing.allocator, .keep_last, 2);
    defer cache.deinit();

    const g = makeGuid(8);
    var ih_a: InstanceHandle = std.mem.zeroes([16]u8);
    ih_a[0] = 0xAA;

    const sn1 = try cache.addWriterChange(.alive, g, ZERO_TS, ih_a, NIL_KH, "1");
    const sn2 = try cache.addWriterChange(.alive, g, ZERO_TS, ih_a, NIL_KH, "2");
    try testing.expectEqual(@as(usize, 2), cache.len());
    // Third write: evicts sn1 (oldest for ih_a), keeps sn2 and new.
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, ih_a, NIL_KH, "3");
    try testing.expectEqual(@as(usize, 2), cache.len());
    try testing.expectEqual(@as(?*const CacheChange, null), cache.getChange(sn1));
    try testing.expect(cache.getChange(sn2) != null);
}

test "HistoryCache: a change evicted while a send holds its payload stays readable until released" {
    var cache = HistoryCache.init(testing.allocator, .keep_last, 1);
    defer cache.deinit();
    const g = makeGuid(2);
    const sn = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "first");
    // A send snapshot retains the payload rather than copying it.
    const held = cache.getChange(sn).?.payload().retain();
    try testing.expectEqual(@intFromPtr(cache.getChange(sn).?.data.ptr), @intFromPtr(held.bytes.ptr));
    // KEEP_LAST 1: the next write evicts it; the snapshot's hold keeps it.
    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "second");
    try testing.expectEqual(@as(?*const CacheChange, null), cache.getChange(sn));
    try testing.expectEqualStrings("first", held.bytes);
    held.release();
}

test "HistoryCache adopts a loaned payload, with no copy, and frees it at its alignment" {
    // KEEP_LAST 1: the second change evicts the first, freeing the loan the
    // way the testing allocator checks, at the alignment it was made with.
    var cache = HistoryCache.init(testing.allocator, .keep_last, 1);
    defer cache.deinit();
    const g = makeGuid(1);

    const buf = try cache.loanPayload(7);
    try testing.expect(std.mem.isAligned(@intFromPtr(buf.ptr), payload_loan_alignment.toByteUnits()));
    @memcpy(buf, "adopted");
    const sn = try cache.addLoanedWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, buf, buf.len);
    const ch = cache.getChange(sn).?;
    try testing.expectEqual(@intFromPtr(buf.ptr), @intFromPtr(ch.data.ptr));
    try testing.expectEqualStrings("adopted", ch.data);

    _ = try cache.addWriterChange(.alive, g, ZERO_TS, NIL_IH, NIL_KH, "copied");
    try testing.expectEqual(@as(?*const CacheChange, null), cache.getChange(sn));
}

test "HistoryCache adopts the used part of a longer loan" {
    var cache = HistoryCache.init(testing.allocator, .keep_all, 0);
    defer cache.deinit();
    const buf = try cache.loanPayload(64);
    @memcpy(buf[0..4], "used");
    const sn = try cache.addLoanedWriterChange(.alive, makeGuid(1), ZERO_TS, NIL_IH, NIL_KH, buf, 4);
    try testing.expectEqualStrings("used", cache.getChange(sn).?.data);
    // An empty one too: nothing to keep, and nothing to free later.
    const empty = try cache.loanPayload(8);
    const sn_empty = try cache.addLoanedWriterChange(.not_alive_unregistered, makeGuid(1), ZERO_TS, NIL_IH, NIL_KH, empty, 0);
    try testing.expectEqual(@as(usize, 0), cache.getChange(sn_empty).?.data.len);
}

test "HistoryCache frees a loan it fails to add" {
    // The loan is allocation 0; the change list's growth, allocation 1, fails.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    var cache = HistoryCache.init(failing.allocator(), .keep_all, 0);
    defer cache.deinit();
    const buf = try cache.loanPayload(16);
    try testing.expectError(error.OutOfMemory, cache.addLoanedWriterChange(.alive, makeGuid(1), ZERO_TS, NIL_IH, NIL_KH, buf, buf.len));
    try testing.expectEqual(@as(usize, 0), cache.len());
}
