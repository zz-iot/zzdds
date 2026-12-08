//! RTPS Message Builder (RTPS 2.5 §9.4).
//!
//! Assembles an RTPS message as a list of `iovec` entries for zero-copy
//! scatter-gather I/O (sendmsg). The RTPS Header and each SubMessage header
//! are written into an internal stack buffer; payload slices are referenced
//! directly without copying.
//!
//! Usage:
//!
//!   var b = MessageBuilder.init(&scratch_buf, sender_guid_prefix);
//!   b.addInfoTs(RtpsTimestamp.now());
//!   b.addData(.{ ... }, payload_bytes);
//!   const iovecs = b.iovecs();
//!   // pass iovecs to sendmsg / writev

const std = @import("std");
const build_options = @import("build_options");
const Header = @import("header.zig").Header;
const sub = @import("submessage.zig");
const SubMessageHeader = sub.SubMessageHeader;
const SubMessageId = sub.SubMessageId;
const sn_module = @import("../sequence_number.zig");
const SequenceNumber = sn_module.SequenceNumber;
const EntityId = @import("../guid.zig").EntityId;
const GuidPrefix = @import("../guid.zig").GuidPrefix;
const RtpsTimestamp = @import("../../util/time.zig").RtpsTimestamp;
const RtpsDuration = @import("../../util/time.zig").RtpsDuration;

// ── iovec ─────────────────────────────────────────────────────────────────────

/// One piece of a message's gather list, as transports take it.
pub const IoVec = @import("../../transport/interface.zig").IoVec;

// ── Limits ────────────────────────────────────────────────────────────────────

/// Maximum number of iovecs per message (build-configurable: 128 hosted, 32 constrained).
pub const MAX_IOVECS: usize = build_options.rtps_max_iovecs;

/// Maximum scratch buffer size for RTPS header and submessage headers
/// (build-configurable: 6144 hosted, 1536 constrained).
pub const SCRATCH_SIZE: usize = build_options.rtps_scratch_size;

/// Diagnostic count of RTPS messages rejected due to builder scratch or iovec overflow.
pub var overflow_count: std.atomic.Value(u32) = .init(0);

// ── Writer (scratch buffer cursor) ───────────────────────────────────────────

/// Writes bytes into a caller-supplied scratch buffer.
const ScratchWriter = struct {
    buf: []u8,
    pos: usize,
    /// A submessage of length 0, extending to the end of the message, was
    /// written: none may follow it.
    ended: bool = false,
    overflowed: bool = false,

    fn init(buf: []u8) ScratchWriter {
        return .{ .buf = buf, .pos = 0 };
    }

    fn remaining(self: ScratchWriter) usize {
        return self.buf.len - self.pos;
    }

    /// Current write pointer.
    fn ptr(self: ScratchWriter) [*]u8 {
        return self.buf.ptr + self.pos;
    }

    /// Current slice from start to current position.
    fn written(self: ScratchWriter) []const u8 {
        return self.buf[0..self.pos];
    }

    /// Reserve `n` bytes and return a mutable slice into them.
    /// Marks `overflowed` if the scratch buffer cannot fit `n` bytes.
    fn reserve(self: *ScratchWriter, n: usize) ?[]u8 {
        if (self.remaining() < n) {
            self.overflowed = true;
            return null;
        }
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn writeU8(self: *ScratchWriter, v: u8) void {
        const s = self.reserve(1) orelse return;
        s[0] = v;
    }

    fn writeU16Le(self: *ScratchWriter, v: u16) void {
        const s = self.reserve(2) orelse return;
        std.mem.writeInt(u16, s[0..2], v, .little);
    }

    fn writeU32Le(self: *ScratchWriter, v: u32) void {
        const s = self.reserve(4) orelse return;
        std.mem.writeInt(u32, s[0..4], v, .little);
    }

    fn writeI32Le(self: *ScratchWriter, v: i32) void {
        self.writeU32Le(@bitCast(v));
    }

    fn writeBytes(self: *ScratchWriter, data: []const u8) void {
        const s = self.reserve(data.len) orelse return;
        @memcpy(s, data);
    }

    fn writeEntityId(self: *ScratchWriter, id: EntityId) void {
        self.writeBytes(&id.entity_key);
        self.writeU8(id.entity_kind);
    }

    fn writeSequenceNumber(self: *ScratchWriter, sn: SequenceNumber) void {
        const w = sn_module.toWire(sn);
        self.writeI32Le(w.high);
        self.writeU32Le(w.low);
    }
};

// ── Submessage header helpers ─────────────────────────────────────────────────

/// Write a submessage header with the given id, flags, and content length.
/// All submessages are written little-endian (flags bit 0 = 1).
fn writeSmHeader(w: *ScratchWriter, id: SubMessageId, flags: u8, content_len: usize) void {
    std.debug.assert(!w.ended);
    w.writeU8(@backingInt(id));
    w.writeU8(flags | sub.FLAG_ENDIANNESS); // always LE
    w.writeU16Le(@intCast(content_len));
}

// ── SequenceNumberSet encoder ─────────────────────────────────────────────────

fn writeSequenceNumberSet(w: *ScratchWriter, sns: sub.SequenceNumberSet) void {
    w.writeSequenceNumber(sns.base);
    w.writeU32Le(sns.num_bits);
    const num_words = (sns.num_bits + 31) / 32;
    for (sns.bitmap[0..num_words]) |word| w.writeU32Le(word);
}

// ── MessageBuilder ────────────────────────────────────────────────────────────

/// Builds an RTPS message as a scatter-gather iovec list.
///
/// The builder owns a slice of `scratch` (caller-supplied or stack-allocated)
/// into which it writes the RTPS header and all submessage header bytes.
/// Payload slices (from CacheChange.data) are referenced without copying.
///
/// Call pattern:
///   1. MessageBuilder.init(scratch, guid_prefix)
///   2. builder.addInfoTs / addData / addHeartbeat / addAckNack / addGap / …
///   3. builder.iovecs() → pass to sendmsg / writev
///
/// The builder does not own any memory and performs no allocations.
pub const MessageBuilder = struct {
    scratch: ScratchWriter,
    ios: [MAX_IOVECS]IoVec,
    io_count: usize,
    overflowed: bool = false,
    /// Byte offset in scratch where the RTPS header ends. Used for debug.
    _hdr_end: usize,

    /// Initialize and write the RTPS header into scratch.
    pub fn init(scratch: []u8, sender_prefix: GuidPrefix) MessageBuilder {
        var self = MessageBuilder{
            .scratch = ScratchWriter.init(scratch),
            .ios = undefined,
            .io_count = 0,
            ._hdr_end = 0,
        };
        // Write the RTPS header into scratch and add a single iovec for it.
        const hdr = Header.init(sender_prefix);
        const hdr_bytes = hdr.toBytes();
        self.scratch.writeBytes(&hdr_bytes);
        self._hdr_end = self.scratch.pos;
        // The first iovec covers everything written so far (the header).
        // As submessage headers are written into scratch, we keep a single iovec
        // for the whole scratch buffer rather than one per submessage header —
        // this saves iovec slots and avoids fragmentation.
        // Payload iovecs are added separately.
        self.ios[0] = .{ .base = scratch.ptr, .len = self.scratch.pos };
        self.io_count = 1;
        return self;
    }

    /// Update the scratch iovec to reflect any newly written bytes.
    fn syncScratchIov(self: *MessageBuilder) void {
        self.ios[0] = .{ .base = self.scratch.buf.ptr, .len = self.scratch.pos };
    }

    /// Append a payload iovec (no copy). Marks `overflowed` if MAX_IOVECS is exceeded.
    fn addPayloadIov(self: *MessageBuilder, payload: []const u8) void {
        if (self.io_count >= MAX_IOVECS) {
            self.overflowed = true;
            return;
        }
        self.ios[self.io_count] = .{ .base = payload.ptr, .len = payload.len };
        self.io_count += 1;
    }

    /// True if any scratch write or payload iovec exceeded builder capacity.
    pub fn hasOverflowed(self: *const MessageBuilder) bool {
        return self.overflowed or self.scratch.overflowed;
    }

    // ── INFO_TS ───────────────────────────────────────────────────────────────

    /// Add an INFO_TS submessage with the given timestamp.
    /// Per RTPS 2.5 §9.4.5.9 and docs/design/platform-abstraction.md, an
    /// invalid timestamp (e.g., freestanding node without an RTC) is encoded
    /// with the InvalidateFlag (`I = 0x02`) and zero timestamp bytes.
    pub fn addInfoTs(self: *MessageBuilder, ts: RtpsTimestamp) void {
        if (ts.isInvalid()) {
            self.addInfoTsInvalidate();
            return;
        }
        // content: 8 bytes (seconds u32 + fraction u32)
        writeSmHeader(&self.scratch, .info_ts, sub.FLAG_ENDIANNESS, 8);
        self.scratch.writeU32Le(ts.seconds);
        self.scratch.writeU32Le(ts.fraction);
        self.syncScratchIov();
    }

    /// Add an INFO_TS submessage that invalidates the current source timestamp.
    pub fn addInfoTsInvalidate(self: *MessageBuilder) void {
        writeSmHeader(&self.scratch, .info_ts, sub.FLAG_ENDIANNESS | sub.InfoTsFlags.invalidate_ts, 0);
        self.syncScratchIov();
    }

    // ── INFO_DST ──────────────────────────────────────────────────────────────

    /// Add an INFO_DST submessage (used for unicast directed messages).
    pub fn addInfoDst(self: *MessageBuilder, prefix: GuidPrefix) void {
        writeSmHeader(&self.scratch, .info_dst, sub.FLAG_ENDIANNESS, 12);
        self.scratch.writeBytes(&prefix.bytes);
        self.syncScratchIov();
    }

    // ── DATA ──────────────────────────────────────────────────────────────────

    /// Parameters for addData.
    pub const DataParams = struct {
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        writer_sn: SequenceNumber,
        /// Include the key hash as inline QoS (recommended for keyed topics).
        key_hash: ?[16]u8 = null,
        /// True if `payload` contains a serialized key rather than data.
        is_key: bool = false,
        /// If true, set neither DataFlag nor KeyFlag (DataFlag=0, KeyFlag=0).
        /// Used for end-of-coherent-set markers per RTPS §9.6.4.2 Table 9.22 (Example 3).
        /// The receiver sees a DATA with no serialized payload and no inline QoS, which
        /// it interprets as end-of-coherent-set without consuming application queue space.
        no_payload: bool = false,
        /// PID_STATUS_INFO inline QoS (RTPS §9.6.3.6).
        /// 0x00000001 = NOT_ALIVE_DISPOSED, 0x00000002 = NOT_ALIVE_UNREGISTERED.
        /// null = omit (normal alive DATA).
        status_info: ?u32 = null,
        /// PID_COHERENT_SET inline QoS (RTPS 2.5 §8.7.6): the writer SN of the
        /// first sample in this coherent set.  null = not part of a coherent set.
        coherent_set_sn: ?SequenceNumber = null,
        /// PID_GROUP_SEQ_NUM: per-publisher monotonically-increasing group counter.
        /// null = omit (non-GROUP coherent, or no coherent set).
        group_seq_num: ?SequenceNumber = null,
        /// PID_GROUP_COHERENT_SET: the group sequence number of the first sample
        /// in this group coherent set, which identifies the set.  null = omit.
        group_coherent_sn: ?SequenceNumber = null,
        /// PID_WRITER_GROUP_INFO: digest of the writers in the publisher
        /// (RTPS 2.5 §9.3.2.5).  null = omit.
        writer_group_info: ?[4]u8 = null,
        /// PID_LIFESPAN inline QoS (RTPS §9.6.3.4): this sample's expiration duration,
        /// relative to its source timestamp. Sent per-sample (not just via SEDP writer
        /// announcement) since some readers only apply LIFESPAN-based expiry to samples
        /// that carry it inline, ignoring the writer's discovered offered QoS for this
        /// purpose. null = omit (writer has no lifespan configured).
        lifespan: ?RtpsDuration = null,
        /// PID_ZZDDS_PAYLOAD_REF: the payload by reference into the writer's
        /// shared-memory segment. With it the DATA carries no serialized
        /// payload, and sets neither DataFlag nor KeyFlag.
        payload_ref: ?sub.PayloadRefParam = null,
        /// More inline QoS parameters, already encoded little-endian, each
        /// padded to four bytes, without PID_SENTINEL: written after the
        /// ones above.
        inline_qos_params: []const u8 = &.{},
    };

    /// Add a DATA submessage. `payload` is the full SerializedPayload
    /// (4-byte encap header + CDR bytes). Payload is referenced, not copied.
    pub fn addData(
        self: *MessageBuilder,
        params: DataParams,
        payload: []const u8,
    ) void {
        std.debug.assert(params.payload_ref == null or payload.len == 0);
        const has_iqos = params.key_hash != null or params.status_info != null or
            params.coherent_set_sn != null or params.group_seq_num != null or
            params.group_coherent_sn != null or params.writer_group_info != null or
            params.lifespan != null or params.inline_qos_params.len != 0 or
            params.payload_ref != null;
        // D and K are mutually exclusive (RTPS §9.4.5.3): set D for data, K for key-only.
        // no_payload leaves both clear (end-of-coherent-set marker, RTPS §9.6.4.2).
        var flags: u8 = sub.FLAG_ENDIANNESS;
        if (!params.no_payload and params.payload_ref == null) {
            flags |= if (params.is_key) sub.DataFlags.key_flag else sub.DataFlags.data_present;
        }
        if (has_iqos) flags |= sub.DataFlags.inline_qos;

        // Calculate content length (everything except the payload).
        // Fixed fields: extraFlags(2) + octetsToInlineQos(2) + readerEntityId(4)
        //             + writerEntityId(4) + writerSN(8) = 20 bytes.
        var fixed_len: usize = 20;
        // Inline QoS parameters (each: 2-byte PID + 2-byte length + value):
        //   PID_KEY_HASH:            4 hdr + 16 value = 20 bytes
        //   PID_STATUS_INFO:         4 hdr + 4 value  = 8 bytes
        //   PID_GROUP_SEQ_NUM:       4 hdr + 8 value  = 12 bytes
        //   PID_COHERENT_SET:        4 hdr + 8 value  = 12 bytes
        //   PID_GROUP_COHERENT_SET:  4 hdr + 8 value  = 12 bytes
        //   PID_WRITER_GROUP_INFO:   4 hdr + 4 value  = 8 bytes
        //   PID_LIFESPAN:            4 hdr + 8 value  = 12 bytes
        //   PID_SENTINEL:            4 bytes
        if (params.key_hash != null) fixed_len += 20;
        if (params.status_info != null) fixed_len += 8;
        if (params.group_seq_num != null) fixed_len += 12; // PID_GROUP_SEQ_NUM
        if (params.coherent_set_sn != null) fixed_len += 12; // PID_COHERENT_SET
        if (params.group_coherent_sn != null) fixed_len += 12; // PID_GROUP_COHERENT_SET
        if (params.writer_group_info != null) fixed_len += 8; // PID_WRITER_GROUP_INFO
        if (params.lifespan != null) fixed_len += 12; // PID_LIFESPAN
        if (params.payload_ref != null) fixed_len += 4 + sub.PayloadRefParam.wire_len;
        std.debug.assert(params.inline_qos_params.len % 4 == 0);
        fixed_len += params.inline_qos_params.len;
        if (has_iqos) fixed_len += 4; // PID_SENTINEL

        const total_content = fixed_len + payload.len;
        // Past 16 bits (a whole sample over TCP), length 0: the DATA extends to
        // the end of the message, so it must be its last submessage (§9.4.2).
        const too_long = total_content > std.math.maxInt(u16);
        writeSmHeader(&self.scratch, .data, flags, if (too_long) 0 else total_content);
        if (too_long) self.scratch.ended = true;

        // extraFlags = 0; octetsToInlineQos = 16 (reader 4 + writer 4 + SN 8)
        self.scratch.writeU16Le(0); // extraFlags
        self.scratch.writeU16Le(16); // octetsToInlineQos
        self.scratch.writeEntityId(params.reader_entity_id);
        self.scratch.writeEntityId(params.writer_entity_id);
        self.scratch.writeSequenceNumber(params.writer_sn);

        if (params.key_hash) |kh| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.key_hash));
            self.scratch.writeU16Le(16);
            self.scratch.writeBytes(&kh);
        }
        if (params.status_info) |si| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.status_info));
            self.scratch.writeU16Le(4);
            // StatusInfo_t is {unused,unused,unused,status} (RTPS §9.4.5.11).
            // The status byte is always at offset 3 — write as an octet array.
            self.scratch.writeU8(0);
            self.scratch.writeU8(0);
            self.scratch.writeU8(0);
            self.scratch.writeU8(@truncate(si));
        }
        if (params.group_seq_num) |gsn| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.group_seq_num));
            self.scratch.writeU16Le(8);
            self.scratch.writeSequenceNumber(gsn);
        }
        if (params.coherent_set_sn) |csn| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.coherent_set));
            self.scratch.writeU16Le(8);
            self.scratch.writeSequenceNumber(csn);
        }
        if (params.group_coherent_sn) |gcs| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.group_coherent_set));
            self.scratch.writeU16Le(8);
            self.scratch.writeSequenceNumber(gcs);
        }
        if (params.writer_group_info) |wgi| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.writer_group_info));
            self.scratch.writeU16Le(4);
            self.scratch.writeBytes(&wgi);
        }
        if (params.lifespan) |ls| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.lifespan));
            self.scratch.writeU16Le(8);
            self.scratch.writeI32Le(ls.seconds);
            self.scratch.writeU32Le(ls.fraction);
        }
        if (params.payload_ref) |r| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.zzdds_payload_ref));
            self.scratch.writeU16Le(sub.PayloadRefParam.wire_len);
            self.scratch.writeBytes(&r.encode());
        }
        self.scratch.writeBytes(params.inline_qos_params);
        if (has_iqos) {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.sentinel));
            self.scratch.writeU16Le(0);
        }

        self.syncScratchIov();

        // Add payload as a separate iovec (zero-copy).
        if (payload.len > 0) self.addPayloadIov(payload);
    }

    // ── HEARTBEAT ─────────────────────────────────────────────────────────────

    /// Add a HEARTBEAT submessage. `liveliness` sets the RTPS §8.3.7.5
    /// LIVELINESS flag — used for the unsolicited Heartbeat that asserts a
    /// MANUAL_BY_TOPIC writer's liveliness (RTPS §8.7.2.2.3) without a real
    /// data write; ordinary heartbeats pass `false`.
    pub fn addHeartbeat(
        self: *MessageBuilder,
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        first_sn: SequenceNumber,
        last_sn: SequenceNumber,
        count: i32,
        final: bool,
        liveliness: bool,
    ) void {
        var flags: u8 = sub.FLAG_ENDIANNESS;
        if (final) flags |= sub.HeartbeatFlags.final;
        if (liveliness) flags |= sub.HeartbeatFlags.liveliness;
        // content: reader(4) + writer(4) + firstSN(8) + lastSN(8) + count(4) = 28
        writeSmHeader(&self.scratch, .heartbeat, flags, 28);
        self.scratch.writeEntityId(reader_entity_id);
        self.scratch.writeEntityId(writer_entity_id);
        self.scratch.writeSequenceNumber(first_sn);
        self.scratch.writeSequenceNumber(last_sn);
        self.scratch.writeI32Le(count);
        self.syncScratchIov();
    }

    // ── ACKNACK ───────────────────────────────────────────────────────────────

    /// Add an ACKNACK submessage.
    pub fn addAckNack(
        self: *MessageBuilder,
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        sns: sub.SequenceNumberSet,
        count: i32,
        final: bool,
    ) void {
        var flags: u8 = sub.FLAG_ENDIANNESS;
        if (final) flags |= sub.AckNackFlags.final;
        // content: reader(4) + writer(4) + SNS(variable) + count(4)
        const sns_size = sns.wireSize();
        const content_len = 4 + 4 + sns_size + 4;
        writeSmHeader(&self.scratch, .acknack, flags, content_len);
        self.scratch.writeEntityId(reader_entity_id);
        self.scratch.writeEntityId(writer_entity_id);
        writeSequenceNumberSet(&self.scratch, sns);
        self.scratch.writeI32Le(count);
        self.syncScratchIov();
    }

    // ── GAP ───────────────────────────────────────────────────────────────────

    /// Add a GAP submessage.
    pub fn addGap(
        self: *MessageBuilder,
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        gap_start: SequenceNumber,
        gap_list: sub.SequenceNumberSet,
    ) void {
        // content: reader(4) + writer(4) + gapStart(8) + gapList(variable)
        const content_len = 4 + 4 + 8 + gap_list.wireSize();
        writeSmHeader(&self.scratch, .gap, sub.FLAG_ENDIANNESS, content_len);
        self.scratch.writeEntityId(reader_entity_id);
        self.scratch.writeEntityId(writer_entity_id);
        self.scratch.writeSequenceNumber(gap_start);
        writeSequenceNumberSet(&self.scratch, gap_list);
        self.syncScratchIov();
    }

    // ── DATA_FRAG ─────────────────────────────────────────────────────────────

    /// Parameters for addDataFrag.
    pub const DataFragParams = struct {
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        writer_sn: SequenceNumber,
        fragment_starting_num: sub.FragmentNumber,
        fragments_in_submessage: u16,
        fragment_size: u16,
        data_size: u32,
        is_key: bool = false,
        /// Same inline QoS parameters as addData (RTPS §9.6.3) — see DataParams for
        /// per-field docs. Only meaningful on the first fragment of a change; callers
        /// typically pass these only when fragment_starting_num == 1.
        key_hash: ?[16]u8 = null,
        status_info: ?u32 = null,
        coherent_set_sn: ?SequenceNumber = null,
        group_seq_num: ?SequenceNumber = null,
        group_coherent_sn: ?SequenceNumber = null,
        writer_group_info: ?[4]u8 = null,
        lifespan: ?RtpsDuration = null,
    };

    /// Add a DATA_FRAG submessage with a fragment payload slice.
    pub fn addDataFrag(
        self: *MessageBuilder,
        params: DataFragParams,
        payload: []const u8,
    ) void {
        const has_iqos = params.key_hash != null or params.status_info != null or
            params.coherent_set_sn != null or params.group_seq_num != null or
            params.group_coherent_sn != null or params.writer_group_info != null or
            params.lifespan != null;

        var flags: u8 = sub.FLAG_ENDIANNESS;
        if (params.is_key) flags |= sub.DataFragFlags.key_flag;
        if (has_iqos) flags |= sub.DataFragFlags.inline_qos;

        // Fixed fields: extraFlags(2) + qos_offset(2) + reader(4) + writer(4) +
        //               SN(8) + fragStart(4) + fragCount(2) + fragSize(2) + dataSize(4)
        //             = 32 bytes
        // Inline QoS parameters (each: 2-byte PID + 2-byte length + value) — see
        // addData for the byte-size breakdown of each PID.
        var fixed_len: usize = 32;
        if (params.key_hash != null) fixed_len += 20;
        if (params.status_info != null) fixed_len += 8;
        if (params.group_seq_num != null) fixed_len += 12;
        if (params.coherent_set_sn != null) fixed_len += 12;
        if (params.group_coherent_sn != null) fixed_len += 12;
        if (params.writer_group_info != null) fixed_len += 8;
        if (params.lifespan != null) fixed_len += 12;
        if (has_iqos) fixed_len += 4; // PID_SENTINEL

        writeSmHeader(&self.scratch, .data_frag, flags, fixed_len + payload.len);

        self.scratch.writeU16Le(0); // extraFlags
        self.scratch.writeU16Le(28); // octetsToInlineQos (from after these two u16s)
        self.scratch.writeEntityId(params.reader_entity_id);
        self.scratch.writeEntityId(params.writer_entity_id);
        self.scratch.writeSequenceNumber(params.writer_sn);
        self.scratch.writeU32Le(params.fragment_starting_num);
        self.scratch.writeU16Le(params.fragments_in_submessage);
        self.scratch.writeU16Le(params.fragment_size);
        self.scratch.writeU32Le(params.data_size);

        if (params.key_hash) |kh| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.key_hash));
            self.scratch.writeU16Le(16);
            self.scratch.writeBytes(&kh);
        }
        if (params.status_info) |si| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.status_info));
            self.scratch.writeU16Le(4);
            self.scratch.writeU8(0);
            self.scratch.writeU8(0);
            self.scratch.writeU8(0);
            self.scratch.writeU8(@truncate(si));
        }
        if (params.group_seq_num) |gsn| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.group_seq_num));
            self.scratch.writeU16Le(8);
            self.scratch.writeSequenceNumber(gsn);
        }
        if (params.coherent_set_sn) |csn| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.coherent_set));
            self.scratch.writeU16Le(8);
            self.scratch.writeSequenceNumber(csn);
        }
        if (params.group_coherent_sn) |gcs| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.group_coherent_set));
            self.scratch.writeU16Le(8);
            self.scratch.writeSequenceNumber(gcs);
        }
        if (params.writer_group_info) |wgi| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.writer_group_info));
            self.scratch.writeU16Le(4);
            self.scratch.writeBytes(&wgi);
        }
        if (params.lifespan) |ls| {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.lifespan));
            self.scratch.writeU16Le(8);
            self.scratch.writeI32Le(ls.seconds);
            self.scratch.writeU32Le(ls.fraction);
        }
        if (has_iqos) {
            self.scratch.writeU16Le(@backingInt(sub.ParameterId.sentinel));
            self.scratch.writeU16Le(0);
        }

        self.syncScratchIov();

        if (payload.len > 0) self.addPayloadIov(payload);
    }

    // ── HEARTBEAT_FRAG ────────────────────────────────────────────────────────

    /// Add a HEARTBEAT_FRAG submessage (§9.4.5.5).
    /// Announces that all fragments 1..last_fragment_num for writer_sn are available.
    pub fn addHeartbeatFrag(
        self: *MessageBuilder,
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        writer_sn: SequenceNumber,
        last_fragment_num: sub.FragmentNumber,
        count: i32,
    ) void {
        // body: readerId(4) + writerId(4) + writerSN(8) + lastFragNum(4) + count(4) = 24 bytes
        writeSmHeader(&self.scratch, .heartbeat_frag, sub.FLAG_ENDIANNESS, 24);
        self.scratch.writeEntityId(reader_entity_id);
        self.scratch.writeEntityId(writer_entity_id);
        self.scratch.writeSequenceNumber(writer_sn);
        self.scratch.writeU32Le(last_fragment_num);
        self.scratch.writeI32Le(count);
        self.syncScratchIov();
    }

    // ── NACK_FRAG ─────────────────────────────────────────────────────────────

    /// Add a NACK_FRAG submessage (§9.4.5.11).
    /// Requests retransmission of specific fragments for writer_sn.
    pub fn addNackFrag(
        self: *MessageBuilder,
        reader_entity_id: EntityId,
        writer_entity_id: EntityId,
        writer_sn: SequenceNumber,
        frag_set: sub.FragmentNumberSet,
        count: i32,
    ) void {
        const num_words: u32 = (frag_set.num_bits + 31) / 32;
        // body: readerId(4) + writerId(4) + writerSN(8) + base(4) + num_bits(4)
        //       + bitmap(num_words*4) + count(4)
        const body_len: usize = 4 + 4 + 8 + 4 + 4 + @as(usize, num_words) * 4 + 4;
        writeSmHeader(&self.scratch, .nack_frag, sub.FLAG_ENDIANNESS, body_len);
        self.scratch.writeEntityId(reader_entity_id);
        self.scratch.writeEntityId(writer_entity_id);
        self.scratch.writeSequenceNumber(writer_sn);
        self.scratch.writeU32Le(frag_set.base);
        self.scratch.writeU32Le(frag_set.num_bits);
        for (frag_set.bitmap[0..num_words]) |word| self.scratch.writeU32Le(word);
        self.scratch.writeI32Le(count);
        self.syncScratchIov();
    }

    // ── Result ────────────────────────────────────────────────────────────────

    /// Return the assembled iovec list. The first element covers the scratch
    /// buffer (RTPS header + all submessage headers). Subsequent elements are
    /// payload slices.
    pub fn iovecs(self: *const MessageBuilder) []const IoVec {
        return self.ios[0..self.io_count];
    }

    /// Return the assembled iovec list, or `error.MessageTooLarge` if any
    /// scratch write or payload iovec overflowed builder capacity.
    pub fn checkedIovecs(self: *const MessageBuilder) error{MessageTooLarge}![]const IoVec {
        if (self.hasOverflowed()) {
            _ = overflow_count.fetchAdd(1, .monotonic);
            return error.MessageTooLarge;
        }
        return self.ios[0..self.io_count];
    }

    /// Total byte count across all iovecs.
    pub fn totalLen(self: *const MessageBuilder) usize {
        var total: usize = 0;
        for (self.ios[0..self.io_count]) |iov| total += iov.len;
        return total;
    }
};

// ── Tests ─────────────────────────────────────────────────────────────────────

test "MessageBuilder init produces valid RTPS header iovec" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    const prefix = GuidPrefix{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } };
    var b = MessageBuilder.init(&scratch, prefix);

    const ios = b.iovecs();
    try std.testing.expectEqual(@as(usize, 1), ios.len);
    try std.testing.expectEqual(@as(usize, 20), ios[0].len);
    // Check "RTPS" magic in the scratch
    try std.testing.expectEqual('R', scratch[0]);
    try std.testing.expectEqual('T', scratch[1]);
    try std.testing.expectEqual('P', scratch[2]);
    try std.testing.expectEqual('S', scratch[3]);
}

test "MessageBuilder.addInfoTs produces correct wire bytes" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    const prefix = GuidPrefix{ .bytes = @splat(0) };
    var b = MessageBuilder.init(&scratch, prefix);
    b.addInfoTs(.{ .seconds = 1700000000, .fraction = 500000000 });

    const ios = b.iovecs();
    // Should still be 1 iovec (info_ts goes into scratch, no payload).
    try std.testing.expectEqual(@as(usize, 1), ios.len);

    // After the 20-byte header: submessage header (4) + content (8) = 12 bytes
    const sm_start = 20;
    try std.testing.expectEqual(@as(u8, 0x09), scratch[sm_start]); // INFO_TS id
    try std.testing.expectEqual(@as(u8, 0x01), scratch[sm_start + 1]); // LE flag
    const content_len = std.mem.readInt(u16, scratch[sm_start + 2 ..][0..2], .little);
    try std.testing.expectEqual(@as(u16, 8), content_len);

    const secs = std.mem.readInt(u32, scratch[sm_start + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 1700000000), secs);
}

test "MessageBuilder.addData produces two iovecs" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    const prefix = GuidPrefix{ .bytes = @splat(0) };
    var b = MessageBuilder.init(&scratch, prefix);

    const payload = [_]u8{ 0x00, 0x07, 0x00, 0x00, 0xAA, 0xBB }; // encap + 2 bytes
    b.addData(.{
        .reader_entity_id = EntityId{ .entity_key = .{ 0, 0, 0 }, .entity_kind = 0 },
        .writer_entity_id = EntityId{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 2 },
        .writer_sn = 1,
    }, &payload);

    const ios = b.iovecs();
    try std.testing.expectEqual(@as(usize, 2), ios.len);
    // Second iovec is the payload.
    try std.testing.expectEqual(@as(usize, payload.len), ios[1].len);
    try std.testing.expectEqual(@as([*]const u8, @ptrCast(&payload[0])), ios[1].base);
}

test "MessageBuilder.addData: GROUP coherent-set inline QoS uses the RTPS 2.5 parameter ids" {
    // Pinned to the wire, not to ParameterId: a round trip through the parser
    // passes with any value, and these once drifted from RTPS 2.5 Table 9.20
    // (PID_GROUP_COHERENT_SET 0x0063, PID_GROUP_SEQ_NUM 0x0064,
    // PID_WRITER_GROUP_INFO 0x0065) unnoticed.
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    b.addData(.{
        .reader_entity_id = EntityId{ .entity_key = .{ 0, 0, 0 }, .entity_kind = 0 },
        .writer_entity_id = EntityId{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 2 },
        .writer_sn = 9,
        .no_payload = true,
        .group_seq_num = 14,
        .group_coherent_sn = 11,
        .writer_group_info = .{ 0xA1, 0xB2, 0xC3, 0xD4 },
    }, &.{});

    // DATA header (4) + extraFlags/octetsToInlineQos (4) + entity ids (8) + SN (8).
    const iqos = 20 + 24;
    try std.testing.expectEqual(@as(u8, 0x15), scratch[20]);
    try std.testing.expectEqual(@as(u8, 0x03), scratch[21]); // E|Q, no payload
    const expected = [_]u8{
        0x64, 0x00, 0x08, 0x00, 0, 0, 0, 0, 14, 0, 0, 0, // PID_GROUP_SEQ_NUM
        0x63, 0x00, 0x08, 0x00, 0, 0, 0, 0, 11, 0, 0, 0, // PID_GROUP_COHERENT_SET
        0x65, 0x00, 0x04, 0x00, 0xA1, 0xB2, 0xC3, 0xD4, // PID_WRITER_GROUP_INFO
        0x01, 0x00, 0x00, 0x00, // PID_SENTINEL
    };
    try std.testing.expectEqualSlices(u8, &expected, scratch[iqos..][0..expected.len]);
}

test "MessageBuilder.addHeartbeat is single iovec" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    const prefix = GuidPrefix{ .bytes = @splat(0) };
    var b = MessageBuilder.init(&scratch, prefix);
    const eid = @import("../guid.zig").EntityIds;

    b.addHeartbeat(
        eid.unknown,
        eid.unknown,
        1,
        100,
        1,
        false,
        false,
    );

    const ios = b.iovecs();
    try std.testing.expectEqual(@as(usize, 1), ios.len);
    // HEARTBEAT id at byte 20
    try std.testing.expectEqual(@as(u8, 0x07), scratch[20]);
    const content_len = std.mem.readInt(u16, scratch[22..24], .little);
    try std.testing.expectEqual(@as(u16, 28), content_len);
}

test "MessageBuilder.totalLen" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    const prefix = GuidPrefix{ .bytes = @splat(0) };
    var b = MessageBuilder.init(&scratch, prefix);
    const payload = [_]u8{ 0xDE, 0xAD };
    const eid = @import("../guid.zig").EntityIds;
    b.addData(.{
        .reader_entity_id = eid.unknown,
        .writer_entity_id = eid.unknown,
        .writer_sn = 1,
    }, &payload);

    // RTPS header (20) + DATA smh (4) + fixed (20) + payload (2) = 46
    try std.testing.expectEqual(@as(usize, 46), b.totalLen());
}

// ── Builder/parser round-trip tests ──────────────────────────────────────────
//
// Build a message with MessageBuilder, flatten iovecs into a contiguous buffer,
// then parse with MessageIterator and verify the recovered fields.

const parser = @import("parser.zig");

fn flatten(iovs: []const IoVec, buf: []u8) []const u8 {
    var off: usize = 0;
    for (iovs) |iov| {
        @memcpy(buf[off..][0..iov.len], iov.base[0..iov.len]);
        off += iov.len;
    }
    return buf[0..off];
}

test "builder/parser round-trip: ACKNACK" {
    const eid = @import("../guid.zig").EntityIds;
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0xAA) });
    const sns = sub.SequenceNumberSet{ .base = 5, .num_bits = 3, .bitmap = .{0xE000_0000} ++ @as([7]u32, @splat(0)) };
    b.addAckNack(eid.unknown, eid.unknown, sns, 42, true);

    var flat: [SCRATCH_SIZE]u8 = undefined;
    const msg = flatten(b.iovecs(), &flat);

    var params: [32]sub.InlineQosParam = undefined;
    var it = try parser.MessageIterator.init(msg);
    const sm = (try it.next(&params)).?;
    switch (sm) {
        .acknack => |an| {
            try std.testing.expectEqual(@as(SequenceNumber, 5), an.reader_sn_state.base);
            try std.testing.expectEqual(@as(u32, 3), an.reader_sn_state.num_bits);
            try std.testing.expectEqual(@as(i32, 42), an.count);
            try std.testing.expect(an.isFinal());
        },
        else => return error.WrongSubmessageType,
    }
}

test "builder/parser round-trip: GAP" {
    const eid = @import("../guid.zig").EntityIds;
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    const gap_list = sub.SequenceNumberSet{ .base = 10, .num_bits = 0, .bitmap = @splat(0) };
    b.addGap(eid.unknown, eid.unknown, 7, gap_list);

    var flat: [SCRATCH_SIZE]u8 = undefined;
    const msg = flatten(b.iovecs(), &flat);

    var params: [32]sub.InlineQosParam = undefined;
    var it = try parser.MessageIterator.init(msg);
    const sm = (try it.next(&params)).?;
    switch (sm) {
        .gap => |g| {
            try std.testing.expectEqual(@as(SequenceNumber, 7), g.gap_start);
            try std.testing.expectEqual(@as(SequenceNumber, 10), g.gap_list.base);
        },
        else => return error.WrongSubmessageType,
    }
}

test "builder/parser round-trip: DATA (no inline QoS)" {
    const eid = @import("../guid.zig").EntityIds;
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    const payload = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0xCA, 0xFE }; // CDR LE encap + 2 bytes
    b.addData(.{
        .reader_entity_id = eid.unknown,
        .writer_entity_id = EntityId{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 3 },
        .writer_sn = 99,
    }, &payload);

    var flat: [256]u8 = undefined;
    const msg = flatten(b.iovecs(), &flat);

    var params: [32]sub.InlineQosParam = undefined;
    var it = try parser.MessageIterator.init(msg);
    const sm = (try it.next(&params)).?;
    switch (sm) {
        .data => |d| {
            try std.testing.expectEqual(@as(SequenceNumber, 99), d.writer_sn);
            try std.testing.expectEqual(@as(usize, payload.len), d.serialized_payload.len);
        },
        else => return error.WrongSubmessageType,
    }
}

test "builder/parser round-trip: a DATA past 64 KiB has length 0 and ends the message" {
    const eid = @import("../guid.zig").EntityIds;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 70_000);
    defer alloc.free(payload);
    for (payload, 0..) |*p, i| p.* = @truncate(i *% 7);
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    b.addInfoTs(.{ .seconds = 1, .fraction = 0 });
    b.addData(.{
        .reader_entity_id = eid.unknown,
        .writer_entity_id = EntityId{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 3 },
        .writer_sn = 7,
        .key_hash = @splat(0x11),
    }, payload);
    try std.testing.expect(b.scratch.ended);

    const flat = try alloc.alloc(u8, b.totalLen());
    defer alloc.free(flat);
    const msg = flatten(b.iovecs(), flat);
    // INFO_TS (header + 8), then the DATA's header: its length is 0.
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, msg[20 + 12 + 2 ..][0..2], .little));

    var params: [32]sub.InlineQosParam = undefined;
    var it = try parser.MessageIterator.init(msg);
    try std.testing.expect((try it.next(&params)).? == .info_ts);
    switch ((try it.next(&params)).?) {
        .data => |d| {
            try std.testing.expectEqual(@as(SequenceNumber, 7), d.writer_sn);
            try std.testing.expectEqualSlices(u8, payload, d.serialized_payload);
        },
        else => return error.WrongSubmessageType,
    }
    try std.testing.expect((try it.next(&params)) == null);
}

test "builder/parser round-trip: an empty INFO_TS or PAD is just that, not the rest of the message" {
    const eid = @import("../guid.zig").EntityIds;
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    b.addInfoTsInvalidate();
    const payload = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0xCA, 0xFE };
    b.addData(.{
        .reader_entity_id = eid.unknown,
        .writer_entity_id = EntityId{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 3 },
        .writer_sn = 5,
    }, &payload);
    var flat: [256]u8 = undefined;
    const built = flatten(b.iovecs(), &flat);
    // The same, with an empty PAD after the header.
    var padded: [256 + 4]u8 = undefined;
    @memcpy(padded[0..20], built[0..20]);
    padded[20..24].* = .{ @backingInt(sub.SubMessageId.pad), sub.FLAG_ENDIANNESS, 0, 0 };
    @memcpy(padded[24..][0 .. built.len - 20], built[20..]);

    var params: [32]sub.InlineQosParam = undefined;
    for ([_][]const u8{ built, padded[0 .. built.len + 4] }) |msg| {
        var it = try parser.MessageIterator.init(msg);
        switch ((try it.next(&params)) orelse return error.MissingSubmessage) {
            .info_ts => |ts| try std.testing.expectEqual(@as(?RtpsTimestamp, null), ts.timestamp),
            else => return error.WrongSubmessageType,
        }
        switch ((try it.next(&params)) orelse return error.MissingSubmessage) {
            .data => |d| {
                try std.testing.expectEqual(@as(SequenceNumber, 5), d.writer_sn);
                try std.testing.expectEqualSlices(u8, &payload, d.serialized_payload);
            },
            else => return error.WrongSubmessageType,
        }
        try std.testing.expect((try it.next(&params)) == null);
    }
}

test "builder/parser round-trip: INFO_DST" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    const dst_prefix = GuidPrefix{ .bytes = .{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC } };
    b.addInfoDst(dst_prefix);

    var flat: [SCRATCH_SIZE]u8 = undefined;
    const msg = flatten(b.iovecs(), &flat);

    var params: [32]sub.InlineQosParam = undefined;
    var it = try parser.MessageIterator.init(msg);
    const sm = (try it.next(&params)).?;
    switch (sm) {
        .info_dst => |d| try std.testing.expect(d.guid_prefix.eql(dst_prefix)),
        else => return error.WrongSubmessageType,
    }
}

test "MessageBuilder.addInfoTsInvalidate: INFO_TS with INVALIDATE flag" {
    var scratch: [SCRATCH_SIZE]u8 = undefined;
    var b = MessageBuilder.init(&scratch, GuidPrefix{ .bytes = @splat(0) });
    b.addInfoTsInvalidate();

    const ios = b.iovecs();
    try std.testing.expectEqual(@as(usize, 1), ios.len);
    // INFO_TS id=0x09; flag bit 1 (INVALIDATE) set; content = 0 bytes
    try std.testing.expectEqual(@as(u8, 0x09), scratch[20]);
    try std.testing.expectEqual(@as(u8, 0x03), scratch[21]); // LE | INVALIDATE
    const content_len = std.mem.readInt(u16, scratch[22..24], .little);
    try std.testing.expectEqual(@as(u16, 0), content_len);
}
