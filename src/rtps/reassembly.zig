//! Fragment reassembly for one sample: its DATA_FRAG submessages are collected
//! here until every fragment has arrived.

const std = @import("std");
const msg = @import("message/root.zig");
const sn_mod = @import("sequence_number.zig");
const history_mod = @import("history.zig");
const time_mod = @import("../util/time.zig");

const SequenceNumber = sn_mod.SequenceNumber;
const ChangeKind = history_mod.ChangeKind;

/// Whether a DATA or DATA_FRAG's inline QoS carries a PID_KEY_HASH.
fn hasKeyHash(inline_qos: ?msg.submessage.InlineQos) bool {
    const kh = (inline_qos orelse return false).get(.key_hash) orelse return false;
    return kh.len == 16;
}

/// The PID_KEY_HASH of a DATA or DATA_FRAG's inline QoS, or all zeroes when
/// it carries none.
pub fn keyHashFromInlineQos(inline_qos: ?msg.submessage.InlineQos) [16]u8 {
    if (inline_qos) |iq| {
        if (iq.get(.key_hash)) |bytes| {
            if (bytes.len == 16) return bytes[0..16].*;
        }
    }
    return std.mem.zeroes([16]u8);
}

/// Hashes a change's payload into its key hash.
pub const KeyHashFn = *const fn (ctx: *anyopaque, payload: []const u8) [16]u8;

/// A reader's key-hash functions, for a change that arrived without
/// PID_KEY_HASH: `alive` hashes a complete sample, and `key_only` the
/// key-only payload of a dispose or unregister. Without one, the key hash
/// stays zero.
pub const KeyHashers = struct {
    ctx: *anyopaque = undefined,
    alive: ?KeyHashFn = null,
    key_only: ?KeyHashFn = null,

    /// The key hash of a `kind` change carrying `payload`, or null with no
    /// function for it.
    pub fn hash(self: KeyHashers, kind: ChangeKind, payload: []const u8) ?[16]u8 {
        const f = (if (kind == .alive) self.alive else self.key_only) orelse return null;
        return f(self.ctx, payload);
    }
};

/// The change kind a DATA or DATA_FRAG's PID_STATUS_INFO says, or alive when
/// it carries none.
pub fn changeKindFromInlineQos(inline_qos: ?msg.submessage.InlineQos) ChangeKind {
    const si = (inline_qos orelse return .alive).get(.status_info) orelse return .alive;
    if (si.len < 4) return .alive;
    // StatusInfo_t is {unused,unused,unused,status} (RTPS 2.5 §9.4.5.11),
    // always big-endian regardless of message endianness.
    const v = std.mem.readInt(u32, si[0..4], .big);
    // Both bits (0x3) is an unregister that also disposes: the instance is
    // NOT_ALIVE_DISPOSED, and the writer no longer has it registered. Other
    // bits are reserved.
    return switch (v & 0x3) {
        0x1 => .not_alive_disposed,
        0x2 => .not_alive_unregistered,
        0x3 => .not_alive_disposed_unregistered,
        else => .alive,
    };
}

/// A DATA or DATA_FRAG's PID_LIFESPAN (RTPS 2.5 §8.7.2 Table 8.85) in
/// nanoseconds, or null when it carries none or DURATION_INFINITE: the
/// writer's discovered lifespan applies then.
pub fn lifespanFromInlineQos(inline_qos: ?msg.submessage.InlineQos, little_endian: bool) ?i64 {
    const ls = (inline_qos orelse return null).get(.lifespan) orelse return null;
    if (ls.len < 8) return null;
    const order: std.builtin.Endian = if (little_endian) .little else .big;
    const rd = time_mod.RtpsDuration{
        .seconds = std.mem.readInt(i32, ls[0..4], order),
        .fraction = std.mem.readInt(u32, ls[4..8], order),
    };
    if (rd.isInfinite()) return null;
    return rd.toDuration().toNs();
}

/// Bounds on the fragmented samples a reader reassembles at once for one
/// matched writer. 0 is no bound.
pub const Limits = struct {
    /// Samples in reassembly.
    max_samples: u32 = 16,
    /// Bytes they declare together; a larger sample is never reassembled.
    max_bytes: u32 = 256 * 1024 * 1024,
};

// ── ReassemblyEntry ───────────────────────────────────────────────────────────

/// In-progress fragment reassembly for one (writer, sequence_number) pair.
/// Allocated when the first DATA_FRAG fragment arrives; freed on completion or
/// when the WriterProxy is removed.
pub const ReassemblyEntry = struct {
    data: []u8,
    data_size: u32,
    fragment_size: u16,
    total_frags: u32,
    received: std.DynamicBitSet,
    /// Source timestamp from the INFO_TS submessage preceding fragment 1, else
    /// the first fragment to arrive. Carried forward to the assembled CacheChange for BY_SOURCE_TIMESTAMP
    /// destination-order QoS and history-cache ordering.
    source_timestamp: time_mod.RtpsTimestamp,
    /// MD5 key hash from PID_KEY_HASH inline QoS: fragment 1's, else that of
    /// the first fragment to arrive, else zero.
    key_hash: [16]u8,
    /// Whether a fragment carried PID_KEY_HASH: without one, the reader
    /// hashes the completed payload (KeyHashers).
    has_key_hash: bool,
    /// The inline QoS below only fragment 1 carries (RTPS 2.5 §8.7.6,
    /// §9.6.3). Fragments can arrive in any order, so it is captured
    /// when fragment 1's bytes are first taken. Its PID_STATUS_INFO: a dispose or unregister
    /// past a fragment is reassembled too.
    kind: ChangeKind = .alive,
    /// Its PID_LIFESPAN, in nanoseconds (lifespanFromInlineQos).
    inline_lifespan_ns: ?i64 = null,
    coherent_set_sn: ?SequenceNumber = null,
    group_seq_num: ?SequenceNumber = null,
    group_coherent_sn: ?SequenceNumber = null,

    /// The fragments a sample of `data_size` bytes takes, rounded up; any
    /// sizes a peer declares, without overflow.
    pub fn fragmentCount(data_size: u32, fragment_size: u16) u32 {
        return data_size / fragment_size + @intFromBool(data_size % fragment_size != 0);
    }

    /// An empty reassembly for the sample `df` is a fragment of, or null when
    /// `df` declares no fragments.
    pub fn init(alloc: std.mem.Allocator, df: msg.submessage.DataFragSubmessage, source_timestamp: time_mod.RtpsTimestamp) !?ReassemblyEntry {
        if (df.fragment_size == 0 or df.data_size == 0) return null;
        const total_frags = fragmentCount(df.data_size, df.fragment_size);
        const data = try alloc.alloc(u8, df.data_size);
        errdefer alloc.free(data);
        return .{
            .data = data,
            .data_size = df.data_size,
            .fragment_size = df.fragment_size,
            .total_frags = total_frags,
            .received = try std.DynamicBitSet.initEmpty(alloc, total_frags),
            .source_timestamp = source_timestamp,
            .key_hash = keyHashFromInlineQos(df.inline_qos),
            .has_key_hash = hasKeyHash(df.inline_qos),
        };
    }

    pub fn clone(self: *const ReassemblyEntry, alloc: std.mem.Allocator) !ReassemblyEntry {
        var copy = self.*;
        copy.data = try alloc.dupe(u8, self.data);
        errdefer alloc.free(copy.data);
        copy.received = try self.received.clone(alloc);
        return copy;
    }

    pub fn deinit(self: *ReassemblyEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.data);
        self.received.deinit();
    }

    pub fn isComplete(self: *const ReassemblyEntry) bool {
        return self.received.count() == self.total_frags;
    }

    /// The change this complete reassembly is, with `payload`: its bytes, or
    /// a handle made of them.
    pub fn change(self: *const ReassemblyEntry, writer_guid: history_mod.Guid, sn: SequenceNumber, payload: history_mod.PayloadRef) history_mod.CacheChange {
        return .{
            .kind = self.kind,
            .writer_guid = writer_guid,
            .sequence_number = sn,
            .source_timestamp = self.source_timestamp,
            .instance_handle = history_mod.INSTANCE_HANDLE_NIL,
            .key_hash = self.key_hash,
            .data = payload.bytes,
            .owner = payload.owner,
            .coherent_set_sn = self.coherent_set_sn,
            .group_seq_num = self.group_seq_num,
            .group_coherent_sn = self.group_coherent_sn,
            .inline_lifespan_ns = self.inline_lifespan_ns,
        };
    }

    /// Record fragment 1's source timestamp and inline QoS from `df`, which
    /// carries it.
    fn captureFirst(self: *ReassemblyEntry, df: msg.submessage.DataFragSubmessage, source_timestamp: time_mod.RtpsTimestamp) void {
        self.source_timestamp = source_timestamp;
        const iq = df.inline_qos orelse return;
        const le = df.isLittleEndian();
        if (hasKeyHash(iq)) {
            self.key_hash = keyHashFromInlineQos(iq);
            self.has_key_hash = true;
        }
        self.kind = changeKindFromInlineQos(iq);
        self.inline_lifespan_ns = lifespanFromInlineQos(iq, le);
        // Non-positive PID_COHERENT_SET values (SEQUENCENUMBER_UNKNOWN) mark
        // the end of a set, not membership: same rule as a DATA's.
        if (iq.getSequenceNumber(.coherent_set, le)) |cs| {
            if (cs >= 1) self.coherent_set_sn = cs;
        }
        self.group_seq_num = iq.getSequenceNumber(.group_seq_num, le);
        if (iq.getSequenceNumber(.group_coherent_set, le)) |gcs| {
            if (gcs >= 1) self.group_coherent_sn = gcs;
        }
    }

    /// Copy fragment bytes into the buffer and mark received. Fragment 1,
    /// the first time its bytes are taken, also gives the sample its
    /// `source_timestamp` and inline QoS (captureFirst): a repair, sent
    /// without INFO_TS, changes neither.
    /// Handles fragments_in_submessage > 1 (multiple fragments per DATA_FRAG).
    /// A fragment laid out otherwise than the sample's first is dropped: a
    /// writer whose path to the reader changed mid-sample resends it at the
    /// new path's fragment size, and its pieces don't fit this one.
    pub fn receiveFrag(self: *ReassemblyEntry, df: msg.submessage.DataFragSubmessage, source_timestamp: time_mod.RtpsTimestamp) void {
        if (df.fragment_size != self.fragment_size or df.data_size != self.data_size) return;
        // Fragment numbers start at 1 (RTPS 2.5 §8.3.7.3); a peer may
        // declare any, so 0 and those past the last are dropped, and the
        // count is bounded before any sum.
        if (df.fragment_starting_num == 0) return;
        const first = df.fragment_starting_num - 1; // 0-based
        if (first >= self.total_frags) return;
        const count = @min(df.fragments_in_submessage, self.total_frags - first);
        const payload = df.serialized_payload;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const frag_idx = first + i;
            if (self.received.isSet(frag_idx)) continue;

            const data_offset: usize = @as(usize, frag_idx) * @as(usize, self.fragment_size);
            const src_offset: usize = @as(usize, i) * @as(usize, self.fragment_size);
            const frag_len = @min(
                @as(usize, self.fragment_size),
                @as(usize, self.data_size) - data_offset,
            );
            // A submessage shorter than the fragments it claims carries
            // neither this one nor any after it: marked received, the
            // buffer's uninitialized bytes would be delivered in its place.
            if (src_offset + frag_len > payload.len) break;
            @memcpy(self.data[data_offset..][0..frag_len], payload[src_offset..][0..frag_len]);
            self.received.set(frag_idx);
            if (frag_idx == 0) self.captureFirst(df, source_timestamp);
        }
    }
};

test "a fragment count is rounded up, for any declared sizes" {
    try std.testing.expectEqual(@as(u32, 1), ReassemblyEntry.fragmentCount(1, 2));
    try std.testing.expectEqual(@as(u32, 2), ReassemblyEntry.fragmentCount(4, 2));
    try std.testing.expectEqual(@as(u32, 3), ReassemblyEntry.fragmentCount(5, 2));
    try std.testing.expectEqual(@as(u32, 0x80000000), ReassemblyEntry.fragmentCount(0xffffffff, 2));
    try std.testing.expectEqual(@as(u32, 0xffffffff), ReassemblyEntry.fragmentCount(0xffffffff, 1));
}

test "fragment numbers a peer declares are bounded: none is 0 or past the last" {
    const alloc = std.testing.allocator;
    var df = std.mem.zeroes(msg.submessage.DataFragSubmessage);
    df.data_size = 4;
    df.fragment_size = 2;
    df.fragments_in_submessage = 1;
    df.serialized_payload = &.{ 1, 2 };
    var entry = (try ReassemblyEntry.init(alloc, df, std.mem.zeroes(time_mod.RtpsTimestamp))).?;
    defer entry.deinit(alloc);
    for ([_]u32{ 0, 3, std.math.maxInt(u32) }) |num| {
        df.fragment_starting_num = num;
        df.fragments_in_submessage = std.math.maxInt(u16);
        entry.receiveFrag(df, std.mem.zeroes(time_mod.RtpsTimestamp));
        try std.testing.expectEqual(@as(usize, 0), entry.received.count());
    }
    // The last fragment, claiming more after it.
    df.fragment_starting_num = 2;
    entry.receiveFrag(df, std.mem.zeroes(time_mod.RtpsTimestamp));
    try std.testing.expectEqual(@as(usize, 1), entry.received.count());
    try std.testing.expect(entry.received.isSet(1));
}
