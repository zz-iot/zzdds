//! Protocol packaging interface.
//!
//! Sits between the DCPS layer and the wire protocol, providing the same
//! uniform API regardless of whether the underlying packaging is:
//!   - RTPS 2.5 (the default, via StatefulWriter/StatefulReader)
//!   - Zero-copy SHMEM fast path (no RTPS framing)
//!   - Future: QUIC, MQTT, custom hardware channel
//!
//! Data flow:
//!   DCPS DataWriter → ProtocolWriter.write(CDR bytes) → wire
//!   wire → ProtocolReader callback → DCPS DataReader
//!
//! Discovery (SPDP/SEDP) bypasses this interface and uses the RTPS state
//! machines directly. ProtocolWriter/ProtocolReader are for application data.

const std = @import("std");

const iface = @import("../transport/interface.zig");
const guid_mod = @import("../rtps/guid.zig");
const history_mod = @import("../rtps/history.zig");
const unmatched_mod = @import("../rtps/unmatched_cache.zig");
pub const KeyHashers = @import("../rtps/reassembly.zig").KeyHashers;
const submsg_mod = @import("../rtps/message/submessage.zig");
pub const waiter = @import("waiter.zig");
pub const ack_wait = @import("ack_wait.zig");
pub const history_wait = @import("history_wait.zig");
pub const write_admission = @import("write_admission.zig");
pub const WriteLimits = write_admission.WriteLimits;
pub const WriteAdmission = write_admission.WriteAdmission;

pub const Guid = guid_mod.Guid;
pub const GuidPrefix = guid_mod.GuidPrefix;
pub const EntityId = guid_mod.EntityId;
pub const groupDigest = guid_mod.groupDigest;
pub const ChangeKind = history_mod.ChangeKind;
pub const InstanceHandle = history_mod.InstanceHandle;
pub const RtpsTimestamp = history_mod.RtpsTimestamp;
pub const SequenceNumber = history_mod.SequenceNumber;
pub const CacheChange = history_mod.CacheChange;
pub const Payload = history_mod.Payload;
pub const PayloadLoan = history_mod.PayloadLoan;
pub const PayloadRef = history_mod.PayloadRef;
pub const payload_loan_alignment = history_mod.payload_loan_alignment;
pub const CoherentFlushMode = history_mod.CoherentFlushMode;
pub const GroupCoherentSet = history_mod.GroupCoherentSet;
pub const Locator = iface.Locator;
pub const SequenceNumberSet = submsg_mod.SequenceNumberSet;
pub const FragmentNumberSet = submsg_mod.FragmentNumberSet;
pub const DataFragSubmessage = submsg_mod.DataFragSubmessage;

// ── Combined EOC types ────────────────────────────────────────────────────────

/// One entry for a publisher-level combined end-marker send.
/// Collected per (reader proxy, locator) by take_eoc_proxy_infos() before the
/// publisher sends all writers' end markers in a single UDP datagram per group.
pub const EOCProxyInfo = struct {
    locator: Locator,
    reader_guid: Guid,
    /// Which match of `reader_guid` the writer took this for: a reader
    /// matched again before the flush is not held for it.
    reader_match_id: u64 = 0,
    writer_guid: Guid,
    eoc_sn: SequenceNumber,
    /// GROUP scope: the End Coherent Set marker's group coherent set.
    group: ?GroupCoherentSet = null,
    /// See MatchedReaderInfo.needs_pid_coherent_set_marker.
    needs_pid_coherent_set_marker: bool = false,
    /// Set by send_combined_eoc_data: the send to `locator` would block, so
    /// the marker was not sent there.
    blocked: bool = false,
};

// ── Matched endpoint information ──────────────────────────────────────────────

/// Reliability class for a matched endpoint.  Mirrors the DDS QoS value but
/// kept here to avoid a circular dependency on qos.zig.
pub const ReliabilityKind = enum(u8) { best_effort = 0, reliable = 1 };

/// A remote endpoint's discovery generation, carried by a match decision so
/// the decision is committed only while it is current: an older match
/// cannot restore an endpoint a newer loss removed, nor overwrite a newer
/// refresh (docs/design/concurrency/architecture.md#remote-endpoint-match-and-loss).
pub const MatchCurrency = struct {
    ctx: *anyopaque,
    generation: u64,
    /// The local endpoint's generation, when it has one: the decision is
    /// committed only while that is current too, so a match a newer local
    /// QoS or partition change removed is not restored.
    local: ?struct { guid: Guid, generation: u64 } = null,
    /// Whether `generation` is still `guid`'s current one. Called under the
    /// protocol endpoint's lock, so takes only leaf locks.
    is_current: *const fn (ctx: *anyopaque, guid: Guid, generation: u64) bool,

    pub fn check(self: MatchCurrency, guid: Guid) bool {
        if (!self.is_current(self.ctx, guid, self.generation)) return false;
        const l = self.local orelse return true;
        return self.is_current(self.ctx, l.guid, l.generation);
    }
};

/// What SEDP tells the protocol layer about a newly-matched remote reader.
pub const MatchedReaderInfo = struct {
    guid: Guid,
    /// The reader's DCPS handle, which the local participant gave it
    /// (`DDS.InstanceHandle_t`; 0 is HANDLE_NIL). Never sent.
    handle: i32 = 0,
    unicast_locators: []const Locator,
    multicast_locators: []const Locator,
    expects_inline_qos: bool,
    reliability: ReliabilityKind,
    /// Requested DURABILITY of the remote reader: 0=volatile, 1=transient_local,
    /// 2=transient, 3=persistent. A reader requesting VOLATILE never wants
    /// historical replay, regardless of what durability the local writer offers.
    durability_kind: u8 = 0,
    /// True when this remote reader's vendor is known to reject a fully-bare
    /// end-of-coherent-set DATA submessage ("Example 3") as malformed, and
    /// needs the explicit PID_COHERENT_SET=SEQUENCENUMBER_UNKNOWN form
    /// ("Example 2") instead. Both are spec-legal; see
    /// header_mod.needsPidCoherentSetMarker for the empirical basis.
    needs_pid_coherent_set_marker: bool = false,
    /// When set, the match is made only while this generation is current.
    currency: ?MatchCurrency = null,
};

/// What SEDP tells the protocol layer about a newly-matched remote writer.
pub const MatchedWriterInfo = struct {
    guid: Guid,
    /// The writer's DCPS handle, which the local participant gave it
    /// (`DDS.InstanceHandle_t`; 0 is HANDLE_NIL). Never sent.
    handle: i32 = 0,
    unicast_locators: []const Locator,
    multicast_locators: []const Locator,
    reliability: ReliabilityKind,
    /// Only meaningful when the remote writer has EXCLUSIVE ownership.
    ownership_strength: i32 = 0,
    /// Liveliness lease duration in nanoseconds; 0 = infinite (no expiry tracking).
    liveliness_lease_ns: i64 = 0,
    /// LivelinessQosPolicyKind as transmitted (0=AUTOMATIC, 1=MANUAL_BY_PARTICIPANT,
    /// 2=MANUAL_BY_TOPIC — DDS enum ordinal order). Determines which AliveEvidence
    /// kinds are a legitimate liveliness assertion for this writer; see AliveEvidence.
    liveliness_kind: u8 = 0,
    /// Lifespan duration in nanoseconds; 0 = infinite (no expiry).
    lifespan_ns: i64 = 0,
    /// True when the writer offers TRANSIENT_LOCAL (or stronger) durability with RELIABLE
    /// reliability.  The reader must wait for history delivery before signalling completion
    /// of wait_for_historical_data.
    history_expected: bool = false,
    /// True when the writer's publisher has PRESENTATION coherent_access with
    /// GROUP access_scope: its coherent sets span the publisher's writers.
    group_coherent: bool = false,
    /// Identifies the writer's publisher, whose writers share one group sequence
    /// number space (RTPS 2.5 §8.7.5): its PID_GROUP_GUID, else the writer's
    /// participant prefix with its PID_GROUP_ENTITYID, else the participant
    /// prefix alone.
    publisher_guid: Guid = std.mem.zeroes(Guid),
    /// Where the writer's data that reached this participant before the
    /// match is held, for the reader to take on a new match.
    prematch: ?unmatched_mod.Prematch = null,
    /// When set, the match is made only while this generation is current.
    currency: ?MatchCurrency = null,
};

// ── Data delivery callback ────────────────────────────────────────────────────

/// Invoked by the protocol reader when a complete, in-order change is ready.
/// Called under the protocol layer's internal lock; implementation must not
/// call back into the protocol reader.
pub const DataCallback = struct {
    ctx: *anyopaque,
    on_data: *const fn (ctx: *anyopaque, change: *const CacheChange) history_mod.Delivery,
    /// Optional: called when gap processing marks `count` sequence numbers as
    /// irreversibly lost (never delivered). Called after the protocol
    /// reader's lock is released, since it reaches application listeners.
    on_sample_lost: ?*const fn (ctx: *anyopaque, count: i32) void = null,
    /// Optional: called, in sequence-number order, when an end-of-coherent-set
    /// marker arrives: an alive DATA without a payload (see
    /// reader_sm.isEndMarker).  RTPS-level consumers leave this null; the DCPS
    /// layer registers it to end the writer's coherent set.
    on_eoc: ?*const fn (ctx: *anyopaque, change: *const CacheChange) void = null,
    /// Optional: called after the protocol reader's lock is released, by any
    /// operation that called on_data/on_eoc while holding it.
    /// Those hand changes over under the lock (which keeps them in order) and
    /// must not reach application code; anything that does, such as
    /// raising on_data_available, belongs here instead.
    on_flush: ?*const fn (ctx: *anyopaque) void = null,
    /// Let the adapter pin `ctx` alive for as long as the adapter itself is
    /// alive, released only from its quiesce-protected teardown; see
    /// ProtocolReadyCallback's matching fields. A receive thread dispatching
    /// into the protocol reader holds the adapter's quiesce, which says
    /// nothing about `ctx` (the DataReaderImpl), so without the pin a
    /// concurrent delete_datareader could free `ctx` mid-dispatch.
    quiesce_acquire: ?*const fn (ctx: *anyopaque) bool = null,
    quiesce_release: ?*const fn (ctx: *anyopaque) void = null,
};

/// Invoked when a matched reader proxy's protocol-ready state transitions.
/// `ready=true`: the RELIABLE AckNack/Heartbeat handshake completed (or, for
/// BEST_EFFORT proxies, fired immediately at match — no handshake exists).
/// `ready=false`: the proxy was removed after having been ready.
pub const ProtocolReadyCallback = struct {
    ctx: *anyopaque,
    on_ready: *const fn (ctx: *anyopaque, guid: Guid, ready: bool) void,

    /// Only meaningful on the value passed to `set_protocol_ready_callback`
    /// (a stale copy of these two also rides along on the value later
    /// returned from `remove_matched_*_deferred`, but nothing reads them
    /// there). Lets the adapter (RtpsProtocolReader/RtpsProtocolWriter in
    /// rtps/protocol_adapters.zig) pin `ctx` alive for as long as the
    /// adapter's own object is alive, releasing the pin only from the
    /// adapter's own quiesce-protected `reallyDeinit`.
    ///
    /// Needed because a raw `ctx` handed to a background-thread callback
    /// has no lifetime guarantee of its own once the caller stops holding
    /// participant.mu across the *entire* dispatch that might fire
    /// `on_ready` -- true for handleHeartbeat's direct on_reliable_writer_
    /// ready fire and for participant.zig's onWriterLost/onParticipantLost
    /// deferred fires (all release participant.mu before calling
    /// `on_ready`, since it can reach arbitrary application listener
    /// code), but NOT for handleAckNack's on_reliable_reader_ready fire
    /// (participant.mu stays held for that whole dispatch), so writer-side
    /// registration setting these is a belt-and-braces strengthening, not
    /// a fix for a reachable bug there today. See entity_quiesce.zig's
    /// module doc and the "Deferred callback is discarded"-shaped bug this
    /// closes (a genuine heap-use-after-free: a background receive thread
    /// resolves `ctx` from a proto object whose own quiesce is correctly
    /// held, but `ctx` itself -- a separate DataReaderImpl/DataWriterImpl
    /// object -- has no relationship to that quiesce and can be freed by
    /// a concurrent delete_datareader/delete_datawriter regardless).
    quiesce_acquire: ?*const fn (ctx: *anyopaque) bool = null,
    quiesce_release: ?*const fn (ctx: *anyopaque) void = null,
};

/// A pending SAMPLE_LOST report from a writer removal: `count` SNs of the
/// writer's history that never arrived (see DeferredUnmatchCallbacks.lost).
pub const DeferredSampleLost = struct {
    ctx: *anyopaque,
    on_lost: *const fn (ctx: *anyopaque, count: i32) void,
    count: i32,
};

/// Bundle of callbacks pending from a *_matched_*_deferred removal call,
/// none of them fired yet -- all can reach arbitrary application listener
/// code (on_reliable_writer_ready/on_reliable_reader_ready, and
/// on_writer_unmatched/on_reader_unmatched can themselves synthesize a
/// NOT_ALIVE_NO_WRITERS/NO_READERS sample and dispatch on_data_available),
/// so the caller must fire them only after releasing whatever external lock
/// (e.g. DomainParticipantImpl.mu) protects the removal itself.
pub const DeferredUnmatchCallbacks = struct {
    /// Set only when a proxy was removed.
    ready: ?ProtocolReadyCallback = null,
    /// History the removed writer announced but never delivered, for
    /// SAMPLE_LOST. Fired before the other two.
    lost: ?DeferredSampleLost = null,
    unmatched_ctx: ?*anyopaque = null,
    unmatched_fn: ?*const fn (ctx: *anyopaque, guid: Guid) void = null,
};

// ── ProtocolWriter ────────────────────────────────────────────────────────────

/// Write-side protocol abstraction. DCPS DataWriter holds one of these.
pub const ProtocolWriter = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// Accept a new serialized sample. The protocol layer copies `data`
        /// into its history cache. Returns the sequence number assigned.
        write: *const fn (
            ctx: *anyopaque,
            kind: ChangeKind,
            source_timestamp: RtpsTimestamp,
            instance_handle: InstanceHandle,
            key_hash: [16]u8,
            data: []const u8,
        ) anyerror!SequenceNumber,

        /// SEDP matched a new remote reader. The protocol layer adds a proxy
        /// and begins sending cached history. Returns true when the reader
        /// was newly matched, false when it was already matched (discovery
        /// can report a pair more than once; that only refreshes the proxy).
        add_matched_reader: *const fn (ctx: *anyopaque, info: *const MatchedReaderInfo) anyerror!bool,

        /// SEDP removed a previously matched remote reader.
        remove_matched_reader: *const fn (ctx: *anyopaque, guid: Guid) void,

        /// Like remove_matched_reader, but performs the removal immediately
        /// and returns the resulting on_reliable_reader_ready(false)
        /// transition instead of firing it -- for callers (e.g.
        /// DomainParticipantImpl.onParticipantLost) that need the removal
        /// itself kept serialized with their own external lock while still
        /// firing the callback only after releasing it. See
        /// StatefulWriter.removeMatchedReaderDeferred's doc comment for why.
        remove_matched_reader_deferred: *const fn (ctx: *anyopaque, guid: Guid) ?ProtocolReadyCallback,

        /// Return the number of currently matched reader proxies.
        matched_reader_count: *const fn (ctx: *anyopaque) usize,

        /// Append the GUIDs of all currently matched reader proxies to `out`.
        list_matched_readers: *const fn (
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(Guid),
        ) anyerror!void,

        /// Incoming ACKNACK from a matched reader. Updates proxy ACK state and
        /// resends the SNs its bitmap requests (RTPS 2.5 §8.4.9.2, T8).
        handle_ack_nack: *const fn (
            ctx: *anyopaque,
            reader_guid: Guid,
            highest_sn: SequenceNumber,
            nack_set: SequenceNumberSet,
            count: i32,
            is_final: bool,
        ) void,

        /// Incoming NACK_FRAG from a matched reader. Retransmits the requested
        /// specific fragments for the given sequence number.
        handle_nack_frag: *const fn (
            ctx: *anyopaque,
            reader_guid: Guid,
            writer_sn: SequenceNumber,
            frag_set: FragmentNumberSet,
            count: i32,
        ) void,

        /// Returns true when every RELIABLE matched reader has acknowledged all
        /// changes up to and including `target_sn`.  BEST_EFFORT proxies are
        /// excluded.  Returns true immediately when `target_sn` is 0.
        all_acked: *const fn (ctx: *anyopaque, target_sn: SequenceNumber) bool,

        /// Begin the writer's part of an acknowledgment wait: capture the last
        /// change committed and the reliable readers that owe an
        /// acknowledgment of it, and settle `cap.waiter` once none does, or
        /// the writer closes. `cap.waiter` must expect it; end_ack_wait ends
        /// it, settled or not.
        begin_ack_wait: *const fn (ctx: *anyopaque, cap: *ack_wait.Capture) error{OutOfMemory}!void,

        /// End an acknowledgment wait begin_ack_wait began.
        end_ack_wait: *const fn (ctx: *anyopaque, cap: *ack_wait.Capture) void,

        /// Return the current number of samples in the writer's history cache.
        /// Used to enforce RESOURCE_LIMITS.max_samples before writing.
        cache_len: *const fn (ctx: *anyopaque) usize,

        /// Set the RESOURCE_LIMITS writes are admitted under, before any.
        set_write_limits: *const fn (ctx: *anyopaque, limits: WriteLimits) void,

        /// Admit a write of a change of `adm.instance`, reserving room for
        /// it: with none, wait while readers acknowledge for up to
        /// `timeout_ns` (null: no limit) if `may_block`, else OutOfResources.
        /// Closed once the writer closes. write_admitted uses the room, or
        /// release_admission gives it back.
        admit_write: *const fn (ctx: *anyopaque, adm: *WriteAdmission, may_block: bool, timeout_ns: ?i64) error{ Timeout, OutOfResources, Closed }!void,

        /// `write`, for an admitted change; Closed if the writer has closed.
        /// A loaned payload (from `loan_payload`) is adopted by the history,
        /// or freed if the write fails.
        write_admitted: *const fn (
            ctx: *anyopaque,
            adm: *WriteAdmission,
            kind: ChangeKind,
            source_timestamp: RtpsTimestamp,
            key_hash: [16]u8,
            payload: Payload,
        ) anyerror!SequenceNumber,

        /// A buffer to serialize a payload into, in place, then hand to
        /// write_admitted as a loan, or to return_payload.
        loan_payload: *const fn (ctx: *anyopaque, size: usize) error{ OutOfMemory, OutOfResources }!PayloadLoan,

        /// Frees a loan_payload buffer never written.
        return_payload: *const fn (ctx: *anyopaque, buf: PayloadLoan) void,

        /// Give back an admission write_admitted did not use.
        release_admission: *const fn (ctx: *anyopaque, adm: *WriteAdmission) void,

        /// Begin a coherent set: subsequent write() calls are deferred until
        /// end_coherent_set().  `is_coherent_window` must be true when called from
        /// begin_coherent_changes (records the buffer depth as the coherent window
        /// start) and false when called from suspend_publications (activates buffering
        /// only, without marking a coherent window boundary).
        begin_coherent_set: *const fn (ctx: *anyopaque, is_coherent_window: bool) void,

        /// Returns the number of samples in the coherent window (used by the publisher
        /// to pre-compute the group-wide last GSN before flushing).
        coherent_window_count: *const fn (ctx: *anyopaque) usize,

        /// Flush a deferred coherent/ordered batch.  `mode` controls which
        /// inline QoS PIDs are emitted (see CoherentFlushMode).
        /// `group_set`: mode .full — the publisher's group coherent set, which
        /// every one of its writers ends with an End Coherent Set marker, even
        /// one that wrote nothing in it.  Null = a standalone writer.
        /// When `defer_eoc` is true, the end marker's DATA and HB are stashed (not
        /// sent) so the caller can follow with sendCombinedEOCData() +
        /// flush_group_eoc_hb_only() across all writers atomically.
        end_coherent_set: *const fn (ctx: *anyopaque, mode: CoherentFlushMode, resuspend: bool, publisher_gsn: ?*i64, group_set: ?GroupCoherentSet, defer_eoc: bool) void,

        /// Collect end-marker proxy infos for a publisher-level combined send.
        /// flush_group_eoc_hb_only() clears the pending marker after the send.
        /// Appends one EOCProxyInfo per (reader proxy, effective locator) pair.
        /// No-op if no EOC is pending.
        take_eoc_proxy_infos: *const fn (
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(EOCProxyInfo),
        ) anyerror!void,

        /// Send EOC DATAs for all entries in `infos[0..count]` grouped by
        /// (locator, destination participant prefix) as single UDP datagrams.
        /// Uses this writer's transport.  Called once on the "leader" writer after
        /// all writers have called take_eoc_proxy_infos.  Marks the entries
        /// whose send would block (`blocked`).
        send_combined_eoc_data: *const fn (
            ctx: *anyopaque,
            infos: [*]EOCProxyInfo,
            count: usize,
        ) void,

        /// Send per-proxy HBs using the EOC SN held in pending_eoc_sn, then clears it.
        /// `infos[0..count]` are the entries send_combined_eoc_data sent: a
        /// reader of this writer none of whose entries was sent is to get the
        /// marker later, where the writer can hold it.  No-op if no EOC is
        /// pending.
        flush_group_eoc_hb_only: *const fn (ctx: *anyopaque, infos: [*]const EOCProxyInfo, count: usize) void,

        /// Destroy this writer and release its resources.
        deinit: *const fn (ctx: *anyopaque) void,

        /// Register the callback invoked when a matched reader proxy's
        /// protocol-ready state transitions. Must be called before any reader
        /// proxies are added.
        set_protocol_ready_callback: *const fn (ctx: *anyopaque, cb: ProtocolReadyCallback) void,

        /// Register the callback invoked as a remote reader is matched or
        /// unmatched. Must be called before any reader proxies are added.
        /// No-op default for implementations that never match remote
        /// readers (test doubles).
        set_reader_match_callback: *const fn (ctx: *anyopaque, cb: ReaderMatchCallback) void = defaultSetReaderMatchCallback,

        /// Take a reference keeping this writer alive across a window where
        /// the caller releases whatever lock ordinarily serializes it against
        /// concurrent deinit() (e.g. participant.mu around an unlocked
        /// add_matched_reader send) -- see util/entity_quiesce.zig. Returns
        /// false if deinit() has already begun; the caller must then treat
        /// this writer as gone rather than touching it further. Defaults to
        /// an always-succeeds noop for implementations (built-in-topic noop
        /// writers, test doubles) that are never deinit'd concurrently.
        quiesce_acquire: *const fn (ctx: *anyopaque) bool = defaultQuiesceAcquire,

        /// Pairs with a successful quiesce_acquire(). Defaults to a noop to
        /// match quiesce_acquire's default.
        quiesce_release: *const fn (ctx: *anyopaque) void = defaultQuiesceRelease,

        /// RTPS §8.7.2.2.3: assert a MANUAL_BY_TOPIC writer's liveliness on
        /// demand (DataWriter.assert_liveliness() with no new data to send)
        /// by sending an unsolicited Heartbeat with the LIVELINESS flag set
        /// to every matched reader. No-op default for implementations that
        /// don't need it (built-in-topic noop writers, test doubles).
        send_liveliness_heartbeat: *const fn (ctx: *anyopaque) void = defaultSendLivelinessHeartbeat,
    };

    pub fn write(
        self: ProtocolWriter,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        instance_handle: InstanceHandle,
        key_hash: [16]u8,
        data: []const u8,
    ) anyerror!SequenceNumber {
        return self.vtable.write(self.ctx, kind, source_timestamp, instance_handle, key_hash, data);
    }

    pub fn addMatchedReader(self: ProtocolWriter, info: *const MatchedReaderInfo) anyerror!bool {
        return self.vtable.add_matched_reader(self.ctx, info);
    }

    pub fn removeMatchedReader(self: ProtocolWriter, guid: Guid) void {
        self.vtable.remove_matched_reader(self.ctx, guid);
    }

    pub fn removeMatchedReaderDeferred(self: ProtocolWriter, guid: Guid) ?ProtocolReadyCallback {
        return self.vtable.remove_matched_reader_deferred(self.ctx, guid);
    }

    pub fn setReaderMatchCallback(self: ProtocolWriter, cb: ReaderMatchCallback) void {
        self.vtable.set_reader_match_callback(self.ctx, cb);
    }

    pub fn matchedReaderCount(self: ProtocolWriter) usize {
        return self.vtable.matched_reader_count(self.ctx);
    }

    pub fn listMatchedReaders(
        self: ProtocolWriter,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(Guid),
    ) anyerror!void {
        return self.vtable.list_matched_readers(self.ctx, alloc, out);
    }

    pub fn handleAckNack(
        self: ProtocolWriter,
        reader_guid: Guid,
        highest_sn: SequenceNumber,
        nack_set: SequenceNumberSet,
        count: i32,
        is_final: bool,
    ) void {
        self.vtable.handle_ack_nack(self.ctx, reader_guid, highest_sn, nack_set, count, is_final);
    }

    pub fn handleNackFrag(
        self: ProtocolWriter,
        reader_guid: Guid,
        writer_sn: SequenceNumber,
        frag_set: FragmentNumberSet,
        count: i32,
    ) void {
        self.vtable.handle_nack_frag(self.ctx, reader_guid, writer_sn, frag_set, count);
    }

    pub fn allAcked(self: ProtocolWriter, target_sn: SequenceNumber) bool {
        return self.vtable.all_acked(self.ctx, target_sn);
    }

    pub fn beginAckWait(self: ProtocolWriter, cap: *ack_wait.Capture) error{OutOfMemory}!void {
        return self.vtable.begin_ack_wait(self.ctx, cap);
    }

    pub fn endAckWait(self: ProtocolWriter, cap: *ack_wait.Capture) void {
        self.vtable.end_ack_wait(self.ctx, cap);
    }

    pub fn cacheLen(self: ProtocolWriter) usize {
        return self.vtable.cache_len(self.ctx);
    }

    pub fn setWriteLimits(self: ProtocolWriter, limits: WriteLimits) void {
        self.vtable.set_write_limits(self.ctx, limits);
    }

    pub fn admitWrite(self: ProtocolWriter, adm: *WriteAdmission, may_block: bool, timeout_ns: ?i64) error{ Timeout, OutOfResources, Closed }!void {
        return self.vtable.admit_write(self.ctx, adm, may_block, timeout_ns);
    }

    pub fn writeAdmitted(
        self: ProtocolWriter,
        adm: *WriteAdmission,
        kind: ChangeKind,
        source_timestamp: RtpsTimestamp,
        key_hash: [16]u8,
        payload: Payload,
    ) anyerror!SequenceNumber {
        return self.vtable.write_admitted(self.ctx, adm, kind, source_timestamp, key_hash, payload);
    }

    pub fn loanPayload(self: ProtocolWriter, size: usize) error{ OutOfMemory, OutOfResources }!PayloadLoan {
        return self.vtable.loan_payload(self.ctx, size);
    }

    pub fn returnPayload(self: ProtocolWriter, buf: PayloadLoan) void {
        self.vtable.return_payload(self.ctx, buf);
    }

    pub fn releaseAdmission(self: ProtocolWriter, adm: *WriteAdmission) void {
        self.vtable.release_admission(self.ctx, adm);
    }

    pub fn beginCoherentSet(self: ProtocolWriter, is_coherent_window: bool) void {
        self.vtable.begin_coherent_set(self.ctx, is_coherent_window);
    }

    pub fn coherentWindowCount(self: ProtocolWriter) usize {
        return self.vtable.coherent_window_count(self.ctx);
    }

    pub fn endCoherentSet(self: ProtocolWriter, mode: CoherentFlushMode, resuspend: bool, publisher_gsn: ?*i64, group_set: ?GroupCoherentSet, defer_eoc: bool) void {
        self.vtable.end_coherent_set(self.ctx, mode, resuspend, publisher_gsn, group_set, defer_eoc);
    }

    pub fn takeEOCProxyInfos(
        self: ProtocolWriter,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(EOCProxyInfo),
    ) anyerror!void {
        return self.vtable.take_eoc_proxy_infos(self.ctx, alloc, out);
    }

    pub fn sendCombinedEOCData(self: ProtocolWriter, infos: []EOCProxyInfo) void {
        self.vtable.send_combined_eoc_data(self.ctx, infos.ptr, infos.len);
    }

    pub fn flushGroupEOCHBOnly(self: ProtocolWriter, infos: []const EOCProxyInfo) void {
        self.vtable.flush_group_eoc_hb_only(self.ctx, infos.ptr, infos.len);
    }

    pub fn deinit(self: ProtocolWriter) void {
        self.vtable.deinit(self.ctx);
    }

    pub fn setProtocolReadyCallback(self: ProtocolWriter, cb: ProtocolReadyCallback) void {
        self.vtable.set_protocol_ready_callback(self.ctx, cb);
    }

    pub fn quiesceAcquire(self: ProtocolWriter) bool {
        return self.vtable.quiesce_acquire(self.ctx);
    }

    pub fn quiesceRelease(self: ProtocolWriter) void {
        self.vtable.quiesce_release(self.ctx);
    }

    pub fn sendLivelinessHeartbeat(self: ProtocolWriter) void {
        self.vtable.send_liveliness_heartbeat(self.ctx);
    }
};

fn defaultQuiesceAcquire(_: *anyopaque) bool {
    return true;
}

fn defaultQuiesceRelease(_: *anyopaque) void {}

fn defaultSendLivelinessHeartbeat(_: *anyopaque) void {}

/// What kind of incoming traffic is offered as evidence a writer is still
/// alive. Only `.data` is a legitimate assertion for MANUAL_BY_TOPIC/
/// MANUAL_BY_PARTICIPANT liveliness (an actual write() call happened);
/// `.heartbeat` is routine RELIABLE-protocol keepalive traffic sent
/// regardless of app activity, a legitimate assertion only for AUTOMATIC.
/// `.manual_heartbeat` is an unsolicited Heartbeat with the RTPS LIVELINESS
/// flag set (RTPS §8.7.2.2.3) — sent on-demand by DataWriter.assert_liveliness()
/// for MANUAL_BY_TOPIC writers with no new data to send; a legitimate
/// assertion only for MANUAL_BY_TOPIC. The DCPS DataReader (reader.zig's
/// onWriterAliveCb) is what actually applies this distinction, using the
/// matched writer's own liveliness kind (MatchedWriterInfo.liveliness_kind)
/// — this layer just reports which kind of traffic arrived, it doesn't
/// itself know the writer's QoS.
pub const AliveEvidence = enum { data, heartbeat, manual_heartbeat };

/// Invoked by the protocol reader when a remote writer is matched or unmatched.
/// Carries the same MatchedWriterInfo used to create the proxy; lets the DCPS
/// DataReader keep its per-writer state (ownership strength, lifespan,
/// liveliness, coherent sets) and matched status. The `-ing` callbacks run
/// under the protocol reader's lock, in the same critical section as adding
/// or removing the writer's proxy, so the proxy and that state change as
/// one update; they must not reach application code. The `-ed` callbacks
/// run after it is released, only for a match or removal that was made,
/// and raise what it changed.
pub const WriterMatchCallback = struct {
    ctx: *anyopaque,
    /// Optional: installs the reader's state for the writer, `is_new` unless
    /// the match refreshes an existing one. For a new writer, before
    /// anything held from before the match is taken.
    on_writer_matching: ?*const fn (ctx: *anyopaque, info: *const MatchedWriterInfo, is_new: bool) void = null,
    on_writer_matched: *const fn (ctx: *anyopaque, info: *const MatchedWriterInfo) void,
    /// Optional: removes the reader's state for a writer whose proxy is
    /// being removed. `will_notify_not_ready` is true iff a deferred
    /// `on_reliable_writer_ready(false)` will fire for this removal.
    on_writer_unmatching: ?*const fn (ctx: *anyopaque, guid: Guid, will_notify_not_ready: bool) void = null,
    on_writer_unmatched: *const fn (ctx: *anyopaque, guid: Guid) void,
    /// Optional: called when a DATA or HEARTBEAT is received from the writer,
    /// indicating the writer is still alive. Used for LIVELINESS tracking.
    on_writer_alive: ?*const fn (ctx: *anyopaque, guid: Guid, evidence: AliveEvidence) void = null,
};

/// Invoked by the protocol writer as a remote reader is matched or
/// unmatched, under its lock and in the same critical section as adding or
/// removing the reader's proxy (see WriterMatchCallback): lets the DCPS
/// DataWriter keep its matched status with the proxies. Must not reach
/// application code. `ctx` must outlive the protocol writer, or be pinned
/// by its protocol-ready callback registration.
pub const ReaderMatchCallback = struct {
    ctx: *anyopaque,
    /// `is_new` unless the match refreshes an existing one.
    on_reader_matching: *const fn (ctx: *anyopaque, guid: Guid, handle: i32, is_new: bool) void,
    on_reader_unmatching: *const fn (ctx: *anyopaque, guid: Guid, will_notify_not_ready: bool) void,
};

fn defaultSetReaderMatchCallback(_: *anyopaque, _: ReaderMatchCallback) void {}

// ── ProtocolReader ────────────────────────────────────────────────────────────

/// Read-side protocol abstraction. DCPS DataReader holds one of these.
pub const ProtocolReader = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// Register the callback invoked when in-order data is ready for
        /// delivery to the application.  Replaces any previously set callback.
        set_data_callback: *const fn (ctx: *anyopaque, cb: DataCallback) void,

        /// Register the callback invoked when a remote writer is matched or
        /// unmatched.  Used by the DCPS layer for OWNERSHIP tracking.
        set_writer_match_callback: *const fn (ctx: *anyopaque, cb: WriterMatchCallback) void,

        /// SEDP matched a new remote writer. The protocol layer adds a proxy
        /// and begins accepting data from that writer. Returns true when the
        /// writer was newly matched, false when it was already matched
        /// (discovery can report a pair more than once; that only refreshes
        /// the proxy).
        add_matched_writer: *const fn (ctx: *anyopaque, info: *const MatchedWriterInfo) anyerror!bool,

        /// SEDP removed a previously matched remote writer.
        remove_matched_writer: *const fn (ctx: *anyopaque, guid: Guid) void,

        /// Like remove_matched_writer, but performs the removal immediately
        /// and returns the resulting callbacks (on_reliable_writer_ready
        /// AND on_writer_unmatched -- the latter can itself synthesize a
        /// NOT_ALIVE_NO_WRITERS sample and dispatch on_data_available, so it
        /// is just as unsafe to fire under an external lock) instead of
        /// firing them -- for callers (e.g.
        /// DomainParticipantImpl.onWriterLost/onParticipantLost) that need
        /// the removal itself kept serialized with their own external lock
        /// while still firing both callbacks only after releasing it. See
        /// StatefulReader.removeMatchedWriterDeferred's doc comment for why.
        remove_matched_writer_deferred: *const fn (ctx: *anyopaque, guid: Guid) DeferredUnmatchCallbacks,

        /// Return the number of currently matched writer proxies.
        matched_writer_count: *const fn (ctx: *anyopaque) usize,

        /// Append the GUIDs of all currently matched writer proxies to `out`.
        list_matched_writers: *const fn (
            ctx: *anyopaque,
            alloc: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(Guid),
        ) anyerror!void,

        /// Called by the participant's RTPS message dispatcher when a DATA
        /// submessage arrives addressed to this reader. `payload` is valid for
        /// the call: a reader that keeps it keeps a handle (`PayloadRef.keep`),
        /// copying it only if it is borrowed. A payload by reference into
        /// another participant's segment has an owner, and is held, not
        /// copied. The implementation keeps it if the writer is matched;
        /// otherwise it is a no-op.
        handle_incoming_change: *const fn (
            ctx: *anyopaque,
            writer_guid: Guid,
            sn: SequenceNumber,
            source_timestamp: RtpsTimestamp,
            key_hash: [16]u8,
            payload: PayloadRef,
            kind: ChangeKind,
            coherent_set_sn: ?SequenceNumber,
            group_seq_num: ?SequenceNumber,
            group_coherent_sn: ?SequenceNumber,
            lifespan_ns: ?i64,
        ) void,

        /// Called by the participant's RTPS message dispatcher when a HEARTBEAT
        /// submessage arrives. Triggers ACKNACK if the reader has gaps or the
        /// heartbeat is non-final. `reader_id` is the submessage's own
        /// readerId (RTPS §8.3.7.5) -- ENTITYID_UNKNOWN for a wildcard
        /// heartbeat, or a specific reader's entity ID when the writer
        /// targeted it -- used to drive the reader-side protocol-ready
        /// signal (on_reliable_writer_ready).
        handle_heartbeat: *const fn (
            ctx: *anyopaque,
            writer_guid: Guid,
            reader_id: EntityId,
            first_sn: SequenceNumber,
            last_sn: SequenceNumber,
            count: i32,
            final: bool,
            liveliness: bool,
        ) void,

        /// Called when a DATA_FRAG submessage arrives. Accumulates fragments;
        /// delivers the reassembled change when all fragments have been received.
        /// `hashers` hash a sample no fragment of which carries
        /// PID_KEY_HASH.
        handle_data_frag: *const fn (
            ctx: *anyopaque,
            writer_guid: Guid,
            source_timestamp: RtpsTimestamp,
            df: DataFragSubmessage,
            hashers: KeyHashers,
        ) void,

        /// Called when a HEARTBEAT_FRAG submessage arrives. Sends NACK_FRAG
        /// for any missing fragments.
        handle_heartbeat_frag: *const fn (
            ctx: *anyopaque,
            writer_guid: Guid,
            writer_sn: SequenceNumber,
            last_frag_num: u32,
            count: i32,
        ) void,

        /// Called when a GAP submessage arrives. Marks the listed SNs as
        /// irreversibly unavailable so the reader stops NACKing them.
        handle_gap: *const fn (
            ctx: *anyopaque,
            writer_guid: Guid,
            gap_start: SequenceNumber,
            gap_list: SequenceNumberSet,
        ) void,

        /// Begin the reader's part of a historical-data wait: capture the
        /// matched writers that owe it history (history_expected), and settle
        /// `cap.waiter` once each has delivered it, one unmatches first, or
        /// the reader closes. `cap.waiter` must expect it; end_history_wait
        /// ends it, settled or not.
        begin_history_wait: *const fn (ctx: *anyopaque, cap: *history_wait.Capture) error{OutOfMemory}!void,

        /// End a historical-data wait begin_history_wait began.
        end_history_wait: *const fn (ctx: *anyopaque, cap: *history_wait.Capture) void,

        /// Destroy this reader and release its resources.
        deinit: *const fn (ctx: *anyopaque) void,

        /// Take a reference keeping this reader alive across a window where
        /// the caller releases whatever lock ordinarily serializes it against
        /// concurrent deinit() (e.g. participant.mu around an unlocked
        /// add_matched_writer send) -- see util/entity_quiesce.zig. Returns
        /// false if deinit() has already begun; the caller must then treat
        /// this reader as gone rather than touching it further. Defaults to
        /// an always-succeeds noop for implementations (built-in-topic noop
        /// readers, test doubles) that are never deinit'd concurrently.
        quiesce_acquire: *const fn (ctx: *anyopaque) bool = defaultQuiesceAcquire,

        /// Pairs with a successful quiesce_acquire(). Defaults to a noop to
        /// match quiesce_acquire's default.
        quiesce_release: *const fn (ctx: *anyopaque) void = defaultQuiesceRelease,

        /// Register a callback that fires when a matched writer proxy's
        /// protocol-ready state transitions -- the reader-side counterpart
        /// of ProtocolWriter.set_protocol_ready_callback. Must be called
        /// before any writer proxies are added.
        set_protocol_ready_callback: *const fn (ctx: *anyopaque, cb: ProtocolReadyCallback) void,
    };

    pub fn setDataCallback(self: ProtocolReader, cb: DataCallback) void {
        self.vtable.set_data_callback(self.ctx, cb);
    }

    pub fn setWriterMatchCallback(self: ProtocolReader, cb: WriterMatchCallback) void {
        self.vtable.set_writer_match_callback(self.ctx, cb);
    }

    pub fn addMatchedWriter(self: ProtocolReader, info: *const MatchedWriterInfo) anyerror!bool {
        return self.vtable.add_matched_writer(self.ctx, info);
    }

    pub fn removeMatchedWriter(self: ProtocolReader, guid: Guid) void {
        self.vtable.remove_matched_writer(self.ctx, guid);
    }

    pub fn removeMatchedWriterDeferred(self: ProtocolReader, guid: Guid) DeferredUnmatchCallbacks {
        return self.vtable.remove_matched_writer_deferred(self.ctx, guid);
    }

    pub fn matchedWriterCount(self: ProtocolReader) usize {
        return self.vtable.matched_writer_count(self.ctx);
    }

    pub fn listMatchedWriters(
        self: ProtocolReader,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(Guid),
    ) anyerror!void {
        return self.vtable.list_matched_writers(self.ctx, alloc, out);
    }

    pub fn handleIncomingChange(
        self: ProtocolReader,
        writer_guid: Guid,
        sn: SequenceNumber,
        source_timestamp: RtpsTimestamp,
        key_hash: [16]u8,
        payload: PayloadRef,
        kind: ChangeKind,
        coherent_set_sn: ?SequenceNumber,
        group_seq_num: ?SequenceNumber,
        group_coherent_sn: ?SequenceNumber,
        lifespan_ns: ?i64,
    ) void {
        self.vtable.handle_incoming_change(
            self.ctx,
            writer_guid,
            sn,
            source_timestamp,
            key_hash,
            payload,
            kind,
            coherent_set_sn,
            group_seq_num,
            group_coherent_sn,
            lifespan_ns,
        );
    }

    pub fn handleHeartbeat(
        self: ProtocolReader,
        writer_guid: Guid,
        reader_id: EntityId,
        first_sn: SequenceNumber,
        last_sn: SequenceNumber,
        count: i32,
        final: bool,
        liveliness: bool,
    ) void {
        self.vtable.handle_heartbeat(self.ctx, writer_guid, reader_id, first_sn, last_sn, count, final, liveliness);
    }

    pub fn handleDataFrag(
        self: ProtocolReader,
        writer_guid: Guid,
        source_timestamp: RtpsTimestamp,
        df: DataFragSubmessage,
        hashers: KeyHashers,
    ) void {
        self.vtable.handle_data_frag(self.ctx, writer_guid, source_timestamp, df, hashers);
    }

    pub fn handleHeartbeatFrag(
        self: ProtocolReader,
        writer_guid: Guid,
        writer_sn: SequenceNumber,
        last_frag_num: u32,
        count: i32,
    ) void {
        self.vtable.handle_heartbeat_frag(self.ctx, writer_guid, writer_sn, last_frag_num, count);
    }

    pub fn handleGap(
        self: ProtocolReader,
        writer_guid: Guid,
        gap_start: SequenceNumber,
        gap_list: SequenceNumberSet,
    ) void {
        self.vtable.handle_gap(self.ctx, writer_guid, gap_start, gap_list);
    }

    pub fn beginHistoryWait(self: ProtocolReader, cap: *history_wait.Capture) error{OutOfMemory}!void {
        return self.vtable.begin_history_wait(self.ctx, cap);
    }

    pub fn endHistoryWait(self: ProtocolReader, cap: *history_wait.Capture) void {
        self.vtable.end_history_wait(self.ctx, cap);
    }

    pub fn deinit(self: ProtocolReader) void {
        self.vtable.deinit(self.ctx);
    }

    pub fn quiesceAcquire(self: ProtocolReader) bool {
        return self.vtable.quiesce_acquire(self.ctx);
    }

    pub fn quiesceRelease(self: ProtocolReader) void {
        self.vtable.quiesce_release(self.ctx);
    }

    pub fn setProtocolReadyCallback(self: ProtocolReader, cb: ProtocolReadyCallback) void {
        self.vtable.set_protocol_ready_callback(self.ctx, cb);
    }
};
