//! DataReaderImpl — DCPS DataReader implementation.
//!
//! DataReaderImpl owns a ProtocolReader (backed by a StatefulReader / RTPS).
//! Incoming CDR samples arrive via the DataCallback from the RTPS layer and
//! are enqueued in `pending`.  The typed takeRaw() method dequeues them;
//! it is called by the zidl-generated typed wrapper.
//!
//! Read path:
//!   transport → StatefulReader.handleData() → DataCallback.on_data()
//!             → DataReaderImpl.onDataCb() → pending queue
//!
//! Take path:
//!   zidl wrapper → takeRaw() → dequeue from pending

const std = @import("std");
const builtin = @import("builtin");
const WideValue = @import("../util/wide_value.zig").WideValue;
const DDS = @import("zzdds_generated").DDS;
const incompat_policies = @import("incompat_policies.zig");
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const nil = @import("nil.zig");
const qos_change = @import("qos_change.zig");
const proto = @import("../protocol/interface.zig");
const history_mod = @import("../rtps/history.zig");
const filter_mod = @import("filter.zig");
const topic_mod = @import("topic.zig");
const waitset = @import("waitset.zig");
const writer_mod = @import("writer.zig");
const handle_registry = @import("handle_registry.zig");
const key_value = @import("key_value.zig");
pub const KeyValue = key_value.KeyValue;
const Mutex = @import("../util/mutex.zig").Mutex;
const log_mod = @import("../log.zig");
const time_mod = @import("../util/time.zig");
const Hook = @import("../runtime/core.zig").Hook;
const c_abi_handle = @import("../util/c_abi_handle.zig");
const debug_gpa = @import("../util/debug_gpa.zig");
const listener_box_mod = @import("../util/listener_box.zig");
const ListenerBox = listener_box_mod.ListenerBox;
const listener_fallback = @import("../util/listener_fallback.zig");
const subscriber_mod = @import("subscriber.zig");
const EntityQuiesce = @import("../util/entity_quiesce.zig").EntityQuiesce;
const listener_lane = @import("listener_lane.zig");
const extensions_mod = @import("../c_abi/extensions.zig");

const Guid = proto.Guid;

/// A matched writer's DCPSPublication value, as its participant knows it:
/// `get` replaces `out` with a copy in std.heap.c_allocator, or returns
/// BAD_PARAMETER when it knows no such writer.
pub const MatchedPublicationData = struct {
    ctx: *anyopaque,
    get: *const fn (ctx: *anyopaque, guid: Guid, out: *DDS.PublicationBuiltinTopicData) DDS.ReturnCode_t,
};
const GuidPrefix = proto.GuidPrefix;

const PendingPeerEvent = struct {
    kind: listener_lane.ReadyEvent.Kind = .match,
    guid: Guid,
    flag: bool,
    /// True while a deferred `on_reliable_writer_ready(false)` is owed for
    /// this removal, preventing unrelated flushes from queueing
    /// `match(false)` — or a racing rematch's `match(true)`/`ready(true)` —
    /// ahead of `ready(false)`.
    awaiting_not_ready: bool = false,
};

/// Build the unified listener representation from a plain `set_listener()`
/// (base OMG API) call, with the extension callback unset. Mirrors
/// writer.zig's identical widen/narrow scheme for DataWriterListenerEx.
pub fn listenerExFromBase(l: DDS.DataReaderListener) ZZDDS.DataReaderListenerEx {
    return .{
        .listener_data = l.listener_data,
        .release_listener_data = l.release_listener_data,
        .listener_identity = l.listener_identity,
        .retain_listener_data = l.retain_listener_data,
        .on_requested_deadline_missed = l.on_requested_deadline_missed,
        .on_requested_incompatible_qos = l.on_requested_incompatible_qos,
        .on_sample_rejected = l.on_sample_rejected,
        .on_liveliness_changed = l.on_liveliness_changed,
        .on_data_available = l.on_data_available,
        .on_subscription_matched = l.on_subscription_matched,
        .on_sample_lost = l.on_sample_lost,
        .on_reliable_writer_ready = null,
        .on_writer_match_changed = null,
    };
}

/// Narrow the unified listener representation back to the base OMG type for
/// `get_listener()` — drops the extension callback.
fn baseFromListenerEx(l: ZZDDS.DataReaderListenerEx) DDS.DataReaderListener {
    return .{
        .listener_data = l.listener_data,
        .release_listener_data = l.release_listener_data,
        .listener_identity = l.listener_identity,
        .retain_listener_data = l.retain_listener_data,
        .on_requested_deadline_missed = l.on_requested_deadline_missed,
        .on_requested_incompatible_qos = l.on_requested_incompatible_qos,
        .on_sample_rejected = l.on_sample_rejected,
        .on_liveliness_changed = l.on_liveliness_changed,
        .on_data_available = l.on_data_available,
        .on_subscription_matched = l.on_subscription_matched,
        .on_sample_lost = l.on_sample_lost,
    };
}

/// CFT filter state held on the DataReaderImpl.
/// Non-null only when the reader was created from a ContentFilteredTopic and a
/// get_field function is available for this type.
pub const CftFilterState = struct {
    cft_ptr: *topic_mod.ContentFilteredTopicImpl,
    get_field_fn: filter_mod.CdrFieldGetter,

    pub fn matches(self: *const CftFilterState, payload: []const u8) bool {
        return self.cft_ptr.matchCdr(payload, self.get_field_fn);
    }
};

/// Per-writer liveliness tracking entry.
const WriterLivelinessEntry = struct {
    lease_ns: i64, // 0 = infinite (no expiry)
    last_alive_ns: i64,
    is_alive: bool,
    /// LivelinessQosPolicyKind as transmitted (0=AUTOMATIC). Determines which
    /// proto.AliveEvidence kinds onWriterAliveCb accepts as a real assertion —
    /// see AliveEvidence's own doc comment in protocol/interface.zig.
    kind: u8,
};

fn durationNs(d: DDS.Duration_t) i64 {
    return @as(i64, d.sec) * std.time.ns_per_s + @as(i64, d.nanosec);
}

fn durationIsActive(d: DDS.Duration_t) bool {
    if (d.sec == 0 and d.nanosec == 0) return false;
    if (d.sec == DDS.DURATION_INFINITE_SEC and d.nanosec == DDS.DURATION_INFINITE_NSEC) return false;
    return true;
}

/// A raw serialized sample waiting in the queue.
///
/// Individually heap-allocated (via `self.alloc.create`) wherever it's
/// reachable through `DataReaderImpl.pending` — never stored by value in
/// that list — so it has a stable address for a future read-loan pin to key
/// off (see `docs/design/raw-loan-api.md`, "Lifetime, isolation, and pool
/// pressure"): `quiesce` is an atomic, and atomics can't safely be relocated
/// in memory while a concurrent unlocked thread (a future `return_loan_raw`
/// call, which won't hold `DataReaderImpl.mu`) might still be touching it,
/// but `pending`'s own ArrayList reallocates on growth and physically moves
/// entries during `orderedRemove`/compaction. `CoherentWipEntry.samples` and
/// `coherent_committed` stay by-value (unaffected) — they stage samples
/// *before* they become reachable via `pending`, so nothing can loan them
/// yet.
/// A raw read's or take's loan-mode result, kept in `loan_table` until
/// `return_loan_raw` or `return_loan_raw_failed` ends it.
const Loan = struct {
    pcs: []*PendingChange,
    /// Taken (out of the queue) rather than read (pinned in it).
    taken: bool,
};

/// What the reader keeps of a change's payload: the change's own handle,
/// retained, when it has one (a reassembled sample, or one held out of order
/// or before its writer matched); else a copy of the borrowed bytes, which
/// it alone holds and so owns outright, as before payload handles.
const Held = struct {
    data: []u8,
    owner: ?*history_mod.PayloadOwner = null,

    fn of(alloc: std.mem.Allocator, change: *const history_mod.CacheChange) error{OutOfMemory}!Held {
        if (change.owner != null) {
            const p = change.payload().retain();
            return .{ .data = @constCast(p.bytes), .owner = p.owner };
        }
        return .{ .data = try alloc.dupe(u8, change.data) };
    }

    fn free(self: Held, alloc: std.mem.Allocator) void {
        if (self.owner) |o| (history_mod.PayloadRef{ .bytes = self.data, .owner = o }).release() else alloc.free(self.data);
    }
};

pub const PendingChange = struct {
    /// Full CDR payload (4-byte encap header + CDR bytes): with no `owner`,
    /// an allocation of `alloc`'s this struct owns; with one, a payload it
    /// holds a share of, which nobody writes.
    /// Empty for NOT_ALIVE_DISPOSED / NOT_ALIVE_UNREGISTERED changes.
    data: []u8,
    /// The payload handle's owner, when `data` is shared (see `Held`).
    owner: ?*history_mod.PayloadOwner = null,
    /// Allocator used to free `data` (when it has no owner) and the struct.
    alloc: std.mem.Allocator,
    /// DDS sample metadata stamped at enqueue time.
    info: DDS.SampleInfo,
    /// Per-publisher group sequence number from PID_GROUP_SEQ_NUM inline QoS.
    /// Used to sort samples in ordered GROUP_PRESENTATION access windows.
    group_seq_num: ?i64 = null,
    /// Wall-clock nanosecond timestamp after which this sample is expired (LIFESPAN QoS).
    /// Null means no expiry (infinite lifespan or NOT_ALIVE change).
    expiry_ns: ?i64 = null,
    /// The raw 16-byte RTPS key hash this sample arrived with (`CacheChange.key_hash`,
    /// see `onDataCb`) -- distinct from `info.instance_handle`, the reader's handle for its instance
    /// (`DataReaderImpl.instances`). Needed
    /// for `take_raw`/`read_raw`'s `key_hashes` output param (see dcps.idl), and for
    /// instance reclamation to see which instances cached samples hold. A synthetic
    /// NOT_ALIVE_NO_WRITERS sample carries its instance's.
    key_hash: [16]u8 = std.mem.zeroes([16]u8),
    /// Refcounted keep-alive pin, acquired by `pinSamplesForLoan` for a
    /// non-destructive read-loan (see `docs/design/raw-loan-api.md`) --
    /// decouples this sample's logical retirement (leaving `pending` on
    /// schedule, via `beginTeardown()`, never blocked by an outstanding loan)
    /// from its physical free (deferred to whichever `release()` is last).
    /// Inert (count stays 1, `beginTeardown()` always frees immediately) for
    /// any sample never loaned, and for a `takeSamplesForLoan`-obtained
    /// (destructive) loan, where the initial count=1 already *is* the loan's
    /// own sole reference -- see that function's doc comment.
    quiesce: EntityQuiesce = .{},
    /// When it joined the reader's queue, in the reader's own count: a
    /// sample a failed decode restores goes back among the others by it.
    arrival: u64 = 0,

    /// By-value free — still used for `CoherentWipEntry.samples`/
    /// `coherent_committed` entries, which remain by-value (see the type
    /// doc comment above). Does NOT free the struct itself; only used where
    /// the struct isn't separately heap-allocated.
    pub fn deinit(self: PendingChange) void {
        self.held().free(self.alloc);
    }

    fn held(self: PendingChange) Held {
        return .{ .data = self.data, .owner = self.owner };
    }

    /// Whether a copy-mode take can hand `data` over as an allocation of
    /// `alloc`'s, with no copy: one this struct owns outright, or the last
    /// share of a heap payload that is exactly its allocation.
    fn movable(self: *const PendingChange, alloc: std.mem.Allocator) bool {
        const o = self.owner orelse return true;
        return (history_mod.PayloadRef{ .bytes = self.data, .owner = o }).canTake(alloc);
    }

    /// `EntityQuiesce` `on_last` callback for a `*PendingChange` reachable
    /// via `pending`: frees `.data` then the struct's own heap allocation.
    /// Call via `pc.quiesce.beginTeardown(pc, PendingChange.reallyFree)`
    /// wherever a sample is evicted/expired/torn down while (potentially)
    /// still reachable via `pending` — never call this directly.
    fn reallyFree(ctx: *anyopaque) void {
        const self: *PendingChange = @ptrCast(@alignCast(ctx));
        self.deinit();
        self.alloc.destroy(self);
    }
};

/// The coherent set a writer is in the middle of sending (keyed by writer GUID
/// in `coherent_wip`).
pub const CoherentWipEntry = struct {
    /// PID_COHERENT_SET: the writer SN of the set's first sample.
    cs: history_mod.SequenceNumber,
    /// PID_GROUP_COHERENT_SET (GROUP scope): the id of the publisher's group
    /// set this is part of; null if the writer sends none.
    group_cs: ?history_mod.SequenceNumber = null,
    /// False once an SN of the set is known missing: its first one (a reader
    /// that matched mid-set) or one between two received.
    intact: bool,
    samples: std.ArrayListUnmanaged(PendingChange) = .empty,
};

/// A writer's coherent set once it has ended, awaiting Subscriber.begin_access().
pub const CommittedSet = struct {
    samples: std.ArrayListUnmanaged(PendingChange) = .empty,
    writer_guid: Guid,
    /// The writer's publisher (CoherentWriter.publisher).
    publisher: Guid,
    /// See CoherentWipEntry.group_cs.
    group_cs: ?history_mod.SequenceNumber,
    /// False for an incomplete set, queued (without its samples) only in GROUP
    /// scope so the subscriber discards the rest of its group set too.
    complete: bool,

    fn deinit(self: *CommittedSet, alloc: std.mem.Allocator) void {
        for (self.samples.items) |pc| pc.deinit();
        self.samples.deinit(alloc);
    }
};

/// What the reader knows of one writer's coherent sets (RTPS 2.5 §8.7.6): enough
/// to tell whether each of its sets arrived complete and, in GROUP scope, for
/// the subscriber to assemble group sets from its readers' parts.
pub const CoherentWriter = struct {
    /// The writer's publisher (MatchedWriterInfo.publisher_guid): group sets,
    /// and their ids, are per publisher.
    publisher: Guid,
    /// Whether onWriterMatchingCb has set `publisher`.  It runs with the
    /// writer's match, before even the writer's samples held from before the
    /// match are delivered; until it has, the subscriber can't tell which
    /// publisher's group sets the writer's samples belong to and holds every
    /// group set back.
    publisher_known: bool = false,
    /// The SN after the last one received from the writer; null before any.
    next_sn: ?history_mod.SequenceNumber = null,
    /// Whether the writer's sets carry PID_GROUP_COHERENT_SET; null until its
    /// first set or End Coherent Set marker arrives.
    group_ids: ?bool = null,
    /// The writer has nothing more to send for group sets up to this id.
    done_through: ?history_mod.SequenceNumber = null,
    /// Group sets before this id may lack a part from this writer: they came
    /// before the first SN received from it, or before an SN that went
    /// missing between two of its sets.
    complete_from: history_mod.SequenceNumber = 0,
    /// When the writer matched or last sent a sample of a set or ended one.  A
    /// writer with no set in progress, idle for longer than Subscriber's
    /// coherent idle gate, stops holding back the group sets of its publisher.
    last_progress_ns: i64,

    fn advanceDone(self: *CoherentWriter, through: history_mod.SequenceNumber) void {
        self.done_through = if (self.done_through) |d| @max(d, through) else through;
    }
};

/// Ownership by the caller of data returned from takeRaw().
/// Storage a read or take prepares for its output once it knows how many
/// samples it selects: called under the reader's lock before it changes
/// anything, so a failure leaves the reader as it was.
pub const PrepareOutput = struct {
    ctx: *anyopaque,
    prepare: *const fn (ctx: *anyopaque, n: usize) error{OutOfMemory}!void,
};

pub const TakenSample = struct {
    /// Serialized CDR payload; caller must free with the reader's allocator.
    /// Empty slice for NOT_ALIVE_* changes (check info.valid_data).
    data: []u8,
    info: DDS.SampleInfo,
    /// Mirrors `PendingChange.key_hash` -- populated only by `readRaw`/
    /// `takeFiltered` (the two callers `take_raw`/`read_raw`'s copy-mode
    /// branch uses), left at its default zero everywhere else (`takeRaw`/
    /// `takeNextInstanceRaw`/`readNextInstanceRaw`, none of which have a
    /// `key_hashes`-shaped output needing it).
    key_hash: [16]u8 = std.mem.zeroes([16]u8),
};

/// A reader's instance, in its `instances` registry under the key hash
/// (docs/design/handle-registries.md): what view_state, get_key_value,
/// TIME_BASED_FILTER and EXCLUSIVE ownership need of it.
const InstanceEntry = struct {
    /// The handle SampleInfo and the instance operations use: the registry's,
    /// or for a built-in reader the entity's, which the participant supplies.
    handle: DDS.InstanceHandle_t,
    /// Null until a sample of the instance is accepted: a sample a filter
    /// drops still registers its instance.
    instance_state: ?DDS.InstanceStateKind = null,
    /// Its key for get_key_value, or null until it has one: the key-only CDR
    /// of a dispose or unregister, or its first alive sample's, projected by
    /// the reader's `key_projection` or else whole. Never replaced.
    key: ?KeyValue = null,
    /// Number of times this instance has become ALIVE after being disposed / after
    /// having no writers, respectively (DDS spec §2.2.2.5.4). Stamped onto each
    /// sample's SampleInfo at receipt time.
    disposed_generation_count: i32 = 0,
    no_writers_generation_count: i32 = 0,
    /// TIME_BASED_FILTER: source timestamp (ns) of the last sample that passed
    /// the window when it carried a valid source timestamp. Null until one
    /// does, or when the last accepted sample had an invalid source timestamp,
    /// and again once the instance is not alive.
    tbf_last_ns: ?i64 = null,
    /// TIME_BASED_FILTER: local receive clock (ns, `timer_clock`) of the last
    /// sample that passed the window. Used whenever either the current or
    /// previous sample lacks a valid source timestamp so incompatible clock
    /// epochs are never subtracted.
    tbf_last_recv_ns: ?i64 = null,
    /// EXCLUSIVE ownership: the writer that owns the instance, whose strength
    /// is looked up in `writer_strengths` when compared, so it is never older
    /// than the writer's. Ownership is per instance: two writers of different
    /// instances each own their own, whatever their strengths. Null until a
    /// writer claims it, and again once the instance is not alive or its
    /// owner is lost.
    owner: ?Guid = null,

    const States = struct {
        view: DDS.ViewStateKind,
        instance_state: DDS.InstanceStateKind,
        disposed_generation_count: i32,
        no_writers_generation_count: i32,
    };

    /// The view_state and instance_state of a change of `kind` to this
    /// instance, which it records.
    fn applyChange(self: *InstanceEntry, kind: history_mod.ChangeKind) States {
        const new_state: DDS.InstanceStateKind = switch (kind) {
            .alive => DDS.ALIVE_INSTANCE_STATE,
            .not_alive_disposed, .not_alive_disposed_unregistered => DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE,
            .not_alive_unregistered => DDS.NOT_ALIVE_NO_WRITERS_INSTANCE_STATE,
        };
        var view: DDS.ViewStateKind = DDS.NEW_VIEW_STATE;
        if (self.instance_state) |prev| {
            // Resurrection: instance was not alive but a new alive sample arrived.
            const resurrected = prev != DDS.ALIVE_INSTANCE_STATE and kind == .alive;
            if (!resurrected) view = DDS.NOT_NEW_VIEW_STATE;
            if (resurrected) {
                if (prev == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE) {
                    self.disposed_generation_count += 1;
                } else if (prev == DDS.NOT_ALIVE_NO_WRITERS_INSTANCE_STATE) {
                    self.no_writers_generation_count += 1;
                }
            }
        }
        self.instance_state = new_state;
        return .{
            .view = view,
            .instance_state = new_state,
            .disposed_generation_count = self.disposed_generation_count,
            .no_writers_generation_count = self.no_writers_generation_count,
        };
    }
};

const InstanceRegistry = handle_registry.HandleRegistry([16]u8, InstanceEntry);

/// A not-alive instance's state, and when (on the reader's timer clock) it
/// entered it: `DataReaderImpl.not_alive_since`.
const NotAlive = struct {
    state: DDS.InstanceStateKind,
    since_ns: i64,
    /// Purged while a coherent set held samples of it: not timed again
    /// until those samples reach the cache, or the instance changes, when
    /// it is purged at the next check.
    held: bool = false,
};

/// Marks `pc` READ, keeping `UNDECODABLE_SAMPLE_STATE`.
fn markRead(pc: *PendingChange) void {
    pc.info.sample_state = DDS.READ_SAMPLE_STATE | (pc.info.sample_state & DDS.UNDECODABLE_SAMPLE_STATE);
}

fn matchesSample(
    pc: *const PendingChange,
    sample_mask: DDS.SampleStateMask,
    view_mask: DDS.ViewStateMask,
    instance_mask: DDS.InstanceStateMask,
    maybe_ih: ?DDS.InstanceHandle_t,
) bool {
    // A sample kept undecodable is selected only by a mask that names it
    // (`UNDECODABLE_SAMPLE_STATE`), whatever else the mask has.
    if (pc.info.sample_state & DDS.UNDECODABLE_SAMPLE_STATE != 0) {
        if (sample_mask & DDS.UNDECODABLE_SAMPLE_STATE == 0) return false;
    } else if (pc.info.sample_state & sample_mask == 0) return false;
    if (pc.info.view_state & view_mask == 0) return false;
    if (pc.info.instance_state & instance_mask == 0) return false;
    if (maybe_ih) |ih| if (pc.info.instance_handle != ih) return false;
    return true;
}

fn matchesQuery(
    pc: *const PendingChange,
    maybe_qc: ?*const waitset.QueryConditionImpl,
    get_field_fn: ?filter_mod.CdrFieldGetter,
) bool {
    const qc = maybe_qc orelse return true;
    const gff = get_field_fn orelse return true;
    return qc.matchSample(pc.data, gff);
}

pub const DataReaderImpl = struct {
    alloc: std.mem.Allocator,
    topic_desc: DDS.TopicDescription,
    subscriber: DDS.Subscriber,
    /// See DataWriterImpl.parent_pinned.
    parent_pinned: bool = false,
    proto_reader: proto.ProtocolReader,
    /// Replaced by set_qos under `qos_mu`; get_qos reads it under it.
    qos: DDS.DataReaderQos,
    /// Orders set_qos calls: each prepares and makes its change before the
    /// next starts, so `qos` is what was prepared last even when a listener
    /// the change raises calls set_qos meanwhile. Not held while announcing.
    qos_mu: Mutex = .{},
    /// Entity::enable() state. Seeded by subscriber.zig's vtCreateDataReader
    /// from the owning Subscriber's `qos.entity_factory.autoenable_created_entities`.
    /// While false, the outbound SEDP announcement (subscriber.zig's
    /// announceDataReader) is deferred. Defaults true so the many existing
    /// hand-built test fixtures in this file (which list every field but
    /// predate this one) keep working unchanged.
    enabled: std.atomic.Value(bool) = .init(true),
    // Unified listener storage: both the base OMG `set_listener()` and the
    // zzdds `set_listener_ex()` extension populate this same representation
    // (see listenerExFromBase/baseFromListenerEx) so on_reliable_writer_ready
    // and the standard callbacks are always dispatched from one place.
    listener_ex_box: *ListenerBox(ZZDDS.DataReaderListenerEx),
    /// Replaced registrations whose callbacks may still be running.
    retired_listeners: listener_box_mod.Retired(ZZDDS.DataReaderListenerEx) = .{},
    /// Guards `listener_ex_box` swaps/acquires only — never held across a
    /// dispatch or any other call, so it can never participate in a
    /// deadlock with `mu` or any other lock (see listener_box.zig).
    listener_mu: Mutex = .{},
    /// Guards this entity's own lifetime against a background-thread
    /// callback (RTPS receive, timer, discovery) racing `deinit()` — see
    /// entity_quiesce.zig.
    quiesce: EntityQuiesce = .{},
    /// See the matching field in `writer.zig`: runtime reads (in
    /// `resolveListener`, and cross-entity in `subscriber.zig`'s
    /// `on_data_available` fan-out) and writes (`vtSetListener`) go
    /// through `@atomicLoad`/`@atomicStore` `.monotonic`; struct-literal
    /// initialisers stay plain.
    listener_mask: DDS.StatusMask,
    instance_handle: DDS.InstanceHandle_t,
    guid: proto.Guid = std.mem.zeroes(proto.Guid),
    status_changes: DDS.StatusMask,
    /// Listeners recorded by the protocol reader's data callbacks (onDataCb,
    /// onEocCb), which run under that reader's lock and so
    /// must not reach application code; onFlushCb dispatches them once the
    /// lock is released. Only DATA_AVAILABLE and SAMPLE_REJECTED.
    pending_listeners: std.atomic.Value(DDS.StatusMask) = .init(0),
    /// Automatic listener invocations, queued on the participant's listener
    /// context when it has one (see `raise`).
    listeners: listener_lane.PendingListeners = .{},
    /// Set under `proto_mu` as deletion begins, before the subscriber
    /// destroys `proto_reader` (`closeProto`): a call that finds it clear
    /// there can still pin `proto_reader` (`acquireProto`).
    proto_mu: Mutex = .{},
    proto_closed: bool = false,
    /// Whether a BEST_EFFORT historical-data wait has warned, once per
    /// reader.
    warned_best_effort_history: std.atomic.Value(bool) = .init(false),
    /// `set_keep_undecodable`: samples `return_loan_raw_failed` names are
    /// kept, marked UNDECODABLE_SAMPLE_STATE, rather than dropped.
    keep_undecodable: std.atomic.Value(bool) = .init(false),
    /// Whether dropping an undecodable sample has been logged.
    warned_undecodable: std.atomic.Value(bool) = .init(false),
    /// The next `PendingChange.arrival`, under `mu`.
    next_arrival: u64 = 0,
    /// How many samples taken on loan hold each instance, by key hash,
    /// under `mu`: an instance with one out is not forgotten, so a failed
    /// decode can restore it and the loan's instance handles stay valid.
    loan_holds: std.AutoArrayHashMapUnmanaged([16]u8, u32) = .empty,
    status_cond: ?*waitset.StatusConditionImpl,

    /// Cumulative count of incompatible-QoS events; incompat_total_change/
    /// incompat_last_policy are guarded by `mu`. incompat_total itself is
    /// additionally polled lock-free by tests waiting for the event to fire
    /// (see loopback_test.zig) -- an atomic (rather than plain i32) makes
    /// that unlocked cross-thread read well-defined instead of a data race
    /// (confirmed via TSan against notifyIncompatibleQos's locked writer).
    incompat_total: std.atomic.Value(i32) = .init(0),
    incompat_total_change: i32 = 0,
    incompat_last_policy: i32 = 0,
    /// The status's per-policy counts; guarded by `mu`.
    incompat_policies: incompat_policies.Counts = .{},

    /// SubscriptionMatched status counters. Guarded by `mu`.
    sub_matched_total: i32 = 0,
    sub_matched_total_change: i32 = 0,
    sub_matched_current: i32 = 0,
    sub_matched_current_change: i32 = 0,
    sub_matched_last_handle: DDS.InstanceHandle_t = 0,

    /// A writer's removal synthesized NOT_ALIVE_NO_WRITERS samples that
    /// on_data_available has yet to be raised for (see
    /// onWriterUnmatchingCb). Guarded by `mu`.
    no_writers_pending: bool = false,

    /// SampleRejected status counters. Guarded by `mu`.
    sample_rejected_total: i32 = 0,
    sample_rejected_total_change: i32 = 0,
    sample_rejected_last_reason: DDS.SampleRejectedStatusKind = .NOT_REJECTED,
    sample_rejected_last_handle: DDS.InstanceHandle_t = 0,

    /// Cumulative count of requested-deadline-missed events; written from
    /// participant.checkTimers() (participant.mu held).
    deadline_missed_total: i32 = 0,
    deadline_missed_total_change: i32 = 0,

    /// Clock used for deadline interval timers.
    timer_clock: time_mod.Clock,
    /// The participant's, run when a deadline or lease may now fall due
    /// sooner than its checks are armed for. Set once, at creation.
    timers_changed: ?Hook = null,
    /// The participant's, for `get_matched_publication_data`. Set once, at
    /// creation.
    matched_publication_data: ?MatchedPublicationData = null,

    /// What is read of `qos`'s changeable policies without `qos_mu`, by the
    /// timer checks and the receive path: `set_qos` swaps those policies in
    /// under it (`cacheChangeable`). The DEADLINE period in ns, 0 for none.
    deadline_ns: WideValue(i64) = .init(0),
    /// TIME_BASED_FILTER's minimum separation in ns, 0 for none.
    tbf_ns: WideValue(i64) = .init(0),
    /// READER_DATA_LIFECYCLE's autopurge delays in ns, 0 for never: zero, as
    /// the policy is zero-initialized, means never, like DURATION_INFINITE.
    autopurge_nowriter_ns: WideValue(i64) = .init(0),
    autopurge_disposed_ns: WideValue(i64) = .init(0),

    /// Monotonic timestamp of the last sample received; used by DEADLINE checks.
    /// Initialized to creation time so the first deadline window starts at entity creation.
    last_received_ns: WideValue(i64),

    /// WaitSet notification callbacks registered by attached ReadConditions.
    /// Guarded by `mu`.
    data_notifiers: std.ArrayListUnmanaged(waitset.DataNotifyFn),

    /// Every ReadCondition/QueryCondition created against this reader that
    /// hasn't been explicitly deleted via delete_readcondition() yet.
    /// Guarded by `mu`. Torn down (each condition's real deinit(), which
    /// detaches it from any attached WaitSet) in reallyDeinit() so deleting
    /// the reader without deleting its conditions first is safe rather than
    /// leaking them or leaving a WaitSet with a dangling entry.
    read_conditions: std.ArrayListUnmanaged(DDS.Condition),

    /// Pending incoming samples; guarded by `mu`.
    pending: std.ArrayListUnmanaged(*PendingChange),
    /// Count of currently-outstanding read-loan pins across all samples this
    /// reader has ever loaned (see `pinSamplesForLoan`/`releasePinnedSamples`).
    /// Informational only -- feeds `checkDeletePrecondition()`'s
    /// PRECONDITION_NOT_MET check, not itself a gating mechanism. Release
    /// happens from arbitrary caller threads without `mu` held (mirrors
    /// `EntityQuiesce`'s own unlocked-release model), so this must be atomic.
    outstanding_loans: std.atomic.Value(usize) = .init(0),
    /// Deleted with a loan out on the debug allocator: see `deinit`.
    holds_leak_check: bool = false,
    /// Maps a `take_raw`/`read_raw` loan-mode batch's outer descriptor array
    /// (`OctetSeqSeq._buffer`'s pointer identity -- see docs/design/raw-loan-api.md,
    /// "Owner handles") to the `[]*PendingChange` array `pinSamplesForLoan`/
    /// `takeSamplesForLoan` returned for it, so `return_loan_raw` can find and
    /// release the right pins given only what the caller hands back (the
    /// descriptor array, not the PendingChange pointers themselves -- two
    /// separate allocations). A dedicated leaf lock, never held across
    /// anything else (same precedent as `ListenerBox`'s own dedicated lock) --
    /// safe to take independently of `mu`, no ordering relationship with it.
    loan_table_mu: Mutex = .{},
    /// `loan_table` slots raw reads and takes have reserved and not yet
    /// used (`RawOutput`), guarded by `loan_table_mu`: the table always has
    /// room for them.
    loan_table_reserved: u32 = 0,
    loan_table: std.AutoHashMapUnmanaged(*anyopaque, Loan) = .empty,
    /// The coherent set each writer is in the middle of sending, keyed by
    /// writer GUID so that different writers' sets accumulate independently.
    coherent_wip: std.AutoHashMapUnmanaged(Guid, CoherentWipEntry),
    /// Ended coherent sets awaiting Subscriber.begin_access(), oldest first.
    /// INSTANCE/TOPIC scope queues only complete sets and begin_access exposes
    /// the oldest one each time, even when several accumulated during a
    /// late-join history replay.  GROUP scope also queues incomplete ones (see
    /// CommittedSet.complete) and the subscriber picks the parts of one group
    /// set across its readers.
    coherent_committed: std.ArrayListUnmanaged(CommittedSet),
    /// True when `coherent_committed` holds at least one complete set.
    coherent_committed_ready: bool,
    /// The coherent progress of each matched writer the reader has heard from,
    /// or, in GROUP scope, that matched with a GROUP-coherent publisher.
    /// Removed in onWriterUnmatchingCb.  Guarded by `mu`.
    coherent_writers: std.AutoHashMapUnmanaged(Guid, CoherentWriter) = .empty,
    /// Timestamp (ns) when the most recent coherent WIP entry was created for any writer.
    /// Used by Subscriber.begin_access to detect idle coherent writers that never
    /// send a new set (preventing a permanent gate stall).
    last_coherent_wip_start_ns: i64 = 0,
    mu: Mutex,

    /// Presentation QoS from the owning Subscriber; set once after init.
    subscriber_presentation: DDS.PresentationQosPolicy = .{},

    /// ContentFilteredTopic this reader was created against, if any. Set once
    /// by the subscriber before the first refreshGetFieldFn call and never
    /// mutated after -- unlike cft_filter/get_field_fn below, this is safe to
    /// read without `mu`. Kept separate from cft_filter so that losing (and
    /// later regaining) a get_field getter doesn't lose the CFT association:
    /// refreshGetFieldFn derives cft_filter from this pointer every time
    /// rather than mutating a previously-built CftFilterState in place.
    cft_ptr: ?*topic_mod.ContentFilteredTopicImpl = null,

    /// The reference this reader holds on its topic, dropped at the end of
    /// `reallyDeinit`, so `cft_ptr` outlives any delivery still in flight.
    topic_use: topic_mod.TopicUse = .none,

    /// ContentFilteredTopic filter; null when no CFT or no get_field fn
    /// currently registered. Populated/refreshed exclusively by
    /// refreshGetFieldFn, under `mu` -- read under `mu` everywhere else
    /// (on_receive's CFT check, readFiltered/takeFiltered's QueryCondition
    /// evaluation).
    cft_filter: ?CftFilterState = null,

    /// Field accessor for QueryCondition evaluation at read/take time.
    /// Set from TypeSupport.get_field when available; null otherwise.
    /// Populated/refreshed exclusively by refreshGetFieldFn, under `mu`.
    get_field_fn: ?filter_mod.CdrFieldGetter = null,

    /// Its type's key-hash functions, for a change reassembled without
    /// PID_KEY_HASH (CacheChange.key_hash_absent). Refreshed with
    /// get_field_fn, under `mu`, before a replaced registration frees their
    /// context; used only under `mu`.
    key_hashers: history_mod.KeyHashers = .{},

    /// SampleLost status counters. Guarded by `mu`.
    sample_lost_total: i32 = 0,
    sample_lost_total_change: i32 = 0,

    /// LivelinessChanged status counters. Guarded by `mu`.
    liveliness_alive_count: i32 = 0,
    liveliness_alive_count_change: i32 = 0,
    liveliness_not_alive_count: i32 = 0,
    liveliness_not_alive_count_change: i32 = 0,
    liveliness_last_handle: DDS.InstanceHandle_t = 0,

    /// Per-writer liveliness state for writers with a finite lease.
    /// Guarded by `mu`.
    writer_liveliness: std.AutoHashMapUnmanaged(Guid, WriterLivelinessEntry) = .empty,

    /// Per-writer lifespan in nanoseconds (0 = infinite). Guarded by `mu`.
    writer_lifespans: std.AutoHashMapUnmanaged(Guid, i64) = .empty,

    /// Set by Subscriber.begin_access() after sorting pending for ordered access.
    /// takeRaw() returns null once this many items have been consumed, so that
    /// samples appended by the inbound network path after the sort are not served
    /// until end_access() clears this field (null = no limit).  Guarded by `mu`.
    ordered_access_watermark: ?usize = null,

    // ── OWNERSHIP tracking ────────────────────────────────────────────────────
    // Only used when qos.ownership.kind == .EXCLUSIVE_OWNERSHIP_QOS.
    // Guarded by `mu`.

    /// Ownership strength of each matched writer. Each instance's owner is
    /// in its InstanceEntry.
    writer_strengths: std.AutoHashMapUnmanaged(Guid, i32) = .empty,

    /// Per-writer set of instance handles written to via alive changes.
    /// Guarded by `mu`. Used in onWriterUnmatchingCb to synthesize NOT_ALIVE_NO_WRITERS
    /// when a writer disappears without an explicit unregister.
    writer_instances: std.AutoHashMapUnmanaged(Guid, std.AutoHashMapUnmanaged(DDS.InstanceHandle_t, void)) = .empty,

    /// Each writer matched so far, with the handle the participant gave it
    /// at the match: a sample's publication_handle, the matched and
    /// liveliness statuses and get_matched_publications name it by that.
    /// Kept after the writer is unmatched, as samples it sent can still be
    /// queued; a rematch updates it. Guarded by `mu`; released with the
    /// reader.
    publication_handles: std.AutoHashMapUnmanaged(Guid, DDS.InstanceHandle_t) = .empty,
    /// `publication_handles` the other way, for `resolvePublicationGuid`: a
    /// handle given before a rematch still names its writer. Guarded by `mu`.
    publication_guids: std.AutoHashMapUnmanaged(DDS.InstanceHandle_t, Guid) = .empty,
    /// Non-coalescing per-peer match/unmatch transitions recorded under `mu`
    /// inside `onWriterMatchingCb`/`onWriterUnmatchingCb` when a listener has
    /// `on_writer_match_changed` installed, then drained onto `listeners`
    /// once `proto_reader`/`participant` locks are released.
    pending_match_events: std.ArrayListUnmanaged(PendingPeerEvent) = .empty,
    /// True while the installed `listener_ex_box` provides
    /// `on_writer_match_changed`. Avoids queueing events when unused.
    has_match_cb: std.atomic.Value(bool) = .init(false),
    /// Serializes draining `pending_match_events` with posting `ready` events
    /// onto `listeners` when a runtime group is attached, so a racing
    /// `notifyWriterProtocolReady(..., true)` never queues ahead of its
    /// `match(true)`. Never held across user callbacks or acquired inside
    /// `onWriterMatchingCb`/`onWriterUnmatchingCb`.
    match_event_mu: Mutex = .{},

    // ── Instances ─────────────────────────────────────────────────────────────
    // Guarded by `mu`.

    /// The reader's instances by key hash: their handles, and their state for
    /// view_state, get_key_value, TIME_BASED_FILTER and EXCLUSIVE ownership.
    /// RESOURCE_LIMITS `max_instances` bounds how many it holds. An instance
    /// is forgotten once it is not alive, no writer has it registered and
    /// none of its samples is cached (DDS 1.4 §2.2.3.22): `reclaim_candidates`.
    instances: InstanceRegistry = .empty,
    /// Key hashes of instances that may be forgotten once their cached
    /// samples are gone: each became not alive, or lost a writer, since.
    /// Checked as reads and takes end (`reclaimInstancesLocked`), which uses
    /// the values to mark those a cached sample still holds.
    reclaim_candidates: std.AutoArrayHashMapUnmanaged([16]u8, bool) = .empty,
    /// The not-alive instances by key hash, with when each became so, for
    /// READER_DATA_LIFECYCLE's autopurge (`purgeDueLocked`). An instance
    /// leaves it as it becomes alive, is purged or is forgotten.
    not_alive_since: std.AutoArrayHashMapUnmanaged([16]u8, NotAlive) = .empty,
    /// The type's projection of a sample to its key, set as the reader is
    /// created (`key_value.KeyProjection`) and released as it is freed; null
    /// keeps whole samples.
    key_projection: ?key_value.KeyProjection = null,
    /// A built-in reader: its instances are entities, whose handles the
    /// participant supplies (`pushBuiltinCdr`), so that the built-in topics,
    /// `ignore_*` and `get_discovered_*` agree. Resolving such a handle scans
    /// the instances.
    entity_handles: bool = false,

    /// One box for the whole object, shared across every interface view
    /// (DataReader, Entity, and ZZDDS.DataReader — see src/c_abi/extensions.zig)
    /// — see `views` below and `zidl/docs/design/binding-c-abi-identity.md`.
    c_abi: c_abi_handle.CachedCAbiHandle = .{},

    /// A collision remains ambiguous for this reader's lifetime. Unmatching
    /// either writer is not enough to clear it: an already-queued or loaned
    /// SampleInfo may still carry the shared handle and originate from that
    /// now-unmatched writer. Returning no GUID is safer than attributing such
    /// a sample to whichever colliding writer happens to remain matched.
    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        topic_desc: DDS.TopicDescription,
        subscriber: DDS.Subscriber,
        proto_reader: proto.ProtocolReader,
        qos: DDS.DataReaderQos,
        /// Installed before the reader can match anything (see
        /// `SubscriberImpl.createDataReader`); a standard listener is widened
        /// with `listenerExFromBase`.
        listener: ZZDDS.DataReaderListenerEx,
        mask: DDS.StatusMask,
        instance_handle: DDS.InstanceHandle_t,
        guid: proto.Guid,
        timer_clock: time_mod.Clock,
        /// The subscriber's PRESENTATION. Set here, before the reader can
        /// match anything: the match and data callbacks read it.
        subscriber_presentation: DDS.PresentationQosPolicy,
    ) !*Self {
        // Owns `listener` from here, installed or not: a failure drops the
        // box's hold, which releases it.
        const listener_box = try ListenerBox(ZZDDS.DataReaderListenerEx).adopt(alloc, listener);
        errdefer listener_box.releaseHold(alloc);
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .topic_desc = topic_desc,
            .subscriber = subscriber,
            .proto_reader = proto_reader,
            .qos = .{},
            .listener_ex_box = undefined,
            .listener_mask = mask,
            .has_match_cb = .init(listener.on_writer_match_changed != null),
            .instance_handle = instance_handle,
            .guid = guid,
            .status_changes = 0,
            .status_cond = null,
            .data_notifiers = .empty,
            .read_conditions = .empty,
            .pending = .empty,
            .coherent_wip = .{},
            .coherent_committed = .empty,
            .coherent_committed_ready = false,
            .mu = .{},
            .timer_clock = timer_clock,
            .last_received_ns = .init(timer_clock.nowNs()),
            .subscriber_presentation = subscriber_presentation,
            .listeners = .init(alloc, .{
                .ctx = undefined,
                .acquire = quiesceAcquireFn,
                .release = quiesceReleaseFn,
                .status = dispatchStatusFn,
                .ready = dispatchReadyFn,
            }),
        };
        self.listeners.owner.ctx = self;
        errdefer alloc.destroy(self);
        self.listener_ex_box = listener_box;
        self.qos = try qos.clone(alloc);
        errdefer self.qos.deinit(alloc);
        self.cacheChangeable();
        // Wire up StatusCondition.
        const sc = try waitset.StatusConditionImpl.init(
            alloc,
            self.toEntity(),
            getStatusFn,
        );
        self.status_cond = sc;
        // Register delivery callback with the RTPS layer. After every step
        // that can fail: the data callback pins `self` (quiesce hooks below)
        // until the protocol reader is torn down, so `self` must not be
        // destroyed by an init failure once it is registered.
        proto_reader.setDataCallback(.{
            .ctx = self,
            .on_data = onDataCb,
            .on_sample_lost = onSampleLostCb,
            .on_eoc = onEocCb,
            .on_flush = onFlushCb,
            .quiesce_acquire = quiesceAcquireFn,
            .quiesce_release = quiesceReleaseFn,
        });
        // Register writer-match callback for OWNERSHIP and LIVELINESS tracking.
        proto_reader.setWriterMatchCallback(self.writerMatchCallback());
        // Lifetime ref on the parent SubscriberImpl (dropped in
        // reallyDeinit): keeps subscriber.zig's `resolveReaderFallback`
        // from touching a SubscriberImpl freed by a racing
        // delete_subscriber. See DataWriterImpl.init's mirror.
        self.parent_pinned = !nil.isNil(subscriber) and subscriber_mod.SubscriberImpl.quiesceAcquireFn(subscriber.ptr);
        return self;
    }

    /// Drops this entity's own quiesce reference; the real teardown
    /// (`reallyDeinit`) runs immediately unless a background callback is
    /// genuinely in flight, in which case that callback's own release runs
    /// it instead once it finishes (see entity_quiesce.zig).
    pub fn deinit(self: *Self) void {
        self.listeners.close();
        self.quiesce.close();
        // Hold no entity lock here: the listener may call back into it.
        self.listeners.awaitIdle();
        self.retireHandles();
        // An outstanding loan can keep this reader allocated past its
        // factory, so the debug allocator's leak check waits for it.
        if (self.outstanding_loans.load(.acquire) != 0 and debug_gpa.owns(self.alloc)) {
            debug_gpa.retain();
            self.holds_leak_check = true;
        }
        self.topic_use.end();
        self.quiesce.beginTeardown(self, reallyDeinit);
    }

    /// This reader is being deleted, and with it every condition it still
    /// owns, even when its storage is pinned. `mu` keeps a condition deleted
    /// concurrently from being freed under this.
    ///
    /// Its own handle stays usable while it has an outstanding loan, which
    /// keeps it allocated, so a binding can still return the loan; every
    /// other operation returns ALREADY_DELETED (`deleted`). Freeing it
    /// retires the handle (`CachedCAbiHandle.free`). Only a cascade deletes
    /// a reader with a loan out: delete_datareader refuses.
    pub fn retireHandles(self: *Self) void {
        if (self.outstanding_loans.load(.acquire) == 0) self.c_abi.retire();
        if (self.status_cond) |sc| sc.c_abi.retire();
        self.mu.lock();
        defer self.mu.unlock();
        for (self.read_conditions.items) |cond| {
            const rc: *waitset.ReadConditionImpl = @ptrCast(@alignCast(cond.ptr));
            rc.retireHandle();
        }
    }

    /// Acquire/release pair for any application-facing call that touches
    /// `self` after `create_datareader()` has already handed the caller a
    /// `DDS.DataReader` -- unlike the RTPS/protocol-dispatch callbacks
    /// above (`onDataCb` et al.), which already guard themselves this way,
    /// `raw_ops.zig`'s take/read/get_key_value/lookup_instance family
    /// previously dereferenced `self` with no such guard, so a
    /// `delete_datareader()` racing a still-in-flight listener callback's
    /// own `take()` call could free `self` (including `self.mu`) out from
    /// under it -- a genuine use-after-free, not just a benign ordering
    /// quirk (found via zzdds-examples' `catchup` review: a listener that
    /// signals completion near the end of its take loop, and an
    /// independent completion path on another thread, can each believe
    /// it's safe to delete the reader while the other is still using it).
    /// `reallyDeinit` itself stays private; these two methods are the only
    /// sanctioned way for code outside this file to participate in the
    /// same quiesce protocol the internal dispatch paths already use.
    pub fn acquireQuiesce(self: *Self) bool {
        return self.quiesce.acquire();
    }
    pub fn releaseQuiesce(self: *Self) void {
        self.quiesce.release(self, reallyDeinit);
    }
    /// Another reference to a reader its caller already holds one on: it
    /// succeeds even once the reader's deletion has begun, which the held
    /// reference defers. `releaseQuiesce` ends it.
    pub fn retainQuiesce(self: *Self) void {
        std.debug.assert(self.quiesce.acquireIfAlive());
    }

    /// Ends `acquireProto`: called before the subscriber destroys
    /// `proto_reader`, which may then be freed once nothing pins it.
    pub fn closeProto(self: *Self) void {
        self.proto_mu.lock();
        defer self.proto_mu.unlock();
        self.proto_closed = true;
    }

    /// Pins `proto_reader` for a call that outlives one lock of it, such as
    /// a wait or a loan; false once the reader's deletion has begun. A
    /// `proto_reader.quiesceRelease()` unpins it.
    pub fn acquireProto(self: *Self) bool {
        self.proto_mu.lock();
        defer self.proto_mu.unlock();
        return !self.proto_closed and self.proto_reader.quiesceAcquire();
    }

    fn reallyDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.listeners.deinit();
        self.retired_listeners.deinit(self.alloc);
        self.listener_ex_box.releaseHold(self.alloc);
        if (self.status_cond) |sc| sc.deinit();
        self.c_abi.free(self.alloc);
        // No sample is processed any more: done with the key projection.
        if (self.key_projection) |kp| kp.release();
        // Tear down any ReadCondition/QueryCondition the app never explicitly
        // deleted via delete_readcondition(). Each condition's own teardown
        // detaches it from any WaitSet that still has it attached, removes
        // its data_notifiers registration, and calls back into
        // removeReadCondition() to remove itself from read_conditions — so
        // this must run before data_notifiers.deinit() and before `self` is
        // freed. Take ownership of the list and reset the field to .empty
        // first: mutating (swapRemove) the very list a `for` loop is
        // iterating over would skip or double-visit entries. Locked: this
        // reader's own quiesce reference is already down to zero by the time
        // reallyDeinit runs (see vtCreateReadCondition/vtCreateQueryCondition,
        // which hold a reference across their own tracking append, and
        // ReadConditionImpl.deinit()/QueryConditionImpl.deinit() in
        // waitset.zig, which now do the same across delete_readcondition()
        // or a direct .deinit() call), but removeReadCondition() only locks
        // this same mu, not this reader's quiesce -- so this snapshot must
        // lock it too, or the two could still corrupt read_conditions's
        // ArrayList fields concurrently.
        self.mu.lock();
        var conditions_to_free = self.read_conditions;
        self.read_conditions = .empty;
        self.mu.unlock();
        // Calls …AssumeReaderQuiescing() directly, not the public deinit():
        // this reader's quiesce reference is already down to zero here (see
        // above), so a fresh acquire would always fail, silently skipping
        // every condition's real teardown. `cond.ptr` is always a
        // *ReadConditionImpl -- QueryConditionImpl.toCondition() returns a
        // view backed by its own embedded `rc` (see owner_qc's doc comment)
        // -- so owner_qc tells us which concrete deinitAssumeReaderQuiescing
        // actually owns the allocation.
        for (conditions_to_free.items) |cond| {
            const rc: *waitset.ReadConditionImpl = @ptrCast(@alignCast(cond.ptr));
            if (rc.owner_qc) |qc| {
                qc.deinitAssumeReaderQuiescing();
            } else {
                rc.deinitAssumeReaderQuiescing();
            }
        }
        conditions_to_free.deinit(self.alloc);
        self.data_notifiers.deinit(self.alloc);
        // Drain pending queues (including coherent buffers).
        for (self.pending.items) |p| p.quiesce.beginTeardown(p, PendingChange.reallyFree);
        self.pending.deinit(self.alloc);
        // check-then-teardown (checkDeletePrecondition) already guarantees
        // outstanding_loans == 0 (so loan_table is empty) by the time we get
        // here -- this only frees the hashmap's own backing allocation.
        self.loan_table.deinit(self.alloc);
        self.loan_holds.deinit(self.alloc);
        var wip_it = self.coherent_wip.valueIterator();
        while (wip_it.next()) |v| {
            for (v.samples.items) |p| p.deinit();
            v.samples.deinit(self.alloc);
        }
        self.coherent_wip.deinit(self.alloc);
        self.coherent_writers.deinit(self.alloc);
        for (self.coherent_committed.items) |*cs| cs.deinit(self.alloc);
        self.coherent_committed.deinit(self.alloc);
        self.writer_strengths.deinit(self.alloc);
        self.writer_liveliness.deinit(self.alloc);
        self.writer_lifespans.deinit(self.alloc);
        {
            var wi_it = self.writer_instances.valueIterator();
            while (wi_it.next()) |inner| inner.deinit(self.alloc);
        }
        self.writer_instances.deinit(self.alloc);
        self.publication_handles.deinit(self.alloc);
        self.publication_guids.deinit(self.alloc);
        self.pending_match_events.deinit(self.alloc);
        self.deinitInstances(self.alloc);
        self.qos.deinit(self.alloc);
        // NOTE: proto_reader lifecycle is owned by the participant (via
        // subDestroyProtoReader callback), not by DataReaderImpl.
        const pinned = self.parent_pinned;
        const subscriber = self.subscriber;
        const topic_use = self.topic_use;
        const holds_leak_check = self.holds_leak_check;
        if (self.get_field_fn) |getter| if (getter.release) |release| release(getter.ctx);
        self.alloc.destroy(self);
        topic_use.release();
        if (pinned) subscriber_mod.SubscriberImpl.quiesceReleaseFn(subscriber.ptr);
        if (holds_leak_check) debug_gpa.release();
    }

    /// Free the instances and what they hold.
    fn deinitInstances(self: *Self, alloc: std.mem.Allocator) void {
        var it = self.instances.iterator();
        while (it.next()) |e| if (e.value.key) |kv| alloc.free(kv.payload);
        self.instances.deinit(alloc);
        self.reclaim_candidates.deinit(alloc);
        self.not_alive_since.deinit(alloc);
    }

    /// The instance with `key_hash`, registering it if it is new:
    /// OutOfHandles for a new one beyond RESOURCE_LIMITS `max_instances`.
    /// `entity_handle` is the handle of a built-in reader's instance. The
    /// pointer is valid until the next registration or reclamation. Must be
    /// called with `mu` held.
    fn instanceForKeyLocked(self: *Self, key_hash: [16]u8, entity_handle: DDS.InstanceHandle_t) error{ OutOfMemory, OutOfHandles }!*InstanceEntry {
        const max = self.qos.resource_limits.max_instances;
        self.instances.limit = if (max > 0) @min(@as(u32, @intCast(max)), handle_registry.MAX_ENTRIES) else handle_registry.MAX_ENTRIES;
        const r = try self.instances.getOrPut(self.alloc, key_hash);
        if (!r.found_existing) r.value.* = .{ .handle = r.handle };
        // An entity's handle can change: a lost entity's is freed, and the
        // entity has a new one if it is discovered again.
        if (self.entity_handles) r.value.handle = entity_handle;
        return r.value;
    }

    /// The instance `handle` names, or null. Must be called with `mu` held.
    fn instanceOfHandleLocked(self: *Self, handle: DDS.InstanceHandle_t) ?*InstanceEntry {
        if (!self.entity_handles) return self.instances.get(handle);
        if (handle == DDS.HANDLE_NIL) return null;
        var it = self.instances.iterator();
        while (it.next()) |e| if (e.value.handle == handle) return e.value;
        return null;
    }

    /// Marks the instance with `key_hash` to be forgotten once nothing holds
    /// it (`reclaimInstancesLocked`): it became not alive, or a writer
    /// unregistered it or was lost. Out of memory, the instance is kept.
    /// With `mu` held.
    fn markReclaimCandidateLocked(self: *Self, key_hash: [16]u8) void {
        self.reclaim_candidates.put(self.alloc, key_hash, false) catch {};
    }

    fn markCandidateHeldLocked(self: *Self, key_hash: [16]u8) void {
        if (self.reclaim_candidates.getPtr(key_hash)) |held| held.* = true;
    }

    /// Whether a matched writer has the instance `handle` names registered:
    /// it wrote the instance alive and has neither unregistered it nor been
    /// lost. With `mu` held.
    fn instanceHasWriterLocked(self: *Self, handle: DDS.InstanceHandle_t) bool {
        var it = self.writer_instances.valueIterator();
        while (it.next()) |set| if (set.contains(handle)) return true;
        return false;
    }

    /// Forgets each candidate instance that is not alive, that no writer has
    /// registered and that has no cached sample, queued or in a coherent set
    /// (DDS 1.4 §2.2.3.22). Its handle then names nothing, and a later sample
    /// of its key starts a new instance, NEW, with generation counts of 0. A
    /// candidate a cached sample holds stays one; one that is alive again or
    /// still registered is dropped, and marked again when that changes. Run
    /// with `mu` held as a read or take ends, after its samples' ranks are
    /// set from their instances.
    fn reclaimInstancesLocked(self: *Self) void {
        if (self.reclaim_candidates.count() == 0) return;
        @memset(self.reclaim_candidates.values(), false);
        for (self.pending.items) |pc| self.markCandidateHeldLocked(pc.key_hash);
        for (self.loan_holds.keys()) |key_hash| self.markCandidateHeldLocked(key_hash);
        var wip_it = self.coherent_wip.valueIterator();
        while (wip_it.next()) |wip| for (wip.samples.items) |pc| self.markCandidateHeldLocked(pc.key_hash);
        for (self.coherent_committed.items) |cs| for (cs.samples.items) |pc| self.markCandidateHeldLocked(pc.key_hash);
        // Downwards, as removing one moves the last into its place.
        var i = self.reclaim_candidates.count();
        while (i > 0) {
            i -= 1;
            if (self.reclaim_candidates.values()[i]) continue;
            const key_hash = self.reclaim_candidates.keys()[i];
            self.reclaim_candidates.swapRemoveAt(i);
            const handle = self.instances.handleOfKey(key_hash) orelse continue;
            const entry = self.instances.get(handle).?;
            if (entry.instance_state == DDS.ALIVE_INSTANCE_STATE) continue;
            if (self.instanceHasWriterLocked(entry.handle)) continue;
            const removed = self.instances.remove(handle).?;
            if (removed.key) |kv| self.alloc.free(kv.payload);
            _ = self.not_alive_since.swapRemove(key_hash);
        }
    }

    /// Applies a change of `kind` to `entry`, the instance with `key_hash`,
    /// and notes when it becomes not alive, for autopurge. With `mu` held.
    fn applyChangeLocked(self: *Self, entry: *InstanceEntry, key_hash: [16]u8, kind: history_mod.ChangeKind) InstanceEntry.States {
        const states = entry.applyChange(kind);
        if (states.instance_state == DDS.ALIVE_INSTANCE_STATE) {
            _ = self.not_alive_since.swapRemove(key_hash);
            return states;
        }
        // Out of memory, the instance is never purged.
        const r = self.not_alive_since.getOrPut(self.alloc, key_hash) catch return states;
        if (r.found_existing and r.value_ptr.state == states.instance_state) {
            // Overdue already: this change's sample goes at the next check.
            if (r.value_ptr.held) self.releasePurgeHoldLocked(r.value_ptr);
            return states;
        }
        r.value_ptr.* = .{ .state = states.instance_state, .since_ns = self.timer_clock.nowNs() };
        if (self.autopurgeNs(states.instance_state) > 0) self.timersChanged();
        return states;
    }

    /// Times a held instance's purge again: it is overdue, so the next check
    /// purges it. With `mu` held.
    fn releasePurgeHoldLocked(self: *Self, na: *NotAlive) void {
        na.held = false;
        self.timersChanged();
    }

    /// Whether a coherent set, in progress or awaiting `begin_access`, holds
    /// a sample of the instance with `key_hash`. With `mu` held.
    fn coherentSetHoldsLocked(self: *Self, key_hash: [16]u8) bool {
        var wip_it = self.coherent_wip.valueIterator();
        while (wip_it.next()) |wip| for (wip.samples.items) |pc| {
            if (std.mem.eql(u8, &pc.key_hash, &key_hash)) return true;
        };
        for (self.coherent_committed.items) |cs| for (cs.samples.items) |pc| {
            if (std.mem.eql(u8, &pc.key_hash, &key_hash)) return true;
        };
        return false;
    }

    /// Coherent samples are dropped before reaching the cache: an instance
    /// whose purge they held is due at the next check, and each of theirs
    /// may now be forgotten (`reclaimInstancesLocked`, as a read or take
    /// ends or a purge runs). Call before freeing them, with `mu` held.
    fn coherentSamplesDroppedLocked(self: *Self, samples: []const PendingChange) void {
        for (samples) |pc| {
            self.markReclaimCandidateLocked(pc.key_hash);
            if (self.not_alive_since.getPtr(pc.key_hash)) |na| if (na.held) self.releasePurgeHoldLocked(na);
        }
    }

    /// The autopurge delay in ns for an instance in `state`, 0 for never.
    fn autopurgeNs(self: *Self, state: DDS.InstanceStateKind) i64 {
        return if (state == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE)
            self.autopurge_disposed_ns.load(.monotonic)
        else
            self.autopurge_nowriter_ns.load(.monotonic);
    }

    /// READER_DATA_LIFECYCLE (DDS 1.4 §2.2.3.22): drops the queued samples,
    /// read or not, of each instance that has been NOT_ALIVE_NO_WRITERS or
    /// NOT_ALIVE_DISPOSED for its state's autopurge delay, then forgets the
    /// instance unless a writer still has it registered or a coherent set
    /// still holds a sample of it (`reclaimInstancesLocked`). An instance a
    /// coherent set holds samples of stays due, `held`, and is purged again
    /// once they reach the cache. Run from the timer check with `mu` held.
    fn purgeDueLocked(self: *Self, now_ns: i64) void {
        if (self.autopurge_nowriter_ns.load(.monotonic) == 0 and
            self.autopurge_disposed_ns.load(.monotonic) == 0) return;
        var purged = false;
        // Downwards, as removing one moves the last into its place.
        var i = self.not_alive_since.count();
        while (i > 0) {
            i -= 1;
            const na = &self.not_alive_since.values()[i];
            if (na.held) continue;
            const delay = self.autopurgeNs(na.state);
            if (delay == 0 or now_ns - na.since_ns < delay) continue;
            const key_hash = self.not_alive_since.keys()[i];
            if (self.coherentSetHoldsLocked(key_hash)) {
                na.held = true;
            } else {
                self.not_alive_since.swapRemoveAt(i);
            }
            // The samples begin_access() ordered, and only those, stay before
            // the watermark: it drops by as many as go from before it.
            const window = self.ordered_access_watermark;
            var purged_in_window: usize = 0;
            var kept: usize = 0;
            for (self.pending.items, 0..) |pc, j| {
                if (std.mem.eql(u8, &pc.key_hash, &key_hash)) {
                    pc.quiesce.beginTeardown(pc, PendingChange.reallyFree);
                    if (window) |wm| if (j < wm) {
                        purged_in_window += 1;
                    };
                } else {
                    self.pending.items[kept] = pc;
                    kept += 1;
                }
            }
            self.pending.shrinkRetainingCapacity(kept);
            if (self.ordered_access_watermark) |*wm| wm.* -= purged_in_window;
            self.markReclaimCandidateLocked(key_hash);
            purged = true;
        }
        if (purged) self.reclaimInstancesLocked();
    }

    /// When the next not-alive instance is due to be purged, or null.
    /// With `mu` held.
    fn nextPurgeDueLocked(self: *Self) ?i64 {
        if (self.autopurge_nowriter_ns.load(.monotonic) == 0 and
            self.autopurge_disposed_ns.load(.monotonic) == 0) return null;
        var next: ?i64 = null;
        for (self.not_alive_since.values()) |na| {
            if (na.held) continue;
            const delay = self.autopurgeNs(na.state);
            if (delay == 0) continue;
            const due = na.since_ns + delay;
            next = if (next) |n| @min(n, due) else due;
        }
        return next;
    }

    /// Gives the instance its key from this change if it has none yet: an
    /// alive sample's, projected when the type has a projection, or a
    /// dispose's or unregister's key-only CDR. Run under `mu`, as the content
    /// filter's field reads are; it projects once per instance.
    fn storeKeyIfNeeded(self: *Self, entry: *InstanceEntry, kind: history_mod.ChangeKind, data: []const u8) void {
        if (entry.key != null) return;
        entry.key = if (kind == .alive)
            KeyValue.ofSample(self.key_projection, self.alloc, data)
        else
            KeyValue.ofKey(self.alloc, data);
    }

    /// Inject a CDR sample of the keyless instance directly, bypassing the
    /// RTPS layer. `cdr` is borrowed; it is copied internally.
    pub fn pushCdr(self: *Self, cdr: []const u8) void {
        self.pushBuiltinCdr(cdr, std.mem.zeroes([16]u8), DDS.HANDLE_NIL, .alive);
    }

    /// Inject a keyed built-in-topic sample or lifecycle change directly.
    /// `cdr` is copied for alive samples and ignored for non-alive changes.
    /// `entity_handle` is the handle of the entity the sample describes, for
    /// a built-in reader (`entity_handles`); other readers ignore it.
    pub fn pushBuiltinCdr(
        self: *Self,
        cdr: []const u8,
        key_hash: [16]u8,
        entity_handle: DDS.InstanceHandle_t,
        kind: history_mod.ChangeKind,
    ) void {
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        const copy = self.alloc.dupe(u8, if (kind == .alive) cdr else &.{}) catch return;
        self.mu.lock();
        const entry = self.instanceForKeyLocked(key_hash, entity_handle) catch {
            self.mu.unlock();
            self.alloc.free(copy);
            return;
        };
        if (kind != .alive) self.markReclaimCandidateLocked(key_hash);
        const states = self.applyChangeLocked(entry, key_hash, kind);
        const info = DDS.SampleInfo{
            .sample_state = DDS.NOT_READ_SAMPLE_STATE,
            .view_state = states.view,
            .instance_state = states.instance_state,
            .instance_handle = entry.handle,
            .valid_data = kind == .alive,
            .disposed_generation_count = states.disposed_generation_count,
            .no_writers_generation_count = states.no_writers_generation_count,
        };
        const max = self.qos.resource_limits.max_samples;
        if (max > 0 and self.pending.items.len >= @as(usize, @intCast(max))) {
            self.mu.unlock();
            self.alloc.free(copy);
            return;
        }
        const pc = self.alloc.create(PendingChange) catch {
            self.mu.unlock();
            self.alloc.free(copy);
            return;
        };
        pc.* = .{ .data = copy, .alloc = self.alloc, .info = info, .key_hash = key_hash };
        self.appendPendingLocked(pc) catch {
            self.mu.unlock();
            self.alloc.destroy(pc);
            self.alloc.free(copy);
            return;
        };
        self.markDataAvailableLocked();
        for (self.data_notifiers.items) |n| n.on_data(n.ctx);
        self.mu.unlock();
        self.last_received_ns.store(self.timer_clock.nowNs(), .monotonic);
        self.raise(DDS.DATA_AVAILABLE_STATUS);
    }

    // ── Data delivery ─────────────────────────────────────────────────────────

    /// Record that `guid` has instance `ih` registered: it wrote or disposed
    /// it. Must be called with `mu` held. Used by onWriterUnmatchingCb and
    /// instance reclamation.
    fn trackWriterInstanceLocked(self: *Self, guid: Guid, ih: DDS.InstanceHandle_t) void {
        const gop = self.writer_instances.getOrPut(self.alloc, guid) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        gop.value_ptr.put(self.alloc, ih, {}) catch {};
    }

    /// Record that the writer of `change`, accepted, unregistered instance
    /// `ih`, if it is an unregister. With `mu` held.
    fn untrackIfUnregisterLocked(self: *Self, change: *const history_mod.CacheChange, ih: DDS.InstanceHandle_t) void {
        if (!change.kind.unregisters()) return;
        if (self.writer_instances.getPtr(change.writer_guid)) |set| _ = set.remove(ih);
    }

    /// Records the handle the participant gave the writer `guid` at its
    /// match. Out of memory, the writer is named HANDLE_NIL. With `mu` held.
    fn rememberPublicationLocked(self: *Self, guid: Guid, handle: DDS.InstanceHandle_t) void {
        self.publication_handles.put(self.alloc, guid, handle) catch return;
        if (handle != DDS.HANDLE_NIL) self.publication_guids.put(self.alloc, handle, guid) catch {};
    }

    /// The handle of `guid`, a writer matched now or before. With `mu` held.
    fn publicationHandleLocked(self: *Self, guid: Guid) DDS.InstanceHandle_t {
        return self.publication_handles.get(guid) orelse DDS.HANDLE_NIL;
    }

    /// `publicationHandleLocked`, taking `mu`.
    fn publicationHandle(self: *Self, guid: Guid) DDS.InstanceHandle_t {
        self.mu.lock();
        defer self.mu.unlock();
        return self.publicationHandleLocked(guid);
    }

    /// The writer `handle` names, matched now or before.
    pub fn resolvePublicationGuid(self: *Self, handle: DDS.InstanceHandle_t) ?Guid {
        self.mu.lock();
        defer self.mu.unlock();
        return self.publication_guids.get(handle);
    }

    fn deferListener(self: *Self, status: DDS.StatusMask) void {
        _ = self.pending_listeners.fetchOr(status, .acq_rel);
    }

    /// The protocol reader's on_flush: dispatches the listeners the data
    /// callbacks deferred (see `pending_listeners`), with no lock held.
    fn onFlushCb(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        const pending = self.pending_listeners.swap(0, .acq_rel);
        // The rejection was counted when the data callback deferred it.
        if (pending & DDS.SAMPLE_REJECTED_STATUS != 0) self.raise(DDS.SAMPLE_REJECTED_STATUS);
        if (pending & DDS.DATA_AVAILABLE_STATUS != 0) self.raise(DDS.DATA_AVAILABLE_STATUS);
    }

    fn dispatchSampleRejected(self: *Self) void {
        // Resolved first, then claimed under `mu` -- see resolveListener.
        const target = self.resolveListener("on_sample_rejected", DDS.SAMPLE_REJECTED_STATUS);
        defer if (target) |t| t.release();
        self.mu.lock();
        const status = DDS.SampleRejectedStatus{
            .total_count = self.sample_rejected_total,
            .total_count_change = self.sample_rejected_total_change,
            .last_reason = self.sample_rejected_last_reason,
            .last_instance_handle = self.sample_rejected_last_handle,
        };
        const claimed = self.claimStatusLocked(DDS.SAMPLE_REJECTED_STATUS, target != null);
        if (claimed) self.sample_rejected_total_change = 0;
        self.mu.unlock();
        if (claimed) target.?.invoke(vtable.get_c_abi_handle(self), .{&status});
    }

    /// Matches the DataCallback.on_eoc function pointer signature.  Called by
    /// reader_sm, in SN order, when an end-of-coherent-set marker arrives (an
    /// alive DATA without a payload): ends the writer's coherent set without
    /// adding a sample.
    fn onEocCb(ctx: *anyopaque, change: *const history_mod.CacheChange) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        if (!self.subscriber_presentation.coherent_access) return;
        self.mu.lock();
        const queued = self.trackCoherentLocked(change, true);
        self.mu.unlock();
        if (queued) {
            if (self.status_cond) |sc| sc.notifyWakeup();
            self.deferListener(DDS.DATA_AVAILABLE_STATUS);
        }
    }

    /// Unlocks `mu` and frees `copy` for a sample onDataCb leaves out
    /// (ownership, time or content filter, resource limits, OOM), notifying
    /// if tracking it queued a coherent set. Returns `how`, for onDataCb to
    /// return.
    fn dropSampleUnlock(self: *Self, copy: Held, coherent_queued: bool, how: history_mod.Delivery) history_mod.Delivery {
        defer if (coherent_queued) {
            if (self.status_cond) |sc| sc.notifyWakeup();
            self.deferListener(DDS.DATA_AVAILABLE_STATUS);
        };
        self.mu.unlock();
        copy.free(self.alloc);
        return how;
    }

    /// Counts a sample RESOURCE_LIMITS rejects for `reason`, then drops it as
    /// `dropSampleUnlock` does and raises on_sample_rejected. `ih` is its
    /// instance, or HANDLE_NIL for one the reader had no room to register.
    fn rejectSampleUnlock(self: *Self, reason: DDS.SampleRejectedStatusKind, ih: DDS.InstanceHandle_t, copy: Held, coherent_queued: bool) history_mod.Delivery {
        self.sample_rejected_total += 1;
        self.sample_rejected_total_change += 1;
        self.sample_rejected_last_reason = reason;
        self.sample_rejected_last_handle = ih;
        self.status_changes |= DDS.SAMPLE_REJECTED_STATUS;
        self.mu.unlock();
        copy.free(self.alloc);
        if (self.status_cond) |sc| sc.notifyWakeup();
        self.deferListener(DDS.SAMPLE_REJECTED_STATUS);
        if (coherent_queued) self.deferListener(DDS.DATA_AVAILABLE_STATUS);
        return .dropped;
    }

    /// Matches the DataCallback.on_data function pointer signature.
    /// Must not block; must not call back into the ProtocolReader.
    /// Returns what it did with the change: a dropped one fails the history
    /// owed with it (wait_for_historical_data).
    fn onDataCb(ctx: *anyopaque, incoming: *const history_mod.CacheChange) history_mod.Delivery {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return .dropped;
        defer self.quiesce.release(self, reallyDeinit);

        const copy = Held.of(self.alloc, incoming) catch return .dropped;
        self.mu.lock();

        // A change reassembled without PID_KEY_HASH is hashed from its
        // payload, as the participant hashes a DATA's (resolveKeyHash).
        var resolved = incoming.*;
        if (resolved.key_hash_absent) if (self.key_hashers.hash(resolved.kind, resolved.data)) |kh| {
            resolved.key_hash = kh;
        };
        const change: *const history_mod.CacheChange = &resolved;

        // COHERENT SETS: a sample counts toward its writer's set arriving
        // complete even if a filter below drops it -- RTPS 2.5 §8.7.6 leaves
        // samples filtered by content or time out of what the reader must
        // receive -- and a sample of a new set, or outside any set, ends the
        // writer's previous one.  So track it before filtering.
        const coherent_queued = self.subscriber_presentation.coherent_access and
            self.trackCoherentLocked(change, false);

        // The sample's instance, registered by its first sample even if a
        // filter below drops it: ownership and writer tracking need it. A
        // sample of a new instance beyond RESOURCE_LIMITS `max_instances` is
        // rejected, and one the reader has no memory to register dropped.
        const entry = self.instanceForKeyLocked(change.key_hash, DDS.HANDLE_NIL) catch |err| switch (err) {
            error.OutOfHandles => return self.rejectSampleUnlock(.REJECTED_BY_INSTANCE_LIMIT, DDS.HANDLE_NIL, copy, coherent_queued),
            error.OutOfMemory => return self.dropSampleUnlock(copy, coherent_queued, .dropped),
        };
        const ih = entry.handle;

        // Track writer→instance before any filter so that ownership-dropped writes
        // still mark the instance as covered (prevents spurious NOT_ALIVE_NO_WRITERS
        // when the owner leaves but another writer is still publishing to the instance).
        // A writer that disposes an instance has it registered too, so a reader
        // that hears of it first by a dispose keeps it. An unregister ends the
        // registration once its sample is accepted (`untrackIfUnregisterLocked`),
        // so one that is rejected leaves the instance as it was. A not-alive
        // instance may be forgotten once nothing holds it.
        if (!change.kind.unregisters()) trackWriterInstanceLocked(self, change.writer_guid, ih);
        if (change.kind != .alive) self.markReclaimCandidateLocked(change.key_hash);

        // OWNERSHIP: per-instance exclusive ownership check.
        // A writer owns an instance if it is the highest-strength writer that has
        // written to that instance.  Different instances are independently owned,
        // so a lower-strength writer that publishes a distinct instance is never
        // blocked by a higher-strength writer on a different instance.
        if (self.qos.ownership.kind == .EXCLUSIVE_OWNERSHIP_QOS) {
            const incoming_strength = self.writer_strengths.get(change.writer_guid) orelse 0;
            const accepted = blk: {
                if (entry.owner) |owner| {
                    if (owner.eql(change.writer_guid)) {
                        // Same writer — always accept.
                        break :blk true;
                    } else if (incoming_strength > (self.writer_strengths.get(owner) orelse 0)) {
                        // Higher strength — take ownership of this instance.
                        entry.owner = change.writer_guid;
                        break :blk true;
                    } else {
                        // Lower or equal strength from a different writer — drop.
                        break :blk false;
                    }
                } else {
                    // No owner yet for this instance — first writer claims it.
                    entry.owner = change.writer_guid;
                    break :blk true;
                }
            };
            if (!accepted) {
                // A writer that does not own the instance still ends its
                // registration by unregistering; only its sample is hidden.
                self.untrackIfUnregisterLocked(change, ih);
                return self.dropSampleUnlock(copy, coherent_queued, .filtered);
            }
        }

        // TIME_BASED_FILTER: suppress alive samples whose source timestamp is within
        // minimum_separation of the last accepted sample for this instance.
        // Lifecycle changes (dispose/unregister) bypass TBF: suppressing them would
        // leave instance state stuck as ALIVE and its window and owner set.
        // The window is updated only after a successful append (below), so a sample
        // rejected by CFT, resource-limits, or OOM does not advance it.
        const sep_ns = self.tbf_ns.load(.monotonic);
        const tbf_active = change.kind == .alive and sep_ns != 0;
        const tbf_src_ns: ?i64 = if (tbf_active and !change.source_timestamp.isInvalid())
            change.source_timestamp.toTime().toNs()
        else
            null;
        const tbf_recv_ns: i64 = if (tbf_active) self.timer_clock.nowNs() else 0;
        if (tbf_active) {
            if (entry.tbf_last_recv_ns) |last_recv| {
                const elapsed_ns = if (tbf_src_ns != null and entry.tbf_last_ns != null)
                    tbf_src_ns.? - entry.tbf_last_ns.?
                else
                    tbf_recv_ns - last_recv;
                if (elapsed_ns < sep_ns) return self.dropSampleUnlock(copy, coherent_queued, .filtered);
            }
        }

        // CONTENT_FILTER: only alive samples are filtered. Lifecycle changes
        // (dispose/unregister) must pass through regardless of the expression so
        // that the subscriber's instance state machine stays consistent and the
        // per-instance window and owner cleanup below is reached.
        if (self.cft_filter) |*cft| {
            if (change.kind == .alive and !cft.matches(change.data))
                return self.dropSampleUnlock(copy, coherent_queued, .filtered);
        }

        // COHERENT SET BUFFERING: a sample of a coherent set waits in its
        // writer's WIP entry (started by trackCoherentLocked above) until the
        // set ends, then for Subscriber.begin_access() to expose it.
        if (self.subscriber_presentation.coherent_access and
            change.coherent_set_sn != null)
        {
            // Absent only if starting the set ran out of memory; then the set
            // is incomplete anyway.
            const wip = self.coherent_wip.getPtr(change.writer_guid) orelse
                return self.dropSampleUnlock(copy, coherent_queued, .dropped);
            const states = self.applyChangeLocked(entry, change.key_hash, change.kind);
            self.storeKeyIfNeeded(entry, change.kind, copy.data);
            const src_time = change.source_timestamp.toTime();
            const coh_expiry: ?i64 = if (change.kind == .alive)
                // Prefer this sample's own PID_LIFESPAN inline QoS (RTPS §8.7.2 Table
                // 8.85) over the SEDP-discovered default — inline QoS takes effect
                // immediately and reflects the writer's QoS at the time this sample
                // was written, which may differ from what discovery last announced.
                if (change.inline_lifespan_ns orelse self.writer_lifespans.get(change.writer_guid)) |ls_ns|
                    lifespanExpiryNs(change.source_timestamp, ls_ns, time_mod.Time.now(), time_mod.nanoTimestamp())
                else
                    null
            else
                null;
            const pc = PendingChange{
                .data = copy.data,
                .owner = copy.owner,
                .alloc = self.alloc,
                .info = .{
                    .sample_state = DDS.NOT_READ_SAMPLE_STATE,
                    .view_state = states.view,
                    .instance_state = states.instance_state,
                    .source_timestamp = .{ .sec = src_time.sec, .nanosec = src_time.nanosec },
                    .instance_handle = ih,
                    .publication_handle = self.publicationHandleLocked(change.writer_guid),
                    .valid_data = change.kind == .alive,
                    .disposed_generation_count = states.disposed_generation_count,
                    .no_writers_generation_count = states.no_writers_generation_count,
                },
                .group_seq_num = change.group_seq_num,
                .expiry_ns = coh_expiry,
                .key_hash = change.key_hash,
            };
            if (tbf_active) {
                entry.tbf_last_ns = tbf_src_ns;
                entry.tbf_last_recv_ns = tbf_recv_ns;
            }
            if (change.kind != .alive) {
                entry.tbf_last_ns = null;
                entry.tbf_last_recv_ns = null;
                entry.owner = null;
            }
            wip.samples.append(self.alloc, pc) catch {
                // The set can no longer arrive complete.
                wip.intact = false;
                return self.dropSampleUnlock(copy, coherent_queued, .dropped);
            };
            self.untrackIfUnregisterLocked(change, ih);
            self.mu.unlock();
            self.last_received_ns.store(self.timer_clock.nowNs(), .monotonic);
            if (coherent_queued) {
                if (self.status_cond) |sc| sc.notifyWakeup();
                self.deferListener(DDS.DATA_AVAILABLE_STATUS);
            }
            return .kept;
        }

        // KEEP_LAST: if history depth is limited, evict the oldest pending sample
        // for this instance when the per-instance count reaches depth.  This is a
        // silent replacement, not a rejection — on_sample_rejected is NOT fired.
        if (self.qos.history.kind == .KEEP_LAST_HISTORY_QOS) {
            const depth: usize = @intCast(@max(1, self.qos.history.depth));
            var instance_count: usize = 0;
            for (self.pending.items) |pc| {
                if (pc.info.instance_handle == ih) instance_count += 1;
            }
            if (instance_count >= depth) {
                // Remove oldest pending sample for this instance.
                var i: usize = 0;
                while (i < self.pending.items.len) : (i += 1) {
                    if (self.pending.items[i].info.instance_handle == ih) {
                        const evicted = self.pending.orderedRemove(i);
                        evicted.quiesce.beginTeardown(evicted, PendingChange.reallyFree);
                        // One from the ordered window shrinks it: the
                        // replacement arrived after begin_access.
                        if (self.ordered_access_watermark) |*wm| if (i < wm.*) {
                            wm.* -= 1;
                        };
                        break;
                    }
                }
            }
        }

        // RESOURCE_LIMITS: the per-instance and total sample limits, in that
        // order; max_instances was checked as the instance was registered.
        // Rejection is notified via on_sample_rejected; sample is dropped.
        //
        // Ordering invariant: KEEP_LAST eviction above must run first.  The
        // two axes cannot produce a silent loss after that eviction:
        //   max_samples_per_instance — post-eviction per-instance count is depth-1;
        //                     the spec QoS consistency rule (depth ≤ max_samples_per_instance)
        //                     guarantees depth-1 < max_samples_per_instance.
        //   max_samples     — eviction removes 1, addition adds 1; net zero, so
        //                     the total never exceeds the pre-eviction level.
        const rl = self.qos.resource_limits;
        const reject_reason: ?DDS.SampleRejectedStatusKind = blk: {
            if (rl.max_samples_per_instance > 0) {
                var count: usize = 0;
                for (self.pending.items) |pc| {
                    if (pc.info.instance_handle == ih) count += 1;
                }
                if (count >= @as(usize, @intCast(rl.max_samples_per_instance)))
                    break :blk .REJECTED_BY_SAMPLES_PER_INSTANCE_LIMIT;
            }
            if (rl.max_samples > 0 and
                self.pending.items.len >= @as(usize, @intCast(rl.max_samples)))
                break :blk .REJECTED_BY_SAMPLES_LIMIT;
            break :blk null;
        };
        if (reject_reason) |reason| return self.rejectSampleUnlock(reason, ih, copy, coherent_queued);

        // Build SampleInfo from the CacheChange.
        const states = self.applyChangeLocked(entry, change.key_hash, change.kind);
        self.storeKeyIfNeeded(entry, change.kind, copy.data);
        const src_time = change.source_timestamp.toTime();
        const expiry: ?i64 = if (change.kind == .alive)
            // See the coherent-set branch above: inline PID_LIFESPAN takes
            // precedence over the SEDP-discovered default when present.
            if (change.inline_lifespan_ns orelse self.writer_lifespans.get(change.writer_guid)) |ls_ns|
                lifespanExpiryNs(change.source_timestamp, ls_ns, time_mod.Time.now(), time_mod.nanoTimestamp())
            else
                null
        else
            null;
        const pc = self.alloc.create(PendingChange) catch return self.dropSampleUnlock(copy, coherent_queued, .dropped);
        pc.* = .{
            .data = copy.data,
            .owner = copy.owner,
            .alloc = self.alloc,
            .info = .{
                .sample_state = DDS.NOT_READ_SAMPLE_STATE,
                .view_state = states.view,
                .instance_state = states.instance_state,
                .source_timestamp = .{ .sec = src_time.sec, .nanosec = src_time.nanosec },
                .instance_handle = ih,
                .publication_handle = self.publicationHandleLocked(change.writer_guid),
                .valid_data = change.kind == .alive,
                .disposed_generation_count = states.disposed_generation_count,
                .no_writers_generation_count = states.no_writers_generation_count,
            },
            .group_seq_num = change.group_seq_num,
            .expiry_ns = expiry,
            .key_hash = change.key_hash,
        };

        self.appendPendingLocked(pc) catch {
            self.alloc.destroy(pc);
            return self.dropSampleUnlock(copy, coherent_queued, .dropped);
        };
        self.untrackIfUnregisterLocked(change, ih);
        // Stamp the TBF window now that the sample is committed to pending.
        if (tbf_active) {
            entry.tbf_last_ns = tbf_src_ns;
            entry.tbf_last_recv_ns = tbf_recv_ns;
        }
        // Instance going non-alive: release its window and owner.
        if (change.kind != .alive) {
            entry.tbf_last_ns = null;
            entry.tbf_last_recv_ns = null;
            entry.owner = null;
        }
        self.markDataAvailableLocked();
        // Wake any ReadCondition WaitSets while mu is held (safe: wakeNotify
        // only acquires WaitSet.cv_mu, never reader.mu).
        for (self.data_notifiers.items) |n| n.on_data(n.ctx);
        self.mu.unlock();
        self.last_received_ns.store(self.timer_clock.nowNs(), .monotonic);

        // Wake StatusCondition WaitSets (after releasing mu).
        if (self.status_cond) |sc| sc.notifyWakeup();

        // Fire listener if registered for DATA_AVAILABLE.
        self.deferListener(DDS.DATA_AVAILABLE_STATUS);
        return .kept;
    }

    // ── Coherent sets (RTPS 2.5 §8.7.6) ───────────────────────────────────────
    //
    // A writer's coherent set is complete when every SN from its first sample
    // up to the change that ends it arrived: a sample of the next set, a sample
    // outside any set, or an end marker.  A sample the reader drops itself
    // (ownership, time or content filter, resource limits) still arrived.  An
    // incomplete set is discarded (§8.7.6), including the partial first set of
    // a reader that matched in the middle of it.

    fn coherentWriterLocked(self: *Self, writer: Guid) ?*CoherentWriter {
        const gop = self.coherent_writers.getOrPut(self.alloc, writer) catch return null;
        if (!gop.found_existing) gop.value_ptr.* = .{
            // Until onWriterMatchingCb says which publisher: the participant.
            .publisher = .{ .prefix = writer.prefix, .entity_id = std.mem.zeroes(proto.EntityId) },
            .last_progress_ns = time_mod.nanoTimestamp(),
        };
        return gop.value_ptr;
    }

    /// Track one change from a writer, for a subscriber with coherent_access:
    /// a sample, in a set or not, or (`is_marker`) an end-of-coherent-set
    /// marker.  Ends the writer's set when the change does and starts the next
    /// one for a sample of a new set.  Returns whether a complete set was
    /// queued for begin_access.
    fn trackCoherentLocked(self: *Self, change: *const history_mod.CacheChange, is_marker: bool) bool {
        const writer = change.writer_guid;
        const sn = change.sequence_number;
        const cw = self.coherentWriterLocked(writer) orelse return false;
        // An SN went missing right before this one: it is not the next SN, or,
        // for the first change received from the writer, not its first SN.
        const gap_before = if (cw.next_sn) |next| sn != next else sn != 1;
        cw.next_sn = sn + 1;
        const group_cs = change.group_coherent_sn;
        const now = time_mod.nanoTimestamp();
        const wip_cs: ?history_mod.SequenceNumber = if (self.coherent_wip.getPtr(writer)) |w| w.cs else null;

        if (!is_marker) if (change.coherent_set_sn) |cs| {
            if (wip_cs == cs) {
                if (gap_before) self.coherent_wip.getPtr(writer).?.intact = false;
                cw.last_progress_ns = now;
                return false;
            }
            // A sample of a new set ends the writer's previous one.  With no
            // set in progress, an SN missing before this one may have been
            // part of an earlier group set.
            var queued = false;
            if (wip_cs != null) {
                queued = self.endCoherentWipLocked(writer, cw, !gap_before);
            } else if (gap_before) {
                if (group_cs) |g| cw.complete_from = @max(cw.complete_from, g);
            }
            cw.group_ids = group_cs != null;
            if (group_cs) |g| cw.advanceDone(g - 1);
            cw.last_progress_ns = now;
            self.last_coherent_wip_start_ns = now;
            // On OOM the set's samples are dropped (onDataCb finds no entry)
            // and, starting over at the next one, it can't be judged intact.
            self.coherent_wip.put(self.alloc, writer, .{
                .cs = cs,
                .group_cs = group_cs,
                .intact = sn == cs,
            }) catch {};
            return queued;
        };

        // A sample outside any set, or an end marker, ends the writer's set.
        var queued = false;
        if (wip_cs != null) {
            queued = self.endCoherentWipLocked(writer, cw, !gap_before);
        } else if (is_marker and gap_before) {
            // The missing SNs may have held this writer's part of the group
            // set the marker ends.
            if (group_cs) |g| cw.complete_from = @max(cw.complete_from, g + 1);
        }
        if (is_marker) if (group_cs) |g| {
            // A GROUP End Coherent Set marker: the writer is done with set g,
            // whether or not it wrote anything in it.
            cw.group_ids = true;
            cw.advanceDone(g);
            cw.last_progress_ns = now;
        };
        return queued;
    }

    /// End `writer`'s set in progress; `ended_cleanly` is false when an SN
    /// went missing right before the change that ended it.  Returns whether a
    /// complete set was queued.
    fn endCoherentWipLocked(self: *Self, writer: Guid, cw: *CoherentWriter, ended_cleanly: bool) bool {
        var wip = (self.coherent_wip.fetchRemove(writer) orelse return false).value;
        if (wip.group_cs) |g| cw.advanceDone(g);
        cw.last_progress_ns = time_mod.nanoTimestamp();
        const complete = wip.intact and ended_cleanly;
        const group_scope = self.subscriber_presentation.access_scope == .GROUP_PRESENTATION_QOS;
        if (!complete) {
            self.coherentSamplesDroppedLocked(wip.samples.items);
            for (wip.samples.items) |pc| pc.deinit();
            wip.samples.clearRetainingCapacity();
            // Discarded (RTPS 2.5 §8.7.6).  In GROUP scope the rest of its group
            // set goes too, so the subscriber hears of it.
            if (!group_scope) {
                wip.samples.deinit(self.alloc);
                return false;
            }
        }
        self.coherent_committed.append(self.alloc, .{
            .samples = wip.samples,
            .writer_guid = writer,
            .publisher = cw.publisher,
            .group_cs = wip.group_cs,
            .complete = complete,
        }) catch {
            self.coherentSamplesDroppedLocked(wip.samples.items);
            for (wip.samples.items) |pc| pc.deinit();
            wip.samples.deinit(self.alloc);
            return false;
        };
        if (!complete) return false;
        self.coherent_committed_ready = true;
        self.markDataAvailableLocked();
        for (self.data_notifiers.items) |n| n.on_data(n.ctx);
        return true;
    }

    // ── Ownership tracking ─────────────────────────────────────────────────────

    /// The writer-match callbacks this reader registers with its protocol
    /// reader.  Public so tests can hold a match's callback back.
    pub fn writerMatchCallback(self: *Self) proto.WriterMatchCallback {
        return .{
            .ctx = self,
            .on_writer_matching = onWriterMatchingCb,
            .on_writer_matched = onWriterMatchedCb,
            .on_writer_unmatching = onWriterUnmatchingCb,
            .on_writer_unmatched = onWriterUnmatchedCb,
            .on_writer_alive = onWriterAliveCb,
        };
    }

    /// Installs the writer's state with its proxy, under the protocol
    /// reader's lock (see WriterMatchCallback): its ownership strength and
    /// lifespan, in place before any sample from it is arbitrated or
    /// expired; its coherent-set tracking and liveliness lease; and, for a
    /// new writer, the matched status. A match superseded by a newer
    /// discovery decision never gets here, and the writer's loss removes all
    /// of it with the proxy (onWriterUnmatchingCb), so none of it outlives
    /// the match. onWriterMatchedCb raises what changed.
    fn onWriterMatchingCb(ctx: *anyopaque, info: *const proto.MatchedWriterInfo, is_new: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.mu.lock();
        defer self.mu.unlock();
        self.rememberPublicationLocked(info.guid, info.handle);
        self.writer_strengths.put(self.alloc, info.guid, info.ownership_strength) catch {};
        if (info.lifespan_ns > 0)
            self.writer_lifespans.put(self.alloc, info.guid, info.lifespan_ns) catch {}
        else
            _ = self.writer_lifespans.remove(info.guid);
        // Track the writer's coherent sets from now on: in GROUP scope the
        // subscriber's group sets wait on it even before it sends anything,
        // so a part of a group set still on its way is not mistaken for none.
        if (self.subscriber_presentation.coherent_access) {
            if (self.coherentWriterLocked(info.guid)) |cw| {
                cw.publisher = info.publisher_guid;
                cw.publisher_known = true;
            }
            // Any of the writer's sets queued before its publisher was
            // known now have it.
            for (self.coherent_committed.items) |*part| {
                if (part.writer_guid.eql(info.guid)) part.publisher = info.publisher_guid;
            }
        }
        // Track liveliness for writers with a finite lease.
        if (info.liveliness_lease_ns > 0) {
            const prev = self.writer_liveliness.get(info.guid);
            self.writer_liveliness.put(self.alloc, info.guid, .{
                .lease_ns = info.liveliness_lease_ns,
                .last_alive_ns = self.timer_clock.nowNs(),
                .is_alive = true,
                .kind = info.liveliness_kind,
            }) catch {};
            if (prev == null) {
                // Newly matched writer.
                self.liveliness_alive_count += 1;
                self.liveliness_alive_count_change += 1;
                self.liveliness_last_handle = self.publicationHandleLocked(info.guid);
                self.status_changes |= DDS.LIVELINESS_CHANGED_STATUS;
            } else if (!prev.?.is_alive) {
                // Re-announced after lease expiry — same transition as onWriterAliveCb.
                self.liveliness_alive_count += 1;
                self.liveliness_alive_count_change += 1;
                self.liveliness_not_alive_count -= 1;
                self.liveliness_not_alive_count_change -= 1;
                self.liveliness_last_handle = self.publicationHandleLocked(info.guid);
                self.status_changes |= DDS.LIVELINESS_CHANGED_STATUS;
            }
            // else: re-announcement of an already-alive writer; update lease/timestamp only.
            self.timersChanged();
        }
        if (is_new) {
            self.subscriptionMatchedLocked(info.handle, true);
            if (self.has_match_cb.load(.acquire)) {
                self.pending_match_events.append(self.alloc, .{
                    .guid = info.guid,
                    .flag = true,
                }) catch {};
            }
        }
    }

    /// Raises what onWriterMatchingCb changed, once the protocol reader's
    /// lock is released: on_subscription_matched, then on_liveliness_changed
    /// (DDS orders them so). Each fires only if its status is still changed.
    ///
    /// on_liveliness_changed must be raised here, for the writer's initial
    /// match and its re-announcement after its lease expired: the
    /// lease-expiry loop in checkTimersFn raises only expiry itself. Found
    /// building zzdds-examples' `presence` example (MANUAL_BY_TOPIC
    /// liveliness, first real end-to-end exercise of this path in any
    /// binding).
    fn onWriterMatchedCb(ctx: *anyopaque, info: *const proto.MatchedWriterInfo) void {
        _ = info;
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.raise(DDS.SUBSCRIPTION_MATCHED_STATUS);
        self.flushPeerEvents(null);
        self.raise(DDS.LIVELINESS_CHANGED_STATUS);
    }

    // DDS LivelinessQosPolicyKind enum ordinal order (dcps.idl).
    const LIVELINESS_AUTOMATIC: u8 = 0;
    const LIVELINESS_MANUAL_BY_PARTICIPANT: u8 = 1;
    const LIVELINESS_MANUAL_BY_TOPIC: u8 = 2;

    fn onWriterAliveCb(ctx: *anyopaque, guid: Guid, evidence: proto.AliveEvidence) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        var liveliness_changed = false;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.writer_liveliness.getPtr(guid)) |entry| {
                // Routine RELIABLE-protocol heartbeat traffic is only a valid
                // liveliness assertion for AUTOMATIC -- MANUAL_BY_TOPIC/
                // PARTICIPANT require a real write()/assert_liveliness() call
                // (which arrives as `.data`, not `.heartbeat`). See
                // AliveEvidence's doc comment (protocol/interface.zig) and
                // vtHandleHeartbeat's comment (rtps/protocol_adapters.zig) for
                // the bug this fixes.
                if (evidence == .heartbeat and entry.kind != LIVELINESS_AUTOMATIC) return;
                // An on-demand liveliness-flagged Heartbeat (RTPS §8.7.2.2.3)
                // is only valid evidence for MANUAL_BY_TOPIC -- it's how a
                // MANUAL_BY_TOPIC writer's assert_liveliness() reaches this
                // reader when it has no new data to send (WLP's
                // ParticipantMessageData mechanism explicitly excludes
                // MANUAL_BY_TOPIC per RTPS §8.4.13.5).
                if (evidence == .manual_heartbeat and entry.kind != LIVELINESS_MANUAL_BY_TOPIC) return;
                const is_manual_by_participant = entry.kind == LIVELINESS_MANUAL_BY_PARTICIPANT;
                self.refreshWriterAliveLocked(guid, entry, &liveliness_changed);
                // Per DDS 1.4 §2.2.3.11: MANUAL_BY_PARTICIPANT liveliness is
                // asserted by the *participant*, not the individual writer --
                // any one writer on that participant asserting (write() or
                // assert_liveliness(), arriving here as real `.data` evidence
                // for that writer) must refresh every *other* matched writer
                // from the same participant that also has
                // MANUAL_BY_PARTICIPANT liveliness, not just the one that
                // happened to send data. Found via Greptile review of the
                // heartbeat-evidence-gating fix above: that fix correctly
                // stopped counting routine RELIABLE heartbeats as a manual
                // assertion, but left sibling writers on the same
                // participant with no path to ever being refreshed at all,
                // so they'd incorrectly expire even while the participant
                // was genuinely alive and asserting through a different
                // writer.
                if (is_manual_by_participant) {
                    self.refreshAllByPrefixAndKindLocked(guid.prefix, LIVELINESS_MANUAL_BY_PARTICIPANT, &liveliness_changed);
                }
            }
        }
        if (liveliness_changed) self.raise(DDS.LIVELINESS_CHANGED_STATUS);
    }

    /// WLP wire ingestion (RTPS §8.4.13): a remote participant's
    /// ParticipantMessageData arrived (relayed via participant.zig's
    /// wlpAliveFromDiscovery), asserting liveliness of `kind` (AUTOMATIC or
    /// MANUAL_BY_PARTICIPANT) for its whole participant `prefix`. Unlike
    /// onWriterAliveCb, there is no single starting writer -- refresh every
    /// matched writer from that prefix with that kind.
    pub fn onParticipantAliveCb(ctx: *anyopaque, prefix: GuidPrefix, kind: u8) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        var liveliness_changed = false;
        {
            self.mu.lock();
            defer self.mu.unlock();
            self.refreshAllByPrefixAndKindLocked(prefix, kind, &liveliness_changed);
        }
        if (liveliness_changed) self.raise(DDS.LIVELINESS_CHANGED_STATUS);
    }

    /// Refresh every matched writer from remote participant `prefix` with
    /// liveliness `kind` -- used both by onWriterAliveCb's MANUAL_BY_PARTICIPANT
    /// sibling-refresh (which already has a starting writer, refreshed
    /// separately, so redundantly refreshing it again here is harmless) and
    /// by onParticipantAliveCb (WLP wire ingestion, which has no single
    /// starting writer at all -- a ParticipantMessageData sample is
    /// participant-scoped, not writer-scoped). Must be called with `self.mu`
    /// held.
    fn refreshAllByPrefixAndKindLocked(self: *Self, prefix: GuidPrefix, kind: u8, liveliness_changed: *bool) void {
        var it = self.writer_liveliness.iterator();
        while (it.next()) |kv| {
            if (!kv.key_ptr.prefix.eql(prefix)) continue;
            if (kv.value_ptr.kind != kind) continue;
            self.refreshWriterAliveLocked(kv.key_ptr.*, kv.value_ptr, liveliness_changed);
        }
    }

    /// Shared by onWriterAliveCb's direct-evidence path and the
    /// prefix+kind-scoped refresh above. Must be called with `self.mu` held.
    fn refreshWriterAliveLocked(self: *Self, guid: Guid, entry: *WriterLivelinessEntry, liveliness_changed: *bool) void {
        entry.last_alive_ns = self.timer_clock.nowNs();
        if (!entry.is_alive) {
            entry.is_alive = true;
            self.timersChanged();
            self.liveliness_alive_count += 1;
            self.liveliness_alive_count_change += 1;
            self.liveliness_not_alive_count -= 1;
            self.liveliness_not_alive_count_change -= 1;
            self.liveliness_last_handle = self.publicationHandleLocked(guid);
            self.status_changes |= DDS.LIVELINESS_CHANGED_STATUS;
            liveliness_changed.* = true;
        }
    }

    /// Removes the writer's state with its proxy, under the protocol
    /// reader's lock (see WriterMatchCallback): what onWriterMatchingCb
    /// installed, the instances it owned, and the matched status; an
    /// instance it leaves with no writer gets a NOT_ALIVE_NO_WRITERS sample.
    /// onWriterUnmatchedCb raises what changed.
    fn onWriterUnmatchingCb(ctx: *anyopaque, guid: Guid, will_notify_not_ready: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.mu.lock();
        defer self.mu.unlock();
        // A disposed instance only this writer had, with nothing cached, is
        // forgotten now.
        defer self.reclaimInstancesLocked();
        self.subscriptionMatchedLocked(self.publicationHandleLocked(guid), false);
        if (self.has_match_cb.load(.acquire)) {
            self.pending_match_events.append(self.alloc, .{
                .guid = guid,
                .flag = false,
                .awaiting_not_ready = will_notify_not_ready,
            }) catch {};
        }
        _ = self.writer_strengths.remove(guid);
        _ = self.writer_lifespans.remove(guid);
        // Discard any in-progress coherent set from this writer.  If the writer
        // crashed or was deleted mid-set, the partial wip would otherwise stay
        // in the map indefinitely — one leaked entry per connect/disconnect cycle.
        // An unmatched writer's changes are no longer part of what the reader
        // must receive (RTPS 2.5 §8.7.6), so its group sets stop waiting on it.
        _ = self.coherent_writers.remove(guid);
        if (self.coherent_wip.fetchRemove(guid)) |kv| {
            var wip = kv.value;
            self.coherentSamplesDroppedLocked(wip.samples.items);
            for (wip.samples.items) |pc| pc.deinit();
            wip.samples.deinit(self.alloc);
        }
        // Clean up liveliness tracking for this writer.
        if (self.writer_liveliness.fetchRemove(guid)) |kv| {
            if (kv.value.is_alive) {
                self.liveliness_alive_count -= 1;
                self.liveliness_alive_count_change -= 1;
            } else {
                self.liveliness_not_alive_count -= 1;
                self.liveliness_not_alive_count_change -= 1;
            }
            self.liveliness_last_handle = self.publicationHandleLocked(guid);
            self.status_changes |= DDS.LIVELINESS_CHANGED_STATUS;
        }
        // Release ownership of any instances this writer held.  The next
        // sample from any remaining writer for those instances will re-claim
        // them.
        {
            var it = self.instances.iterator();
            while (it.next()) |e| {
                if (e.value.owner) |owner| if (owner.eql(guid)) {
                    e.value.owner = null;
                };
            }
        }

        // Synthesize NOT_ALIVE_NO_WRITERS for each instance this writer had
        // published to that no longer has any other live writer.
        var had_synthetic = false;
        if (self.writer_instances.fetchRemove(guid)) |kv| {
            var inner = kv.value;
            defer inner.deinit(self.alloc);
            var ih_it = inner.keyIterator();
            while (ih_it.next()) |ih_ptr| {
                const ih = ih_ptr.*;
                // Without this writer, the instance may be forgotten once
                // nothing else holds it.
                const key_hash = self.instances.keyOf(ih) orelse continue;
                self.markReclaimCandidateLocked(key_hash);
                // Another remaining writer covers this instance — no orphan.
                var covered = false;
                var wi_it = self.writer_instances.valueIterator();
                while (wi_it.next()) |other| {
                    if (other.contains(ih)) {
                        covered = true;
                        break;
                    }
                }
                if (covered) continue;
                // Instance already non-alive (disposed/unregistered) — skip.
                const si = self.instanceOfHandleLocked(ih) orelse continue;
                if (si.instance_state != DDS.ALIVE_INSTANCE_STATE) continue;
                // Build synthetic NOT_ALIVE_NO_WRITERS change:
                // - If the instance already holds a key-only CDR payload (`si.key` with
                //   `key_only == true`), duplicate it so typed bindings can decode the
                //   disappeared instance's key fields.
                // - Otherwise leave the payload empty (`&.{}`): typed bindings treat a
                //   0-byte `!valid_data` sample as carrying no inline key (callers can
                //   still look up the key via `get_key_value(info.instance_handle)`),
                //   whereas a bare 4-byte CDR header without key fields causes
                //   `deserialize_key` on keyed types to fail with truncated-input errors.
                const empty: []u8 = if (si.key) |key_val| blk: {
                    if (key_val.key_only) break :blk self.alloc.dupe(u8, key_val.payload) catch continue;
                    break :blk &.{};
                } else &.{};
                const states = self.applyChangeLocked(si, key_hash, .not_alive_unregistered);
                const now = time_mod.Time.now();
                const pc = self.alloc.create(PendingChange) catch {
                    self.alloc.free(empty);
                    continue;
                };
                pc.* = .{
                    .data = empty,
                    .alloc = self.alloc,
                    .info = .{
                        .sample_state = DDS.NOT_READ_SAMPLE_STATE,
                        .view_state = states.view,
                        .instance_state = states.instance_state,
                        .instance_handle = ih,
                        .source_timestamp = .{ .sec = now.sec, .nanosec = now.nanosec },
                        .publication_handle = self.publicationHandleLocked(guid),
                        .valid_data = false,
                        .disposed_generation_count = states.disposed_generation_count,
                        .no_writers_generation_count = states.no_writers_generation_count,
                    },
                    .key_hash = key_hash,
                };
                self.appendPendingLocked(pc) catch {
                    self.alloc.destroy(pc);
                    self.alloc.free(empty);
                    continue;
                };
                had_synthetic = true;
            }
        }
        if (had_synthetic) {
            self.markDataAvailableLocked();
            for (self.data_notifiers.items) |n| n.on_data(n.ctx);
            self.last_received_ns.store(self.timer_clock.nowNs(), .monotonic);
            self.no_writers_pending = true;
        }
    }

    /// Raises what onWriterUnmatchingCb changed, once the protocol reader's
    /// lock is released: on_subscription_matched and on_liveliness_changed,
    /// each only if its status is still changed, then on_data_available for
    /// any NOT_ALIVE_NO_WRITERS samples.
    fn onWriterUnmatchedCb(ctx: *anyopaque, guid: Guid) void {
        _ = guid;
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.raise(DDS.SUBSCRIPTION_MATCHED_STATUS);
        self.flushPeerEvents(null);
        self.raise(DDS.LIVELINESS_CHANGED_STATUS);
        self.mu.lock();
        const no_writers = self.no_writers_pending;
        self.no_writers_pending = false;
        self.mu.unlock();
        if (no_writers) self.raise(DDS.DATA_AVAILABLE_STATUS);
    }

    /// Expose the OLDEST committed coherent set to `pending` (INSTANCE/TOPIC
    /// scope, where every queued set is complete).  Called by
    /// Subscriber.vtBeginAccess() while self.mu is held; each begin_access
    /// exposes one set, so later ones stay queued and coherent_committed_ready
    /// stays true for the next.  Caller fires data-available callbacks AFTER
    /// releasing mu.
    pub fn commitCoherentPendingLocked(self: *Self) void {
        if (self.coherent_committed.items.len == 0) return;
        self.promoteCommittedSetLocked(0);
    }

    /// Move queued set `idx` into `pending` (or, for an incomplete one, just
    /// drop it).  Called with self.mu held.
    pub fn promoteCommittedSetLocked(self: *Self, idx: usize) void {
        var set = self.coherent_committed.orderedRemove(idx);
        defer self.updateCommittedReadyLocked();
        // Pre-allocate so the append loop is all-or-nothing.  On OOM the entire
        // set is discarded rather than partially committed.
        self.pending.ensureUnusedCapacity(self.alloc, set.samples.items.len) catch {
            self.coherentSamplesDroppedLocked(set.samples.items);
            set.deinit(self.alloc);
            return;
        };
        // Each sample becomes individually heap-allocated only once it's
        // reachable via `pending` (see PendingChange's type doc comment) --
        // `set`'s entries are still by-value up to this point. Keep the
        // whole-set-discarded-on-OOM semantics above extended to cover this
        // per-item allocation too: roll back anything already appended for
        // this set rather than partially committing it.
        const start = self.pending.items.len;
        for (set.samples.items, 0..) |cppc, i| {
            const pc = self.alloc.create(PendingChange) catch {
                // Regression for a real leak (Greptile PR #69 review):
                // alloc.destroy() alone only frees the *PendingChange
                // container this loop just created -- it does not free
                // `.data` (the sample's own CDR payload), unlike
                // reallyFree()/deinit(), which every other teardown path in
                // this file uses for exactly this reason. A plain destroy()
                // here silently leaked every already-migrated sample's
                // payload on this OOM path. beginTeardown(), not a direct
                // reallyFree() call, matches every other *PendingChange
                // teardown site in this file (line ~568) even though
                // nothing can have raced to pin these yet (self.mu is held
                // for this whole function, and these entries were never
                // reachable outside it) -- so it's a fast-path no-op here,
                // not load-bearing, just consistent.
                self.coherentSamplesDroppedLocked(set.samples.items);
                for (self.pending.items[start..]) |appended| appended.quiesce.beginTeardown(appended, PendingChange.reallyFree);
                self.pending.items.len = start;
                for (set.samples.items[i..]) |remaining| remaining.deinit();
                set.samples.deinit(self.alloc);
                return;
            };
            pc.* = cppc;
            self.appendPendingAssumeCapacityLocked(pc);
        }
        set.samples.deinit(self.alloc);
        if (self.pending.items.len > start) self.markDataAvailableLocked();
        // Samples of an instance purged while they were held are due now.
        for (self.pending.items[start..]) |pc| {
            if (self.not_alive_since.getPtr(pc.key_hash)) |na| if (na.held) self.releasePurgeHoldLocked(na);
        }
        // data_notifiers are fired by the subscriber after releasing all locks.
    }

    /// Drop queued set `idx` without exposing it.  Called with self.mu held.
    pub fn discardCommittedSetLocked(self: *Self, idx: usize) void {
        var set = self.coherent_committed.orderedRemove(idx);
        self.coherentSamplesDroppedLocked(set.samples.items);
        set.deinit(self.alloc);
        self.updateCommittedReadyLocked();
    }

    fn updateCommittedReadyLocked(self: *Self) void {
        self.coherent_committed_ready = for (self.coherent_committed.items) |cs| {
            if (cs.complete) break true;
        } else false;
    }

    /// Returns true if there is at least one pending sample, OR a complete
    /// coherent set is staged and waiting for Subscriber.begin_access() to
    /// promote it (`coherent_committed_ready`). Without the latter half, a
    /// WaitSet/ReadCondition-driven `wait() -> begin_access() -> take() ->
    /// end_access()` loop can only ever observe the *first* coherent set
    /// that happens to get promoted by some other means (e.g. a writer
    /// unmatch flush): `commitCoherentPendingLocked` (called only from
    /// begin_access()) is the sole path that fills `pending`, so once it's
    /// drained back to empty, trigger_value would go permanently false even
    /// though `coherent_committed` still holds further complete sets --
    /// nothing would ever wake the application to call begin_access() again.
    /// Used as the `has_data_fn` in ReadConditionImpl. ctx is a *DataReaderImpl.
    /// A ReadCondition's trigger. A sample kept undecodable does not count:
    /// no typed read or take would return it, so a WaitSet must not wake for
    /// it. (The condition's own state masks are not applied here.)
    pub fn hasPendingDataFn(ctx: *anyopaque, rc: *const waitset.ReadConditionImpl) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.hasSelectableData(rc.sample_state_mask, rc.view_state_mask, rc.instance_state_mask, rc.owner_qc);
    }

    /// Whether a read or take with these masks (and query) would return a
    /// sample now: a ReadCondition's or QueryCondition's trigger. A queued
    /// coherent set, not yet visible, counts too.
    pub fn hasSelectableData(
        self: *Self,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.coherent_committed_ready) return true;
        // A sample past its lifespan, which a read or take would purge,
        // does not count; the check purges nothing itself.
        const now_ns = time_mod.nanoTimestamp();
        for (self.pending.items[0..self.orderedWindowLocked()]) |pc| {
            if (pc.expiry_ns) |exp| if (now_ns >= exp) continue;
            if (self.selects(pc, sample_mask, view_mask, instance_mask, null, maybe_qc)) return true;
        }
        return false;
    }

    /// Wakes the WaitSets with a ReadCondition on this reader to rescan:
    /// samples or their states changed. With `mu` held.
    pub fn notifyDataWaitersLocked(self: *Self) void {
        for (self.data_notifiers.items) |n| n.on_data(n.ctx);
    }

    /// Ends an ordered access (`Subscriber::end_access`): the samples that
    /// arrived since `begin_access` become selectable. With `mu` held.
    pub fn endOrderedAccessLocked(self: *Self) void {
        self.ordered_access_watermark = null;
        if (self.pending.items.len == 0) return;
        // Re-arm DATA_AVAILABLE_STATUS so StatusCondition users wake on the
        // next wait rather than missing the deferred samples, and wake
        // ReadCondition WaitSets to rescan.
        self.markDataAvailableLocked();
        if (self.status_cond) |sc| sc.notifyWakeup();
        self.notifyDataWaitersLocked();
    }

    pub fn hasPendingData(self: *Self) bool {
        self.mu.lock();
        defer self.mu.unlock();
        return self.pending.items.len > 0;
    }

    /// Returns the number of matched writers (remote DataWriters paired via SEDP).
    pub fn matchedWriterCount(self: *Self) usize {
        var guids: std.ArrayListUnmanaged(Guid) = .empty;
        defer guids.deinit(self.alloc);
        self.proto_reader.listMatchedWriters(self.alloc, &guids) catch return 0;
        return guids.items.len;
    }

    /// Register a WaitSet notification callback.  Called by ReadConditionImpl
    /// when a WaitSet attaches the condition.  Returns false if the
    /// allocator couldn't grow `data_notifiers` -- the caller (vtAttach) must
    /// treat that as attachment failure and roll back, not report
    /// RETCODE_OK for a WaitSet that will never see a real data-arrival
    /// wakeup.
    pub fn addDataNotifier(ctx: *anyopaque, n: waitset.DataNotifyFn) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        self.data_notifiers.append(self.alloc, n) catch return false;
        return true;
    }

    /// ReadConditionImpl/QueryConditionImpl's `reader_quiesce_acquire` --
    /// held across their own deinit() so it can never race this reader's
    /// own reallyDeinit() (see there, and ReadConditionImpl.deinit()'s doc
    /// comment).
    pub fn readerQuiesceAcquire(ctx: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.quiesce.acquire();
    }

    /// Pairs with a successful readerQuiesceAcquire above.
    pub fn readerQuiesceRelease(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.quiesce.release(self, reallyDeinit);
    }

    /// Remove the notification callback for `waitset_ctx`.  Called by
    /// ReadConditionImpl when a WaitSet detaches.
    pub fn removeDataNotifier(ctx: *anyopaque, waitset_ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        for (self.data_notifiers.items, 0..) |n, i| {
            if (n.ctx == waitset_ctx) {
                _ = self.data_notifiers.swapRemove(i);
                return;
            }
        }
    }

    /// Computes sample_rank/generation_rank/absolute_generation_rank for a just-collected
    /// batch (DDS spec §2.2.2.5.4). O(n²) is fine — batch size is bounded by max_samples /
    /// resource limits, same precedent as the KEEP_LAST/resource-limit checks in onDataCb.
    /// Must be called with `mu` held (reads the instance for the live baseline).
    fn finalizeGenerationRanksLocked(self: *Self, out: []TakenSample) void {
        for (out, 0..) |*s, i| {
            const ih = s.info.instance_handle;
            const this_sum: i64 = @as(i64, s.info.disposed_generation_count) + s.info.no_writers_generation_count;
            var mrsic_sum = this_sum;
            var sample_rank: i32 = 0;
            for (out[i + 1 ..]) |later| {
                if (later.info.instance_handle != ih) continue;
                sample_rank += 1;
                const later_sum: i64 = @as(i64, later.info.disposed_generation_count) + later.info.no_writers_generation_count;
                if (later_sum > mrsic_sum) mrsic_sum = later_sum;
            }
            s.info.sample_rank = sample_rank;
            s.info.generation_rank = std.math.lossyCast(i32, mrsic_sum - this_sum);
            const live_sum: i64 = if (self.instanceOfHandleLocked(ih)) |entry|
                @as(i64, entry.disposed_generation_count) + entry.no_writers_generation_count
            else
                this_sum;
            s.info.absolute_generation_rank = std.math.lossyCast(i32, live_sum - this_sum);
        }
    }

    /// Dequeue one sample.  Returns null if the queue is empty.
    /// Expired samples (LIFESPAN QoS) are silently discarded.
    /// The caller owns TakenSample.data and must free it with the reader's allocator.
    pub fn takeRaw(self: *Self) ?TakenSample {
        return self.takeOne(true, null);
    }

    /// DDS take_next_instance semantics: dequeue one sample belonging to the
    /// "next" instance in handle order after `prev_instance_handle`.
    /// If prev == 0 (HANDLE_NIL), dequeue from whatever instance appears first.
    /// Expired samples (LIFESPAN QoS) are silently purged during the scan.
    /// Returns null when the queue has no qualifying sample.
    /// The caller owns TakenSample.data and must free with the reader's allocator.
    pub fn takeNextInstanceRaw(self: *Self, prev_instance_handle: DDS.InstanceHandle_t) ?TakenSample {
        return self.takeOne(true, prev_instance_handle);
    }

    /// Non-destructive analog to takeNextInstanceRaw: return (without removing) one
    /// sample from the "next" instance in handle order after `prev_instance_handle`.
    /// The sample's sample_state is updated to READ_SAMPLE_STATE in-place.
    /// Returns null when no qualifying sample exists.
    /// The caller owns TakenSample.data and must free with the reader's allocator.
    pub fn readNextInstanceRaw(self: *Self, prev_instance_handle: DDS.InstanceHandle_t) ?TakenSample {
        return self.takeOne(false, prev_instance_handle);
    }

    /// One sample, any state, taken (`destructive`) or read, as the batch
    /// selections do, from the next instance after `next_after` if given:
    /// null if none, or out of memory, which changes nothing.
    fn takeOne(self: *Self, destructive: bool, next_after: ?DDS.InstanceHandle_t) ?TakenSample {
        var out: std.ArrayListUnmanaged(TakenSample) = .empty;
        defer out.deinit(self.alloc);
        const any = .{ DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE };
        (if (next_after) |prev|
            (if (destructive)
                self.takeNextInstanceFiltered(&out, prev, any[0], any[1], any[2], 1, null)
            else
                self.readNextInstanceFiltered(&out, prev, any[0], any[1], any[2], 1, null))
        else if (destructive)
            self.takeFiltered(&out, any[0], any[1], any[2], 1, null, null)
        else
            self.readRaw(&out, any[0], any[1], any[2], 1, null, null)) catch return null;
        return if (out.items.len == 0) null else out.items[0];
    }

    /// DDS `take_next_instance_w_condition` semantics: like `takeNextInstanceRaw`,
    /// but instance selection AND per-sample inclusion are both restricted to
    /// samples matching `sample_mask`/`view_mask`/`instance_mask` (and
    /// `maybe_qc`'s query expression, if given) -- per spec §2.2.2.5.3.19, the
    /// target instance is the smallest instance_handle > `prev_instance_handle`
    /// *among instances that have at least one sample satisfying the
    /// condition*, not just the next instance with any sample at all. Appends
    /// every matching sample of that one instance (up to `max_samples`) to
    /// `out`. Mirrors `takeFiltered`'s locking/expiry-purge/in-place-compaction
    /// shape, restricted to the selected instance.
    pub fn takeNextInstanceFiltered(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) anyerror!void {
        return self.takeNextInstanceFilteredPrepared(out, prev_instance_handle, sample_mask, view_mask, instance_mask, max_samples, maybe_qc, null);
    }

    fn takeNextInstanceFilteredPrepared(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const tgt = self.nextInstanceLocked(prev_instance_handle, sample_mask, view_mask, instance_mask, maybe_qc);
        const n = if (tgt) |ih| self.countSelectedLocked(sample_mask, view_mask, instance_mask, max_samples, ih, maybe_qc) else 0;
        try self.prepareLocked(TakenSample, out, n, prepare);
        const copies: []?[]u8 = if (tgt) |ih| try self.copyPinnedLocked(n, .{ .ss = sample_mask, .vs = view_mask, .is = instance_mask, .ih = ih, .qc = maybe_qc }) else &.{};
        defer self.freeCopies(copies);
        self.resetDataAvailableLocked();
        const ih = tgt orelse return;
        const start = out.items.len;
        var write: usize = 0;
        for (self.pending.items) |pc| {
            const k = out.items.len - start;
            if (k < n and self.selects(pc, sample_mask, view_mask, instance_mask, ih, maybe_qc)) {
                const info = pc.info;
                const key_hash = pc.key_hash;
                const copy = if (copies.len > 0) copies[k] else null;
                if (copies.len > 0) copies[k] = null;
                out.appendAssumeCapacity(.{ .data = self.takeOutLocked(pc, copy), .info = info, .key_hash = key_hash });
            } else {
                self.pending.items[write] = pc;
                write += 1;
            }
        }
        self.pending.items.len = write;
        // What it took came from the ordered window, which shrinks by as much.
        if (self.ordered_access_watermark) |*wm| wm.* -= out.items.len - start;
        self.finalizeGenerationRanksLocked(out.items[start..]);
    }

    /// Non-destructive analog to `takeNextInstanceFiltered` -- see its doc
    /// comment for the instance-selection semantics. Matching samples are
    /// cloned into `out` and marked READ_SAMPLE_STATE in-place, same as `readRaw`.
    pub fn readNextInstanceFiltered(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) anyerror!void {
        return self.readNextInstanceFilteredPrepared(out, prev_instance_handle, sample_mask, view_mask, instance_mask, max_samples, maybe_qc, null);
    }

    /// Clones every sample it selects before marking any READ: running out
    /// of memory reads nothing.
    fn readNextInstanceFilteredPrepared(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        // Marking samples READ, and their instances NOT_NEW, can make a
        // condition with other masks true: its WaitSets rescan.
        defer self.notifyDataWaitersLocked();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const ih_sel = self.nextInstanceLocked(prev_instance_handle, sample_mask, view_mask, instance_mask, maybe_qc);
        const n = if (ih_sel) |_| self.countSelectedLocked(sample_mask, view_mask, instance_mask, max_samples, ih_sel.?, maybe_qc) else 0;
        try self.prepareLocked(TakenSample, out, n, prepare);
        const start = out.items.len;
        errdefer {
            for (out.items[start..]) |t| self.alloc.free(t.data);
            out.items.len = start;
        }
        var selected: usize = 0;
        if (ih_sel != null) for (self.pending.items) |pc| {
            if (selected >= n) break;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, ih_sel.?, maybe_qc)) continue;
            out.appendAssumeCapacity(.{ .data = try self.alloc.dupe(u8, pc.data), .info = pc.info, .key_hash = pc.key_hash });
            selected += 1;
        };
        self.resetDataAvailableLocked();
        // Everything is cloned: now the selection's READ state.
        selected = 0;
        if (ih_sel != null) for (self.pending.items) |pc| {
            if (selected >= n) break;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, ih_sel.?, maybe_qc)) continue;
            markRead(pc);
            selected += 1;
        };
        self.finalizeGenerationRanksLocked(out.items[start..]);
    }

    /// Copies the key of the instance `handle` names into `buf` if it fits,
    /// under `mu`, as reclaiming the instance frees it; null if the instance
    /// has none yet or `handle` names no instance of this reader.
    pub fn storedKey(self: *Self, handle: DDS.InstanceHandle_t, buf: []u8) ?key_value.KeyCopy {
        self.mu.lock();
        defer self.mu.unlock();
        const entry = self.instanceOfHandleLocked(handle) orelse return null;
        return if (entry.key) |k| k.copyInto(buf) else null;
    }

    /// get_key_value's checks around `storedKey`, for a caller holding a
    /// quiesce reference: NotEnabled until enabled (DDS 1.4 §2.2.2.1.1.7),
    /// and BadParameter for a handle that names no instance of this reader
    /// with a key (§2.2.2.5.3.29).
    pub fn keyValue(self: *Self, handle: DDS.InstanceHandle_t, buf: []u8) error{ NotEnabled, BadParameter }!key_value.KeyCopy {
        if (!self.enabled.load(.acquire)) return error.NotEnabled;
        return self.storedKey(handle, buf) orelse error.BadParameter;
    }

    /// lookup_instance: the handle of the key hash's instance if it is ALIVE,
    /// or null.
    pub fn lookupInstance(self: *Self, key_hash: [16]u8) ?DDS.InstanceHandle_t {
        self.mu.lock();
        defer self.mu.unlock();
        const entry = self.instances.getByKey(key_hash) orelse return null;
        return if (entry.instance_state == DDS.ALIVE_INSTANCE_STATE) entry.handle else null;
    }

    /// Non-destructively read samples matching the given state masks.
    ///
    /// Each matching sample's sample_state is set to READ_SAMPLE_STATE in-place in
    /// the pending queue.  A clone of the sample (info + data) is appended to `out`.
    /// The caller owns the cloned TakenSample.data values and must free them with
    /// the same allocator used to create this DataReaderImpl.
    ///
    /// `max_samples` < 0 means no limit.  `maybe_ih` restricts to a single instance.
    pub fn readRaw(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) anyerror!void {
        return self.readRawPrepared(out, sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc, null);
    }

    /// Clones every sample it selects before marking any READ: running out
    /// of memory reads nothing.
    fn readRawPrepared(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        // Marking samples READ, and their instances NOT_NEW, can make a
        // condition with other masks true: its WaitSets rescan.
        defer self.notifyDataWaitersLocked();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const ih_sel: ?void = {};
        const n = if (ih_sel) |_| self.countSelectedLocked(sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc) else 0;
        try self.prepareLocked(TakenSample, out, n, prepare);
        const start = out.items.len;
        errdefer {
            for (out.items[start..]) |t| self.alloc.free(t.data);
            out.items.len = start;
        }
        var selected: usize = 0;
        if (ih_sel != null) for (self.pending.items) |pc| {
            if (selected >= n) break;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, maybe_ih, maybe_qc)) continue;
            out.appendAssumeCapacity(.{ .data = try self.alloc.dupe(u8, pc.data), .info = pc.info, .key_hash = pc.key_hash });
            selected += 1;
        };
        self.resetDataAvailableLocked();
        // Everything is cloned: now the selection's READ state.
        selected = 0;
        if (ih_sel != null) for (self.pending.items) |pc| {
            if (selected >= n) break;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, maybe_ih, maybe_qc)) continue;
            markRead(pc);
            selected += 1;
        };
        self.finalizeGenerationRanksLocked(out.items[start..]);
    }

    /// Same ranking computation as `finalizeGenerationRanksLocked`, but for
    /// pinned samples (`pinSamplesForLoan`'s output) rather than freshly
    /// cloned `TakenSample`s -- operates on `pc.info` in place through the
    /// stable-address `*PendingChange` pointer instead of a caller-owned
    /// copy.
    fn finalizeGenerationRanksLockedPinned(self: *Self, out: []const *PendingChange) void {
        for (out, 0..) |pc, i| {
            const ih = pc.info.instance_handle;
            const this_sum: i64 = @as(i64, pc.info.disposed_generation_count) + pc.info.no_writers_generation_count;
            var mrsic_sum = this_sum;
            var sample_rank: i32 = 0;
            for (out[i + 1 ..]) |later| {
                if (later.info.instance_handle != ih) continue;
                sample_rank += 1;
                const later_sum: i64 = @as(i64, later.info.disposed_generation_count) + later.info.no_writers_generation_count;
                if (later_sum > mrsic_sum) mrsic_sum = later_sum;
            }
            pc.info.sample_rank = sample_rank;
            pc.info.generation_rank = std.math.lossyCast(i32, mrsic_sum - this_sum);
            const live_sum: i64 = if (self.instanceOfHandleLocked(ih)) |entry|
                @as(i64, entry.disposed_generation_count) + entry.no_writers_generation_count
            else
                this_sum;
            pc.info.absolute_generation_rank = std.math.lossyCast(i32, live_sum - this_sum);
        }
    }

    /// Non-destructively pin samples matching the given state masks for a
    /// read-loan, instead of copying them the way `readRaw` does. Each
    /// matched sample's `sample_state` is set to READ_SAMPLE_STATE in place,
    /// same as `readRaw`, and an extra `EntityQuiesce` reference is acquired
    /// on it so it survives eviction from `pending` (KEEP_LAST/
    /// RESOURCE_LIMITS/LIFESPAN) until the loan is released via
    /// `releasePinnedSamples` -- see `docs/design/raw-loan-api.md`,
    /// "Lifetime, isolation, and pool pressure."
    ///
    /// The caller owns the returned slice (allocated with this reader's
    /// allocator) and must eventually pass it to `releasePinnedSamples`.
    /// `max_samples` < 0 means no limit. `maybe_ih` restricts to a single
    /// instance. Allocates everything first: out of memory, it pins and
    /// marks nothing (docs/design/concurrency/operations.md#admission-and-conversion-capability).
    pub fn pinSamplesForLoan(
        self: *Self,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) ![]*PendingChange {
        return self.pinSamplesForLoanPrepared(sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc, null);
    }

    pub fn pinSamplesForLoanPrepared(
        self: *Self,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}![]*PendingChange {
        self.mu.lock();
        defer self.mu.unlock();
        // Marking samples READ, and their instances NOT_NEW, can make a
        // condition with other masks true: its WaitSets rescan.
        defer self.notifyDataWaitersLocked();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const window = self.pending.items[0..self.orderedWindowLocked()];
        const n = self.countSelectedInLocked(window, sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc);
        var out: std.ArrayListUnmanaged(*PendingChange) = .empty;
        errdefer out.deinit(self.alloc);
        try out.ensureTotalCapacityPrecise(self.alloc, n);
        if (prepare) |p| try p.prepare(p.ctx, n);
        self.resetDataAvailableLocked();
        for (window) |pc| {
            if (out.items.len >= n) break;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, maybe_ih, maybe_qc)) continue;
            // Structurally unreachable today: acquire-vs-eviction are both
            // serialized by `self.mu`, and a sample only reaches this scan
            // while still resident in `pending`.
            if (!pc.quiesce.acquire()) continue;
            out.appendAssumeCapacity(pc);
            markRead(pc);
        }
        self.finalizeGenerationRanksLockedPinned(out.items);
        _ = self.outstanding_loans.fetchAdd(out.items.len, .monotonic);
        return self.ownedSlice(*PendingChange, &out);
    }

    /// Release read-loan pins previously acquired by `pinSamplesForLoan`.
    /// Does not free `samples` itself -- that array is caller-owned.
    /// Ends `loan`, its slice included: gives back its samples and, for a
    /// taken one, its instance holds. `failed` (`return_loan_raw_failed`),
    /// one octet per sample, names those its caller could not decode: under
    /// `keep_undecodable`, a taken one is restored (`restoreLocked`) and a
    /// read one marked UNDECODABLE_SAMPLE_STATE; otherwise a taken one is
    /// dropped and a read one left as it was.
    fn endLoan(self: *Self, loan: Loan, failed: ?[]const u8) void {
        defer self.alloc.free(loan.pcs);
        self.endLoanSamples(loan.pcs, loan.taken, failed);
    }

    /// Ends one sample of a native raw take's or read's loan (`raw_ops`'s
    /// `OwnedRawSample`), `failed` naming it undecoded, and releases the
    /// reader ref it held (`retainQuiesce`). Its reader may be freed. Ending
    /// a sample never touches the protocol reader, so it holds none of that.
    pub fn endLoanedSample(self: *Self, pc: *PendingChange, taken: bool, failed: bool) void {
        const flags = [1]u8{1};
        self.endLoanSamples(&.{pc}, taken, if (failed) &flags else null);
        self.releaseQuiesce();
    }

    /// `endLoan` for `pcs`, without freeing the slice.
    fn endLoanSamples(self: *Self, pcs: []const *PendingChange, taken: bool, failed: ?[]const u8) void {
        defer _ = self.outstanding_loans.fetchSub(pcs.len, .monotonic);
        const any_failed = if (failed) |f| std.mem.indexOfNone(u8, f, &.{0}) != null else false;
        const keep = any_failed and self.keep_undecodable.load(.monotonic);
        if (any_failed and !keep and taken and !self.warned_undecodable.swap(true, .monotonic))
            log_mod.dcps.warn("reader: dropped a sample its binding could not decode (set_keep_undecodable keeps them)", .{});
        if (!taken and !keep) {
            for (pcs) |pc| pc.quiesce.release(pc, PendingChange.reallyFree);
            return;
        }
        var lost: i32 = 0;
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (taken) {
                // Holds first, while every sample is still alive to read its
                // key from; no instance is forgotten before reclaim below,
                // by when a restored sample holds its own.
                self.releaseHoldsLocked(pcs);
                for (pcs, 0..) |pc, i| {
                    if (keep and failed.?[i] != 0) {
                        if (!self.restoreLocked(pc)) lost += 1;
                    } else pc.quiesce.release(pc, PendingChange.reallyFree);
                }
                self.reclaimInstancesLocked();
            } else {
                for (pcs, failed.?) |pc, f| {
                    if (f != 0) pc.info.sample_state |= DDS.UNDECODABLE_SAMPLE_STATE;
                    pc.quiesce.release(pc, PendingChange.reallyFree);
                }
            }
        }
        if (lost > 0) self.notifySampleLost(lost);
    }

    /// Returns `pc`, taken on loan and not decoded, to the queue: READ and
    /// UNDECODABLE_SAMPLE_STATE, in its place by arrival, raising no
    /// DATA_AVAILABLE. It keeps to the history and RESOURCE_LIMITS as an
    /// arrival would. Past its lifespan, it goes. Under KEEP_LAST, one its
    /// instance has no room for pushes the instance's oldest out, as a
    /// replacement would: itself, if `depth` newer ones arrived since.
    /// Otherwise, one that no longer fits `max_samples` or
    /// `max_samples_per_instance` goes, lost, as does one there is no memory
    /// to restore. Gives back one it drops. Returns false for one lost.
    fn restoreLocked(self: *Self, pc: *PendingChange) bool {
        if (pc.expiry_ns) |exp| if (time_mod.nanoTimestamp() >= exp) {
            pc.quiesce.release(pc, PendingChange.reallyFree);
            return true;
        };
        const ih = pc.info.instance_handle;
        var count: usize = 0;
        var at: usize = self.pending.items.len;
        for (self.pending.items, 0..) |other, i| {
            if (at == self.pending.items.len and other.arrival > pc.arrival) at = i;
            if (other.info.instance_handle == ih) count += 1;
        }
        const depth: ?usize = if (self.qos.history.kind == .KEEP_LAST_HISTORY_QOS) @intCast(@max(1, self.qos.history.depth)) else null;
        const replaces = if (depth) |d| count >= d else false;
        const rl = self.qos.resource_limits;
        const fits = replaces or
            ((rl.max_samples_per_instance <= 0 or count < @as(usize, @intCast(rl.max_samples_per_instance))) and
                (rl.max_samples <= 0 or self.pending.items.len < @as(usize, @intCast(rl.max_samples))));
        if (!fits) {
            pc.quiesce.release(pc, PendingChange.reallyFree);
            return false;
        }
        // Within an ordered access, the sample came from the ordered window
        // (a loan takes from nowhere else) and goes back into it.
        const window = self.ordered_access_watermark;
        if (window) |wm| at = @min(at, wm);
        self.pending.insert(self.alloc, at, pc) catch {
            pc.quiesce.release(pc, PendingChange.reallyFree);
            return false;
        };
        if (self.ordered_access_watermark) |*wm| wm.* += 1;
        pc.info.sample_state = DDS.READ_SAMPLE_STATE | DDS.UNDECODABLE_SAMPLE_STATE;
        if (replaces) {
            // The instance's oldest, perhaps `pc` itself.
            for (self.pending.items, 0..) |other, i| {
                if (other.info.instance_handle != ih) continue;
                const evicted = self.pending.orderedRemove(i);
                evicted.quiesce.beginTeardown(evicted, PendingChange.reallyFree);
                if (self.ordered_access_watermark) |*wm| if (i < wm.*) {
                    wm.* -= 1;
                };
                break;
            }
        }
        return true;
    }

    /// Holds the instances of `taken`, samples just taken on loan, from
    /// being forgotten until the loan ends. `loan_holds` has room for them.
    fn holdInstancesLocked(self: *Self, taken: []const *PendingChange) void {
        for (taken) |pc| {
            const gop = self.loan_holds.getOrPutAssumeCapacity(pc.key_hash);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
    }

    fn releaseHoldsLocked(self: *Self, taken: []const *PendingChange) void {
        for (taken) |pc| {
            const held = self.loan_holds.getPtr(pc.key_hash).?;
            held.* -= 1;
            if (held.* == 0) _ = self.loan_holds.swapRemove(pc.key_hash);
        }
    }

    /// Appends `pc` to the queue, stamped with its arrival.
    fn appendPendingLocked(self: *Self, pc: *PendingChange) error{OutOfMemory}!void {
        try self.pending.ensureUnusedCapacity(self.alloc, 1);
        self.appendPendingAssumeCapacityLocked(pc);
    }

    fn appendPendingAssumeCapacityLocked(self: *Self, pc: *PendingChange) void {
        pc.arrival = self.next_arrival;
        self.next_arrival += 1;
        self.pending.appendAssumeCapacity(pc);
    }

    /// Takes `pc`, out of the queue, for a copy-mode take: its data, moved
    /// out with `pc` freed, or `copy` of it, made beforehand because a read
    /// loan pins `pc`, which that loan's end then frees, or because its
    /// payload is shared (`copyPinnedLocked`).
    /// With `mu` held, under which alone a loan pins a sample.
    fn takeOutLocked(self: *Self, pc: *PendingChange, copy: ?[]u8) []u8 {
        if (copy) |c| {
            pc.quiesce.beginTeardown(pc, PendingChange.reallyFree);
            return c;
        }
        std.debug.assert(!pc.quiesce.shared());
        const data = if (pc.owner) |o|
            (history_mod.PayloadRef{ .bytes = pc.data, .owner = o }).takeBuf(self.alloc).?
        else
            pc.data;
        self.alloc.destroy(pc);
        return data;
    }

    /// Copies, before a copy-mode take changes anything, the payloads of the
    /// samples it will take (the first `n` `pending` samples `sel` selects)
    /// that `takeOutLocked` cannot move: pinned by a read loan, or a payload
    /// another holder shares. One entry per sample taken, null for one it
    /// can move. Empty if it can move them all.
    /// The caller frees it with `freeCopies`. With `mu` held.
    fn copyPinnedLocked(self: *Self, n: usize, sel: Selection) error{OutOfMemory}![]?[]u8 {
        var pinned = false;
        var k: usize = 0;
        for (self.pending.items) |pc| {
            if (k >= n) break;
            if (!sel.selects(self, pc)) continue;
            if (pc.quiesce.shared() or !pc.movable(self.alloc)) pinned = true;
            k += 1;
        }
        if (!pinned) return &.{};
        const copies = try self.alloc.alloc(?[]u8, n);
        @memset(copies, null);
        errdefer self.freeCopies(copies);
        k = 0;
        for (self.pending.items) |pc| {
            if (k >= n) break;
            if (!sel.selects(self, pc)) continue;
            if (pc.quiesce.shared() or !pc.movable(self.alloc)) copies[k] = try self.alloc.dupe(u8, pc.data);
            k += 1;
        }
        return copies;
    }

    fn freeCopies(self: *Self, copies: []?[]u8) void {
        if (copies.len == 0) return;
        for (copies) |c| if (c) |d| self.alloc.free(d);
        self.alloc.free(copies);
    }

    /// What a read or take selects, for `copyPinnedLocked`.
    const Selection = struct {
        ss: DDS.SampleStateMask,
        vs: DDS.ViewStateMask,
        is: DDS.InstanceStateMask,
        ih: ?DDS.InstanceHandle_t,
        qc: ?*const waitset.QueryConditionImpl,

        fn selects(sel: Selection, r: *const Self, pc: *const PendingChange) bool {
            return r.selects(pc, sel.ss, sel.vs, sel.is, sel.ih, sel.qc);
        }
    };

    pub fn releasePinnedSamples(self: *Self, samples: []const *PendingChange) void {
        for (samples) |pc| {
            pc.quiesce.release(pc, PendingChange.reallyFree);
        }
        _ = self.outstanding_loans.fetchSub(samples.len, .monotonic);
    }

    /// Destructive counterpart to `pinSamplesForLoan`, for `take_raw`'s
    /// loan-mode branch (`max_len == 0`). Matching samples are removed from
    /// `pending` -- like `takeFiltered` -- rather than pinned in place: once
    /// a sample is taken, nothing else can ever reach or evict it, so there's
    /// no eviction race to guard against here the way there is for a
    /// non-destructive read-loan, and the returned `*PendingChange`s are
    /// zero-copy (no `alloc.dupe`) exactly like `takeFiltered`'s own
    /// move-not-copy compaction.
    ///
    /// Deliberately does NOT touch `pc.quiesce` -- it's left at its default
    /// initial state (count = 1), which now represents the loan's own sole
    /// reference instead of "still in history". This makes `releasePinnedSamples`
    /// (unmodified, already correct) work identically regardless of whether
    /// the samples came from here or from `pinSamplesForLoan`: one `release()`
    /// per entry, dropping count 1 -> 0, freeing immediately -- there's
    /// nothing else that could still be holding a reference to a taken sample.
    pub fn takeSamplesForLoan(
        self: *Self,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) ![]*PendingChange {
        return self.takeSamplesForLoanPrepared(sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc, null);
    }

    pub fn takeSamplesForLoanPrepared(
        self: *Self,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}![]*PendingChange {
        self.mu.lock();
        defer self.mu.unlock();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const window = self.orderedWindowLocked();
        const n = self.countSelectedInLocked(self.pending.items[0..window], sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc);
        var out: std.ArrayListUnmanaged(*PendingChange) = .empty;
        errdefer out.deinit(self.alloc);
        try out.ensureTotalCapacityPrecise(self.alloc, n);
        try self.loan_holds.ensureUnusedCapacity(self.alloc, n);
        if (prepare) |p| try p.prepare(p.ctx, n);
        self.resetDataAvailableLocked();
        var write: usize = 0;
        for (self.pending.items, 0..) |pc, i| {
            if (i < window and out.items.len < n and self.selects(pc, sample_mask, view_mask, instance_mask, maybe_ih, maybe_qc)) {
                out.appendAssumeCapacity(pc);
            } else {
                self.pending.items[write] = pc;
                write += 1;
            }
        }
        self.pending.items.len = write;
        // What it took came from the window, which shrinks by as much.
        if (self.ordered_access_watermark) |*wm| wm.* -= out.items.len;
        self.holdInstancesLocked(out.items);
        self.finalizeGenerationRanksLockedPinned(out.items);
        _ = self.outstanding_loans.fetchAdd(out.items.len, .monotonic);
        return self.ownedSlice(*PendingChange, &out);
    }

    /// Non-destructive read-loan analog to `pinSamplesForLoan`, for
    /// `take_next_instance_raw`/`read_next_instance_raw`'s loan-mode branch:
    /// finds the target instance exactly like `readNextInstanceFiltered`
    /// (smallest instance_handle > prev_instance_handle, or overall smallest
    /// if prev_instance_handle == 0, among instances with at least one
    /// matching sample), then pins every matching sample of that instance
    /// (up to max_samples) instead of duping them.
    pub fn pinNextInstanceForLoan(
        self: *Self,
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) ![]*PendingChange {
        return self.pinNextInstanceForLoanPrepared(prev_instance_handle, sample_mask, view_mask, instance_mask, max_samples, maybe_qc, null);
    }

    pub fn pinNextInstanceForLoanPrepared(
        self: *Self,
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}![]*PendingChange {
        self.mu.lock();
        defer self.mu.unlock();
        // Marking samples READ, and their instances NOT_NEW, can make a
        // condition with other masks true: its WaitSets rescan.
        defer self.notifyDataWaitersLocked();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const ih_sel = self.nextInstanceLocked(prev_instance_handle, sample_mask, view_mask, instance_mask, maybe_qc);
        const n = if (ih_sel != null) self.countSelectedLocked(sample_mask, view_mask, instance_mask, max_samples, ih_sel.?, maybe_qc) else 0;
        var out: std.ArrayListUnmanaged(*PendingChange) = .empty;
        errdefer out.deinit(self.alloc);
        try out.ensureTotalCapacityPrecise(self.alloc, n);
        if (prepare) |p| try p.prepare(p.ctx, n);
        self.resetDataAvailableLocked();
        for (self.pending.items) |pc| {
            if (out.items.len >= n) break;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, ih_sel.?, maybe_qc)) continue;
            // Structurally unreachable today: acquire-vs-eviction are both
            // serialized by `self.mu`, and a sample only reaches this scan
            // while still resident in `pending`.
            if (!pc.quiesce.acquire()) continue;
            out.appendAssumeCapacity(pc);
            markRead(pc);
        }
        self.finalizeGenerationRanksLockedPinned(out.items);
        _ = self.outstanding_loans.fetchAdd(out.items.len, .monotonic);
        return self.ownedSlice(*PendingChange, &out);
    }

    /// Destructive analog to `pinNextInstanceForLoan`, for
    /// `take_next_instance_raw`'s loan-mode branch -- see `takeSamplesForLoan`'s
    /// doc comment for why no `quiesce` acquire/pin is needed here (a taken
    /// sample can't be evicted by anything else, so the initial refcount=1
    /// already is the loan's sole reference).
    pub fn takeNextInstanceForLoan(
        self: *Self,
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) ![]*PendingChange {
        return self.takeNextInstanceForLoanPrepared(prev_instance_handle, sample_mask, view_mask, instance_mask, max_samples, maybe_qc, null);
    }

    pub fn takeNextInstanceForLoanPrepared(
        self: *Self,
        prev_instance_handle: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}![]*PendingChange {
        self.mu.lock();
        defer self.mu.unlock();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const ih_sel = self.nextInstanceLocked(prev_instance_handle, sample_mask, view_mask, instance_mask, maybe_qc);
        const n = if (ih_sel != null) self.countSelectedLocked(sample_mask, view_mask, instance_mask, max_samples, ih_sel.?, maybe_qc) else 0;
        var out: std.ArrayListUnmanaged(*PendingChange) = .empty;
        errdefer out.deinit(self.alloc);
        try out.ensureTotalCapacityPrecise(self.alloc, n);
        try self.loan_holds.ensureUnusedCapacity(self.alloc, n);
        if (prepare) |p| try p.prepare(p.ctx, n);
        self.resetDataAvailableLocked();
        var write: usize = 0;
        for (self.pending.items) |pc| {
            if (out.items.len < n and self.selects(pc, sample_mask, view_mask, instance_mask, ih_sel.?, maybe_qc)) {
                out.appendAssumeCapacity(pc);
            } else {
                self.pending.items[write] = pc;
                write += 1;
            }
        }
        self.pending.items.len = write;
        // What it took came from the ordered window, which shrinks by as much.
        if (self.ordered_access_watermark) |*wm| wm.* -= out.items.len;
        self.holdInstancesLocked(out.items);
        self.finalizeGenerationRanksLockedPinned(out.items);
        _ = self.outstanding_loans.fetchAdd(out.items.len, .monotonic);
        return self.ownedSlice(*PendingChange, &out);
    }

    /// PRECONDITION_NOT_MET if this reader has any outstanding read-loan
    /// pins, per DDS 1.4 §2.2.2.5.2.6 -- called by `delete_datareader` and
    /// the `delete_contained_entities` cascade before any teardown proceeds.
    pub fn checkDeletePrecondition(self: *Self) DDS.ReturnCode_t {
        if (self.outstanding_loans.load(.acquire) != 0) return DDS.RETCODE_PRECONDITION_NOT_MET;
        return DDS.RETCODE_OK;
    }

    /// Remove and return samples matching the given state masks.
    ///
    /// The caller owns the returned TakenSample.data values and must free them with
    /// the same allocator used to create this DataReaderImpl.
    ///
    /// `max_samples` < 0 means no limit.  `maybe_ih` restricts to a single instance.
    pub fn takeFiltered(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) anyerror!void {
        return self.takeFilteredPrepared(out, sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc, null);
    }

    fn takeFilteredPrepared(
        self: *Self,
        out: *std.ArrayListUnmanaged(TakenSample),
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
        prepare: ?PrepareOutput,
    ) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        defer self.reclaimInstancesLocked();
        self.purgeExpiredLocked();
        const n = self.countSelectedLocked(sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc);
        try self.prepareLocked(TakenSample, out, n, prepare);
        const copies = try self.copyPinnedLocked(n, .{ .ss = sample_mask, .vs = view_mask, .is = instance_mask, .ih = maybe_ih, .qc = maybe_qc });
        defer self.freeCopies(copies);
        self.resetDataAvailableLocked();
        const start = out.items.len;
        var write: usize = 0;
        for (self.pending.items) |pc| {
            const k = out.items.len - start;
            if (k < n and self.selects(pc, sample_mask, view_mask, instance_mask, maybe_ih, maybe_qc)) {
                const info = pc.info;
                const key_hash = pc.key_hash;
                const copy = if (copies.len > 0) copies[k] else null;
                if (copies.len > 0) copies[k] = null;
                out.appendAssumeCapacity(.{ .data = self.takeOutLocked(pc, copy), .info = info, .key_hash = key_hash });
            } else {
                self.pending.items[write] = pc;
                write += 1;
            }
        }
        self.pending.items.len = write;
        // What it took came from the ordered window, which shrinks by as much.
        if (self.ordered_access_watermark) |*wm| wm.* -= out.items.len - start;
        self.finalizeGenerationRanksLocked(out.items[start..]);
    }

    /// Compute a sample's LIFESPAN expiry timestamp on the same clock domain as
    /// `time_mod.nanoTimestamp()` (used by `purgeExpiredLocked`, `hasSelectableData`,
    /// and `restoreLocked`). When either `source_timestamp` is invalid (no-RTC
    /// writer) or this reader has no wall clock (`wall_now.isInvalid()`, where
    /// freestanding `nanoTimestamp()` falls back to monotonic boot time), anchor
    /// expiry to `clock_now_ns` so `now_ns >= expiry_ns` never mixes epochs.
    fn lifespanExpiryNs(
        source_timestamp: history_mod.RtpsTimestamp,
        ls_ns: i64,
        wall_now: time_mod.Time,
        clock_now_ns: i64,
    ) i64 {
        const base_ns: i64 = if (!source_timestamp.isInvalid() and !wall_now.isInvalid())
            source_timestamp.toTime().toNs()
        else
            clock_now_ns;
        return base_ns +| ls_ns;
    }

    /// Purges `pending` samples whose LIFESPAN has expired. Caller holds `mu`.
    fn purgeExpiredLocked(self: *Self) void {
        const now_ns = time_mod.nanoTimestamp();
        var ei: usize = 0;
        while (ei < self.pending.items.len) {
            if (self.pending.items[ei].expiry_ns) |exp| {
                if (now_ns >= exp) {
                    const expired = self.pending.orderedRemove(ei);
                    expired.quiesce.beginTeardown(expired, PendingChange.reallyFree);
                    // One from the ordered window shrinks it.
                    if (self.ordered_access_watermark) |*wm| if (ei < wm.*) {
                        wm.* -= 1;
                    };
                    continue;
                }
            }
            ei += 1;
        }
    }

    /// Whether a read or take with these masks, instance and condition
    /// selects `pc`.
    fn selects(
        self: *const Self,
        pc: *const PendingChange,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) bool {
        return matchesSample(pc, sample_mask, view_mask, instance_mask, maybe_ih) and
            matchesQuery(pc, maybe_qc, self.get_field_fn);
    }

    /// How many samples a read or take selects: at most `max_samples` (< 0:
    /// no limit). Caller holds `mu`.
    fn countSelectedLocked(
        self: *const Self,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) usize {
        // Within an ordered access, only the samples begin_access ordered:
        // a prefix of `pending`, so the first `n` a selection finds are in it.
        return self.countSelectedInLocked(self.pending.items[0..self.orderedWindowLocked()], sample_mask, view_mask, instance_mask, max_samples, maybe_ih, maybe_qc);
    }

    fn countSelectedInLocked(
        self: *const Self,
        items: []const *PendingChange,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        max_samples: i32,
        maybe_ih: ?DDS.InstanceHandle_t,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) usize {
        const limit: usize = if (max_samples < 0) std.math.maxInt(usize) else @intCast(max_samples);
        var n: usize = 0;
        for (items) |pc| {
            if (n >= limit) break;
            if (self.selects(pc, sample_mask, view_mask, instance_mask, maybe_ih, maybe_qc)) n += 1;
        }
        return n;
    }

    /// How many of `pending`'s samples a read or take may select: within an
    /// ordered access (`Subscriber.begin_access`), only those ordered then
    /// (`ordered_access_watermark`). A take lowers the watermark by what it
    /// takes. Caller holds `mu`.
    fn orderedWindowLocked(self: *const Self) usize {
        const wm = self.ordered_access_watermark orelse return self.pending.items.len;
        return @min(wm, self.pending.items.len);
    }

    /// The instance a next-instance read or take selects from: the smallest
    /// handle above `prev` (any, for HANDLE_NIL) with a sample it selects.
    /// Caller holds `mu`.
    fn nextInstanceLocked(
        self: *const Self,
        prev: DDS.InstanceHandle_t,
        sample_mask: DDS.SampleStateMask,
        view_mask: DDS.ViewStateMask,
        instance_mask: DDS.InstanceStateMask,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    ) ?DDS.InstanceHandle_t {
        var target: ?DDS.InstanceHandle_t = null;
        for (self.pending.items[0..self.orderedWindowLocked()]) |pc| {
            const ih = pc.info.instance_handle;
            if (prev != 0 and ih <= prev) continue;
            if (target != null and ih >= target.?) continue;
            if (!self.selects(pc, sample_mask, view_mask, instance_mask, null, maybe_qc)) continue;
            target = ih;
        }
        return target;
    }

    /// Prepares a read's or take's output for `n` samples, and `out` too:
    /// called under `mu` before the read or take changes anything, so its
    /// failure leaves the reader as it was
    /// (docs/design/concurrency/operations.md#admission-and-conversion-capability).
    fn prepareLocked(self: *Self, comptime T: type, out: *std.ArrayListUnmanaged(T), n: usize, prepare: ?PrepareOutput) error{OutOfMemory}!void {
        try out.ensureUnusedCapacity(self.alloc, n);
        if (prepare) |p| try p.prepare(p.ctx, n);
    }

    /// `out`'s items as an owned slice; with `out` filled to its exact
    /// capacity, without allocating.
    fn ownedSlice(self: *Self, comptime T: type, out: *std.ArrayListUnmanaged(T)) error{OutOfMemory}![]T {
        if (out.items.len != out.capacity) return out.toOwnedSlice(self.alloc);
        const items = out.items;
        out.* = .empty;
        return items;
    }

    pub fn toDDSDataReader(self: *Self) DDS.DataReader {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn toEntity(self: *Self) DDS.Entity {
        return .{ .ptr = self, .vtable = &entity_vtable };
    }

    /// Called by participant when a discovered remote writer's QoS is incompatible
    /// with this reader's requested QoS (DDS v1.4 §2.2.4.4).
    /// Updates counters and fires on_requested_incompatible_qos if registered.
    /// May be called while participant.mu is held; must not re-enter participant.
    pub fn notifyIncompatibleQos(ctx: *anyopaque, policy_id: i32) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.mu.lock();
        self.incompat_total_change += 1;
        self.incompat_last_policy = policy_id;
        self.incompat_policies.record(policy_id);
        self.status_changes |= DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS;
        // Release ordering: publishes the plain-field writes above (program
        // order on this thread) to any thread that observes this value via
        // a paired .acquire load, without requiring that thread to take `mu`.
        self.incompat_total.store(self.incompat_total.load(.monotonic) + 1, .release);
        self.mu.unlock();
        self.raise(DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS);
    }

    fn dispatchIncompatibleQos(self: *Self) void {
        // Resolved first, then claimed under `mu` -- see resolveListener.
        // The snapshot is taken under the lock too: reading
        // self.incompat_total/incompat_total_change after unlocking would
        // race a concurrent notifyIncompatibleQos (e.g. two incompatible
        // remote writers discovered around the same time) doing its own
        // locked increment (confirmed via TSan).
        const target = self.resolveListener("on_requested_incompatible_qos", DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS);
        defer if (target) |t| t.release();
        self.mu.lock();
        var status = DDS.RequestedIncompatibleQosStatus{};
        status.total_count = self.incompat_total.load(.monotonic);
        status.total_count_change = self.incompat_total_change;
        status.last_policy_id = self.incompat_last_policy;
        // Borrowed for the callback: listeners copy what they keep.
        var policies: [incompat_policies.id_limit]DDS.QosPolicyCount = undefined;
        status.policies = self.incompat_policies.borrowed(&policies);
        const claimed = self.claimStatusLocked(DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS, target != null);
        if (claimed) self.incompat_total_change = 0;
        self.mu.unlock();
        if (claimed) target.?.invoke(vtable.get_c_abi_handle(self), .{&status});
    }

    /// The matched status update for a writer matched (`added`) or
    /// unmatched, made with its proxy (onWriterMatchingCb,
    /// onWriterUnmatchingCb). Caller holds `mu`.
    fn subscriptionMatchedLocked(self: *Self, remote_handle: DDS.InstanceHandle_t, added: bool) void {
        const delta: i32 = if (added) 1 else -1;
        if (added) {
            self.sub_matched_total += 1;
            self.sub_matched_total_change += 1;
        }
        self.sub_matched_current += delta;
        self.sub_matched_current_change += delta;
        self.sub_matched_last_handle = remote_handle;
        self.status_changes |= DDS.SUBSCRIPTION_MATCHED_STATUS;
    }

    /// Raises on_subscription_matched, if the status is still changed. The
    /// participant's matched notification for this reader, registered after
    /// a match or removal it made: the status itself changed with the
    /// writer's proxy (subscriptionMatchedLocked). Must not be called with
    /// participant.mu held.
    pub fn notifySubscriptionMatched(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.raise(DDS.SUBSCRIPTION_MATCHED_STATUS);
        self.flushPeerEvents(null);
    }

    /// For tests: a writer matched or unmatched, without its proxy, then
    /// raised.
    pub fn recordSubscriptionMatched(self: *Self, remote_handle: DDS.InstanceHandle_t, added: bool) void {
        self.mu.lock();
        self.subscriptionMatchedLocked(remote_handle, added);
        self.mu.unlock();
        self.raise(DDS.SUBSCRIPTION_MATCHED_STATUS);
    }

    fn dispatchSubscriptionMatched(self: *Self) void {
        // Resolved first, then claimed under `mu` -- see resolveListener.
        const target = self.resolveListener("on_subscription_matched", DDS.SUBSCRIPTION_MATCHED_STATUS);
        defer if (target) |t| t.release();
        self.mu.lock();
        // Snapshot while still locked -- building this from self.* after
        // unlocking (an earlier shape here) races vtGetSubMatched, which
        // reads/mutates the same fields under the lock (confirmed via TSan).
        const status = DDS.SubscriptionMatchedStatus{
            .total_count = self.sub_matched_total,
            .total_count_change = self.sub_matched_total_change,
            .current_count = self.sub_matched_current,
            .current_count_change = self.sub_matched_current_change,
            .last_publication_handle = self.sub_matched_last_handle,
        };
        const claimed = self.claimStatusLocked(DDS.SUBSCRIPTION_MATCHED_STATUS, target != null);
        if (claimed) {
            self.sub_matched_total_change = 0;
            self.sub_matched_current_change = 0;
        }
        self.mu.unlock();
        if (claimed) target.?.invoke(vtable.get_c_abi_handle(self), .{&status});
    }

    /// Called by the on_sample_lost DataCallback when GAP processing marks SNs as lost.
    fn onSampleLostCb(ctx: *anyopaque, count: i32) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.notifySampleLost(count);
    }

    pub fn notifySampleLost(self: *Self, count: i32) void {
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.mu.lock();
        self.sample_lost_total += count;
        self.sample_lost_total_change += count;
        self.status_changes |= DDS.SAMPLE_LOST_STATUS;
        self.mu.unlock();
        self.raise(DDS.SAMPLE_LOST_STATUS);
    }

    fn dispatchSampleLost(self: *Self) void {
        // Resolved first, then claimed under `mu` -- see resolveListener.
        const target = self.resolveListener("on_sample_lost", DDS.SAMPLE_LOST_STATUS);
        defer if (target) |t| t.release();
        self.mu.lock();
        // Snapshot while still locked -- see dispatchSubscriptionMatched's
        // matching comment (same bug, same fix, confirmed via TSan).
        const status = DDS.SampleLostStatus{
            .total_count = self.sample_lost_total,
            .total_count_change = self.sample_lost_total_change,
        };
        const claimed = self.claimStatusLocked(DDS.SAMPLE_LOST_STATUS, target != null);
        if (claimed) self.sample_lost_total_change = 0;
        self.mu.unlock();
        if (claimed) target.?.invoke(vtable.get_c_abi_handle(self), .{&status});
    }

    /// Dispatches LIVELINESS_CHANGED after a caller updated it under `mu`
    /// (setting the changed bit there) and raised it. Claims it only if
    /// still changed: a getter in between consumed it.
    fn dispatchLivelinessChanged(self: *Self) void {
        // Resolved first, then claimed under `mu` -- see resolveListener.
        const target = self.resolveListener("on_liveliness_changed", DDS.LIVELINESS_CHANGED_STATUS);
        defer if (target) |t| t.release();
        self.mu.lock();
        // Snapshot while still locked -- see dispatchSubscriptionMatched's
        // matching comment (same bug, same fix, confirmed via TSan).
        const status = DDS.LivelinessChangedStatus{
            .alive_count = self.liveliness_alive_count,
            .not_alive_count = self.liveliness_not_alive_count,
            .alive_count_change = self.liveliness_alive_count_change,
            .not_alive_count_change = self.liveliness_not_alive_count_change,
            .last_publication_handle = self.liveliness_last_handle,
        };
        const claimed = self.claimStatusLocked(DDS.LIVELINESS_CHANGED_STATUS, target != null);
        if (claimed) {
            self.liveliness_alive_count_change = 0;
            self.liveliness_not_alive_count_change = 0;
        }
        self.mu.unlock();
        if (claimed) target.?.invoke(vtable.get_c_abi_handle(self), .{&status});
    }

    /// Fire on_requested_deadline_missed if the listener is registered for it.
    /// Only called from checkTimersFn, with participant.mu NOT held -- see
    /// that function's doc comment.
    pub fn notifyDeadlineMissed(self: *Self) void {
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        self.mu.lock();
        self.deadline_missed_total += 1;
        self.deadline_missed_total_change += 1;
        self.status_changes |= DDS.REQUESTED_DEADLINE_MISSED_STATUS;
        self.mu.unlock();
        self.raise(DDS.REQUESTED_DEADLINE_MISSED_STATUS);
    }

    fn dispatchDeadlineMissed(self: *Self) void {
        // Resolved first, then claimed under `mu` -- see resolveListener.
        const target = self.resolveListener("on_requested_deadline_missed", DDS.REQUESTED_DEADLINE_MISSED_STATUS);
        defer if (target) |t| t.release();
        self.mu.lock();
        // Snapshot while still locked -- see dispatchSubscriptionMatched's
        // matching comment (same bug, same fix, confirmed via TSan).
        var status = DDS.RequestedDeadlineMissedStatus{};
        status.total_count = self.deadline_missed_total;
        status.total_count_change = self.deadline_missed_total_change;
        const claimed = self.claimStatusLocked(DDS.REQUESTED_DEADLINE_MISSED_STATUS, target != null);
        if (claimed) self.deadline_missed_total_change = 0;
        self.mu.unlock();
        if (claimed) target.?.invoke(vtable.get_c_abi_handle(self), .{&status});
    }

    /// Registered alongside checkTimersFn so that participant.checkTimers()
    /// can hold a quiesce reference across its own unlock-then-dispatch
    /// window, not just the one checkTimersFn takes internally below. A raw
    /// `ctx` pointer copied out of the participant's map while `mu` is held
    /// isn't itself protected from becoming dangling before checkTimersFn
    /// ever runs -- EntityQuiesce can't protect a pointer that's already
    /// invalid before acquire() is called on it (see entity_quiesce.zig's
    /// module doc comment). Calling this (while `mu` is still held, so the
    /// entity is provably still live) and holding it until after `check`
    /// returns closes that gap.
    pub fn quiesceAcquireFn(ctx: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.quiesce.acquire();
    }

    pub fn quiesceReleaseFn(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.quiesce.release(self, reallyDeinit);
    }

    /// Called by participant.checkTimers() for each active reader.
    /// Checks DEADLINE and LIVELINESS lease expiry, firing notifications when
    /// thresholds are exceeded, and purges what READER_DATA_LIFECYCLE says to.
    /// Called with participant.mu NOT held (checkTimers() collects the due
    /// callbacks under the lock, then releases it before calling any of
    /// them) -- safe for this (and the deadline and liveliness listeners
    /// below, which this may call) to re-enter the participant, e.g. if a
    /// user listener reacts to a deadline-missed notification by deleting
    /// the reader/participant.
    pub fn checkTimersFn(ctx: *anyopaque, now_ns: i64) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);

        // DEADLINE check.
        const period_ns = self.deadline_ns.load(.monotonic);
        if (period_ns > 0) {
            const last = self.last_received_ns.load(.monotonic);
            if (now_ns - last >= period_ns) {
                self.last_received_ns.store(now_ns, .monotonic);
                self.notifyDeadlineMissed();
            }
        }

        // LIVELINESS lease expiry check.
        self.mu.lock();
        var liveliness_changed = false;
        var it = self.writer_liveliness.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (!entry.is_alive) continue;
            if (entry.lease_ns <= 0) continue;
            if (now_ns - entry.last_alive_ns >= entry.lease_ns) {
                entry.is_alive = false;
                self.liveliness_alive_count -= 1;
                self.liveliness_alive_count_change -= 1;
                self.liveliness_not_alive_count += 1;
                self.liveliness_not_alive_count_change += 1;
                self.liveliness_last_handle = self.publicationHandleLocked(kv.key_ptr.*);
                self.status_changes |= DDS.LIVELINESS_CHANGED_STATUS;
                liveliness_changed = true;
            }
        }
        self.purgeDueLocked(now_ns);
        self.mu.unlock();
        if (liveliness_changed) self.raise(DDS.LIVELINESS_CHANGED_STATUS);
    }

    /// The earliest time `checkTimersFn` would report anything, or null.
    pub fn nextTimerDueFn(ctx: *anyopaque) ?i64 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var next: ?i64 = null;
        const period_ns = self.deadline_ns.load(.monotonic);
        if (period_ns > 0) next = self.last_received_ns.load(.monotonic) + period_ns;
        self.mu.lock();
        defer self.mu.unlock();
        var it = self.writer_liveliness.valueIterator();
        while (it.next()) |entry| {
            if (!entry.is_alive or entry.lease_ns <= 0) continue;
            const due = entry.last_alive_ns + entry.lease_ns;
            next = if (next) |n| @min(n, due) else due;
        }
        if (self.nextPurgeDueLocked()) |due| next = if (next) |n| @min(n, due) else due;
        return next;
    }

    fn timersChanged(self: *Self) void {
        if (self.timers_changed) |h| h.run(h.ctx);
    }

    /// Registered with the participant (see participant.zig's
    /// subRegisterReaderGetFieldRefresh / ActiveReader.refresh_get_field) so
    /// that re-registering TypeSupport for this reader's type can push the
    /// new get_field getter in -- without this, get_field_fn (and
    /// cft_filter.get_field_fn, if this reader was created against a
    /// ContentFilteredTopic) would keep pointing at the old TypeSupport's
    /// ctx after registerTypeSupport() frees it, and the next CFT/
    /// QueryCondition evaluation would dereference freed memory.
    pub fn refreshGetFieldFn(ctx: *anyopaque, new_get_field: ?filter_mod.CdrFieldGetter, key_hashers: history_mod.KeyHashers) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        // get_field_fn and cft_filter are read under self.mu everywhere else
        // (on_receive's CFT check, readFiltered/takeFiltered's QueryCondition
        // evaluation) -- take it here too, or a concurrent evaluation can
        // observe a torn/inconsistent write to either field.
        if (new_get_field) |getter| if (getter.retain) |retain| retain(getter.ctx);
        self.mu.lock();
        const old = self.get_field_fn;
        defer if (old) |getter| if (getter.release) |release| release(getter.ctx);
        defer self.mu.unlock();
        self.get_field_fn = new_get_field;
        self.key_hashers = key_hashers;
        // Always derive cft_filter from cft_ptr (immutable, set once at
        // creation) rather than mutating/dropping a previously-built
        // CftFilterState -- CftFilterState.get_field_fn is non-optional, so
        // there's no shape for "CFT but no getter", but dropping cft_ptr
        // along with it (as a prior version of this function did) would
        // permanently disable CFT filtering for this reader the moment a
        // TypeSupport re-registration transiently had no get_field, even if
        // a later re-registration brought one back.
        if (self.cft_ptr) |cft_ptr| {
            self.cft_filter = if (new_get_field) |gf|
                .{ .cft_ptr = cft_ptr, .get_field_fn = gf }
            else
                null;
        }
    }

    // ── Entity vtable ─────────────────────────────────────────────────────────

    pub const entity_vtable = DDS.Entity.Vtable{
        .enable = vtEnable,
        .get_statuscondition = vtGetStatusCond,
        .get_status_changes = vtGetStatusChanges,
        .get_instance_handle = vtGetHandle,
        .deinit = vtDeinit,
        .get_c_abi_handle = vtGetCAbiHandle,
        .get_allocator = vtGetAllocator,
    };

    // ── DDS.DataReader vtable ─────────────────────────────────────────────────

    pub const vtable = DDS.DataReader.Vtable{
        .enable = vtEnable,
        .get_statuscondition = vtGetStatusCond,
        .get_status_changes = vtGetStatusChanges,
        .get_instance_handle = vtGetHandle,
        .create_readcondition = vtCreateReadCondition,
        .create_querycondition = vtCreateQueryCondition,
        .delete_readcondition = vtDeleteReadCondition,
        .delete_contained_entities = vtDeleteContained,
        .set_qos = vtSetQos,
        .get_qos = vtGetQos,
        .set_listener = vtSetListener,
        .get_listener = vtGetListener,
        .get_topicdescription = vtGetTopicDesc,
        .get_subscriber = vtGetSubscriber,
        .get_sample_rejected_status = vtGetSampleRejected,
        .get_liveliness_changed_status = vtGetLivelinessChanged,
        .get_requested_deadline_missed_status = vtGetDeadlineMissed,
        .get_requested_incompatible_qos_status = vtGetIncompatQos,
        .get_subscription_matched_status = vtGetSubMatched,
        .get_sample_lost_status = vtGetSampleLost,
        .wait_for_historical_data = vtWaitForHistorical,
        .get_matched_publications = vtGetMatchedPubs,
        .get_matched_publication_data = vtGetMatchedPubData,
        .take_raw = vtTakeRaw,
        .read_raw = vtReadRaw,
        .take_next_instance_raw = vtTakeNextInstanceRaw,
        .read_next_instance_raw = vtReadNextInstanceRaw,
        .return_loan_raw = vtReturnLoanRaw,
        .return_loan_raw_failed = vtReturnLoanRawFailed,
        .set_keep_undecodable = vtSetKeepUndecodable,
        .deinit = vtDeinit,
        .get_c_abi_handle = vtGetCAbiHandle,
        .get_allocator = vtGetAllocator,
        .as_Entity = vtAsEntity,
    };

    /// One `CAbiViews` value for the whole object, covering all three
    /// interface views it presents (Entity, DataReader, and — via
    /// `extensions.zig`'s `readerGetCAbiHandleZzdds`, which shares this same
    /// `c_abi` field/`views` value — ZZDDS.DataReader too). See
    /// `GuardConditionImpl.views`'s identical-shape doc comment for the
    /// general mechanism.
    pub const views = ZZDDS.DataReader.CAbiViews{
        .base = .{
            .base = .{ .flat_vtable = &entity_vtable },
            .flat_vtable = &vtable,
        },
        .flat_vtable = &extensions_mod.reader_vtable,
    };

    fn vtGetCAbiHandle(ctx: *anyopaque) *anyopaque {
        const self = cast(ctx);
        return self.c_abi.get(self.alloc, ctx, &views);
    }

    fn vtGetAllocator(ctx: *anyopaque) std.mem.Allocator {
        return cast(ctx).alloc;
    }

    fn vtAsEntity(ctx: *anyopaque) DDS.Entity {
        return .{ .ptr = ctx, .vtable = &entity_vtable };
    }

    fn vtEnable(ctx: *anyopaque) DDS.ReturnCode_t {
        const self = cast(ctx);
        if (self.deleted()) return DDS.RETCODE_ALREADY_DELETED;
        if (self.enabled.load(.acquire)) return DDS.RETCODE_OK;
        if (nil.isNil(self.subscriber)) return DDS.RETCODE_PRECONDITION_NOT_MET;
        const sub_: *subscriber_mod.SubscriberImpl = @ptrCast(@alignCast(self.subscriber.ptr));
        if (!sub_.enabled.load(.acquire)) return DDS.RETCODE_PRECONDITION_NOT_MET;
        // Prepared at creation, and again by each change since, so its
        // announcement cannot fail.
        // Only the call that enables it announces it.
        if (self.enabled.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return DDS.RETCODE_OK;
        sub_.announceDataReader(self.instance_handle);
        return DDS.RETCODE_OK;
    }

    /// NOT_ENABLED precondition, mirroring participant.zig's identical helper.
    /// Deleted: only an outstanding loan keeps a deleted reader's handle
    /// usable (see `retireHandles`), and only so the loan can come back.
    /// The zzdds extension view (src/c_abi/extensions.zig) checks it too.
    pub fn deleted(self: *Self) bool {
        return self.quiesce.tearingDown();
    }

    /// ALREADY_DELETED for a deleted reader, else NOT_ENABLED until enabled.
    fn checkEnabledPrecondition(self: *Self) DDS.ReturnCode_t {
        if (self.deleted()) return DDS.RETCODE_ALREADY_DELETED;
        return self.checkEnabled();
    }

    /// For returning a loan, which a deleted reader still takes.
    fn checkEnabled(self: *Self) DDS.ReturnCode_t {
        return if (self.enabled.load(.acquire)) DDS.RETCODE_OK else DDS.RETCODE_NOT_ENABLED;
    }

    fn vtGetStatusCond(ctx: *anyopaque) DDS.StatusCondition {
        const self = cast(ctx);
        if (self.deleted()) return nil.nil_status_condition;
        if (self.status_cond) |sc| return sc.toDDSStatusCondition();
        return nil.nil_status_condition;
    }

    fn vtGetStatusChanges(ctx: *anyopaque) DDS.StatusMask {
        const self = cast(ctx);
        if (self.deleted()) return 0;
        self.mu.lock();
        defer self.mu.unlock();
        return self.status_changes;
    }

    fn vtGetHandle(ctx: *anyopaque) DDS.InstanceHandle_t {
        const self = cast(ctx);
        if (self.deleted()) return DDS.HANDLE_NIL;
        return self.instance_handle;
    }

    fn vtCreateReadCondition(
        ctx: *anyopaque,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
    ) DDS.ReadCondition {
        if (cast(ctx).deleted()) return nil.nil_readcondition;
        const self = cast(ctx);
        // Without this, a create racing this reader's own deinit() could
        // track a new condition into read_conditions after reallyDeinit()
        // already snapshotted-and-cleared it (never torn down, holding a
        // reader_ctx pointing at freed memory once the reader is gone) --
        // or race the snapshot itself, corrupting read_conditions's
        // internal ArrayList fields with no synchronization at all. Holding
        // a quiesce reference across trackReadCondition() below guarantees
        // reallyDeinit() (which only runs once the last reference is
        // released) can't observe a half-updated list, and can't run at
        // all until this create has either tracked the condition or given
        // up -- so it's always still in the loop reallyDeinit() sees when
        // teardown didn't already win the race.
        if (!self.quiesce.acquire()) return nil.nil_readcondition;
        defer self.quiesce.release(self, reallyDeinit);
        const rc = waitset.ReadConditionImpl.init(
            self.alloc,
            self.toDDSDataReader(),
            sample_states,
            view_states,
            instance_states,
            hasPendingDataFn,
            self,
            addDataNotifier,
            removeDataNotifier,
            removeReadCondition,
            readerQuiesceAcquire,
            readerQuiesceRelease,
        ) catch return nil.nil_readcondition;
        if (!self.trackReadCondition(rc.toCondition())) {
            rc.deinit();
            return nil.nil_readcondition;
        }
        return rc.toDDSReadCondition();
    }

    fn vtCreateQueryCondition(
        ctx: *anyopaque,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
        query_expression: [*:0]const u8,
        query_parameters: ?*const DDS.StringSeq,
    ) DDS.QueryCondition {
        if (cast(ctx).deleted()) return nil.nil_querycondition;
        const self = cast(ctx);
        const qe_s = std.mem.span(query_expression);
        // A non-empty expression requires field-level access to evaluate.
        // If no TypeSupport is registered for this reader's type, the filter
        // cannot be evaluated and would silently pass every sample.  Return NIL
        // rather than creating a condition that does nothing.
        if (qe_s.len > 0 and self.get_field_fn == null)
            return nil.nil_querycondition;
        // See vtCreateReadCondition's comment: same race, same fix.
        if (!self.quiesce.acquire()) return nil.nil_querycondition;
        defer self.quiesce.release(self, reallyDeinit);
        const empty_seq = DDS.StringSeq{};
        const qc = waitset.QueryConditionImpl.init(
            self.alloc,
            self.toDDSDataReader(),
            sample_states,
            view_states,
            instance_states,
            qe_s,
            if (query_parameters) |p| p.* else empty_seq,
            hasPendingDataFn,
            self,
            addDataNotifier,
            removeDataNotifier,
            removeReadCondition,
            readerQuiesceAcquire,
            readerQuiesceRelease,
        ) catch return nil.nil_querycondition;
        if (!self.trackReadCondition(qc.toCondition())) {
            qc.deinit();
            return nil.nil_querycondition;
        }
        return qc.toDDSQueryCondition();
    }

    /// Records a newly-created ReadCondition/QueryCondition so reallyDeinit()
    /// can tear it down safely if the app deletes this reader without first
    /// calling delete_readcondition() on it. Returns false on allocation
    /// failure -- the caller must not hand the condition back to the app in
    /// that case (see vtCreateReadCondition/vtCreateQueryCondition): an
    /// untracked condition would survive the reader's own teardown holding
    /// a reader_ctx/remove_notify_fn pointing at freed memory, since nothing
    /// would tear it down along with the reader.
    fn trackReadCondition(self: *Self, cond: DDS.Condition) bool {
        self.mu.lock();
        defer self.mu.unlock();
        self.read_conditions.append(self.alloc, cond) catch return false;
        // A create admitted before close() can reach tracking after deinit's
        // retirement pass. Serialize both cases with mu: either that pass
        // sees this entry, or we retire it here and leave it for final cleanup.
        if (self.quiesce.tearingDown()) {
            const rc: *waitset.ReadConditionImpl = @ptrCast(@alignCast(cond.ptr));
            rc.retireHandle();
        }
        return true;
    }

    /// Called by ReadConditionImpl/QueryConditionImpl's own deinit() — not by
    /// vtDeleteReadCondition directly — so this list stays correct whether a
    /// condition is destroyed via delete_readcondition() or a direct
    /// .deinit() call on the handle (both are valid; WaitSet/GuardCondition
    /// have no "delete" op at all and are only ever destroyed the latter way).
    /// ctx is a *DataReaderImpl; ptr matches a tracked DDS.Condition's own .ptr.
    pub fn removeReadCondition(ctx: *anyopaque, cond_ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        for (self.read_conditions.items, 0..) |c, i| {
            if (c.ptr == cond_ptr) {
                _ = self.read_conditions.swapRemove(i);
                return;
            }
        }
    }

    fn vtDeleteReadCondition(ctx: *anyopaque, a_condition: DDS.ReadCondition) DDS.ReturnCode_t {
        // Its conditions went with it.
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        // A NULL condition from C arrives as the nil.
        if (nil.isNil(a_condition)) return DDS.RETCODE_BAD_PARAMETER;
        // Destroy the condition via its vtable — ReadConditionImpl.deinit()/
        // QueryConditionImpl.deinit() hold the owning reader's quiesce
        // reference themselves now (see waitset.zig), so this call can't
        // race reallyDeinit()'s bulk loop regardless of caller -- no guard
        // needed at this specific call site anymore. Also detaches from any
        // WaitSet that still has it attached and removes it from this
        // reader's read_conditions tracking list.
        a_condition.deinit();
        return DDS.RETCODE_OK;
    }

    /// Deletes this reader's ReadConditions and QueryConditions
    /// (§2.2.2.5.3.31), each as delete_readcondition does. A disabled
    /// reader takes this too: it is a factory operation (§2.2.2.1.1.7).
    fn vtDeleteContained(ctx: *anyopaque) DDS.ReturnCode_t {
        const self = cast(ctx);
        // Held throughout, as delete_readcondition holds it for its one
        // condition, so this reader's deletion cannot reach reallyDeinit
        // part way through: each condition is either still listed, for
        // reallyDeinit to free, or taken here and freed before release.
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);
        while (true) {
            self.mu.lock();
            const cond = self.read_conditions.pop() orelse {
                self.mu.unlock();
                break;
            };
            self.mu.unlock();
            // Not the condition's deinit(): its own acquire fails once this
            // reader's deletion has begun, leaving it neither listed nor freed.
            const rc: *waitset.ReadConditionImpl = @ptrCast(@alignCast(cond.ptr));
            if (rc.owner_qc) |qc| qc.deinitAssumeReaderQuiescing() else rc.deinitAssumeReaderQuiescing();
        }
        return DDS.RETCODE_OK;
    }

    /// The immutable policies cannot change, even before `enable`: the
    /// protocol endpoint was made with them. A change to the others has the
    /// announcement prepared again first: should that fail, nothing changes
    /// and the call returns OUT_OF_RESOURCES. Enabled, the DataReader is then
    /// announced again
    /// (docs/design/concurrency/architecture.md#local-endpoint-publication-announcement-and-disposal).
    fn vtSetQos(ctx: *anyopaque, qos: *const DDS.DataReaderQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        // Preparing raises the incompatibilities the change causes, whose
        // listener may delete this reader before the change is made: held
        // until it is, as a deletion meanwhile frees it only on release.
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);
        const parent: ?*subscriber_mod.SubscriberImpl = if (nil.isNil(self.subscriber)) null else @ptrCast(@alignCast(self.subscriber.ptr));
        {
            // Prepared and made under `qos_mu`, so `qos` is what was
            // prepared last. Released before the quiesce reference, whose
            // release may free it.
            self.qos_mu.lock();
            defer self.qos_mu.unlock();
            if (!qos_change.consistent(DDS.DataReaderQos, qos)) return DDS.RETCODE_INCONSISTENT_POLICY;
            if (qos_change.readerImmutableChanged(&self.qos, qos)) return DDS.RETCODE_IMMUTABLE_POLICY;
            if (qos_change.eql(DDS.DataReaderQos, &self.qos, qos)) return DDS.RETCODE_OK;
            var new_qos = qos.clone(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
            if (parent) |p| p.prepareDataReaderQos(self.instance_handle, &new_qos) catch {
                new_qos.deinit(self.alloc);
                return DDS.RETCODE_OUT_OF_RESOURCES;
            };
            // Deleted meanwhile: its deletion retracted what was prepared.
            if (self.quiesce.tearingDown()) {
                new_qos.deinit(self.alloc);
                return DDS.RETCODE_ALREADY_DELETED;
            }
            // Only the changeable policies: the others are read without
            // `qos_mu`.
            qos_change.swapReaderChangeable(&self.qos, &new_qos);
            new_qos.deinit(self.alloc);
            self.cacheChangeable();
            // A shorter deadline or autopurge delay may fall due sooner.
            self.timersChanged();
        }
        // Announced without `qos_mu`: a change made while this is announced
        // is announced after it (DomainParticipantImpl.beginAnnouncingLocked).
        if (parent) |p| if (self.enabled.load(.acquire)) p.announceDataReader(self.instance_handle);
        return DDS.RETCODE_OK;
    }

    /// Copies into `deadline_ns`, `tbf_ns` and the autopurge delays what they
    /// cache of `qos`.
    fn cacheChangeable(self: *Self) void {
        const dl = self.qos.deadline.period;
        self.deadline_ns.store(if (durationIsActive(dl)) durationNs(dl) else 0, .monotonic);
        const sep = self.qos.time_based_filter.minimum_separation;
        self.tbf_ns.store(durationNs(sep), .monotonic);
        const rdl = self.qos.reader_data_lifecycle;
        const nowriter = rdl.autopurge_nowriter_samples_delay;
        self.autopurge_nowriter_ns.store(if (durationIsActive(nowriter)) durationNs(nowriter) else 0, .monotonic);
        const disposed = rdl.autopurge_disposed_samples_delay;
        self.autopurge_disposed_ns.store(if (durationIsActive(disposed)) durationNs(disposed) else 0, .monotonic);
    }

    fn vtGetQos(ctx: *anyopaque, qos: *DDS.DataReaderQos) DDS.ReturnCode_t {
        const self = cast(ctx);
        if (self.deleted()) return DDS.RETCODE_ALREADY_DELETED;
        self.qos_mu.lock();
        defer self.qos_mu.unlock();
        qos.* = self.qos.clone(self.alloc) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        return DDS.RETCODE_OK;
    }

    fn vtSetListener(ctx: *anyopaque, a_listener: ?*const DDS.DataReaderListener, mask: DDS.StatusMask) DDS.ReturnCode_t {
        const self = cast(ctx);
        // A callback the setter waits for may delete this reader: the
        // reference keeps it until the setter is done with it.
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);
        const swap_rc = self.swapListenerEx(listenerExFromBase(if (a_listener) |l| l.* else DDS.noop_DataReaderListener), mask);
        if (swap_rc != DDS.RETCODE_OK) return swap_rc;

        // DDS status conditions/listeners are level-triggered, not
        // edge-triggered: enabling a listener for a status that's *already*
        // active must notify immediately, not silently wait for the next
        // state transition that may never come. Without this, data that
        // arrives (and is cached) before an application finishes wiring up
        // its listener is never delivered via the listener path at all --
        // a real, not hypothetical, gap for any app that defers
        // set_listener() until after its own state init (to avoid
        // dispatching into not-yet-initialized state on create_datareader's
        // own listener param). Found via zzdds-examples' `catchup` example:
        // the publisher's historical batch can fully arrive and populate
        // the cache before set_listener() ever runs, and
        // wait_for_historical_data() (which tracks RTPS-level delivery, not
        // listener dispatch) then reports success while the application's
        // own listener-driven bookkeeping stays empty. Scoped to
        // DATA_AVAILABLE_STATUS specifically: unlike every other status
        // kind here, its listener callback carries no status-data argument
        // to reconstruct, so firing it retroactively (as a "go check now")
        // has a clean semantic that the others don't.
        self.mu.lock();
        const data_available_now = self.status_changes & DDS.DATA_AVAILABLE_STATUS != 0;
        self.mu.unlock();
        if (mask & DDS.DATA_AVAILABLE_STATUS != 0 and data_available_now) {
            if (!self.listeners.post(DDS.DATA_AVAILABLE_STATUS)) _ = self.dispatchDataAvailable();
        }
        return DDS.RETCODE_OK;
    }

    fn vtGetListener(ctx: *anyopaque) DDS.DataReaderListener {
        const self = cast(ctx);
        if (self.deleted()) return nil.nil_dr_listener;
        self.listener_mu.lock();
        defer self.listener_mu.unlock();
        return listener_box_mod.handOut(baseFromListenerEx(self.listener_ex_box.listener));
    }

    /// Backs `zzdds::DataReader::set_listener_ex` (see
    /// src/c_abi/extensions.zig). As in vtSetListener, a reader already being
    /// deleted rejects the registration, which stays the caller's.
    pub fn setListenerEx(self: *Self, listener_ex: ZZDDS.DataReaderListenerEx, mask: DDS.StatusMask) DDS.ReturnCode_t {
        if (!self.quiesce.acquire()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.quiesce.release(self, reallyDeinit);
        return self.swapListenerEx(listener_ex, mask);
    }

    fn swapListenerEx(self: *Self, new_listener_ex: ZZDDS.DataReaderListenerEx, mask: DDS.StatusMask) DDS.ReturnCode_t {
        // Owns the registration it was given (`adopt`): on failure the
        // old one stays installed and this one is released.
        const new_box = ListenerBox(ZZDDS.DataReaderListenerEx).adopt(self.alloc, new_listener_ex) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        const upto = blk: {
            self.listener_mu.lock();
            defer self.listener_mu.unlock();
            const seq = self.retired_listeners.installLocked(&self.listener_ex_box, new_box);
            self.has_match_cb.store(new_listener_ex.on_writer_match_changed != null, .release);
            break :blk seq;
        };
        @atomicStore(DDS.StatusMask, &self.listener_mask, mask, .monotonic);
        // From application code, returns once no callback uses what it
        // replaced (docs/design/concurrency/listeners.md#replacement-completion).
        self.retired_listeners.drain(self.alloc, &self.listener_mu, upto, !listener_lane.inCallbackChain());
        return DDS.RETCODE_OK;
    }

    /// Call with no lock held. Returns a box the caller may safely read/
    /// dispatch through with no lock held; must call `releaseRef` on it when
    /// done (see listener_box.zig). `pub`: also used by `subscriber.zig`'s
    /// coherent-access batch dispatch, which snapshots multiple readers'
    /// listeners under `subscriber.mu` before firing any of them.
    pub fn acquireListener(self: *Self) *ListenerBox(ZZDDS.DataReaderListenerEx) {
        self.listener_mu.lock();
        defer self.listener_mu.unlock();
        return self.listener_ex_box.acquireLocked();
    }

    /// Registered directly on the ProtocolReader (see subscriber.zig's
    /// create_datareader) — this signal is purely RTPS-internal (a HEARTBEAT
    /// whose readerId names this reader, or immediate at match for
    /// BEST_EFFORT) and needs no SEDP/participant bookkeeping, unlike
    /// notifySubscriptionMatched. Not a DDS.StatusMask status: no counters,
    /// no StatusCondition wakeup — this is a vendor extension callback only.
    pub fn notifyWriterProtocolReady(ctx: *anyopaque, writer_guid: Guid, ready: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!self.quiesce.acquire()) return;
        defer self.quiesce.release(self, reallyDeinit);
        // A writer is reported ready after its match: see the writer's
        // notifyReaderProtocolReady.
        if (ready) {
            self.mu.lock();
            const match_pending = self.status_changes & DDS.SUBSCRIPTION_MATCHED_STATUS != 0;
            self.mu.unlock();
            if (match_pending) self.raise(DDS.SUBSCRIPTION_MATCHED_STATUS);
        }
        self.flushPeerEvents(.{ .kind = .ready, .guid = writer_guid, .ready = ready });
    }

    fn dispatchOrPostEvent(self: *Self, event: listener_lane.ReadyEvent) void {
        if (!self.listeners.postReady(event)) dispatchReadyFn(self, event);
    }

    fn isGuidBlockedLocked(self: *const Self, guid: Guid) bool {
        for (self.pending_match_events.items) |ev| {
            if (ev.awaiting_not_ready and ev.guid.eql(guid)) return true;
        }
        return false;
    }

    /// Extracts all unblocked peer transitions under `mu`, optionally
    /// releasing the oldest pending not-ready barrier for `release_not_ready_for`.
    /// Entries blocked on a pending `ready(false)` — and any later entries for
    /// the same peer GUID — stay queued in order.
    fn takeUnblockedMatchEventsLocked(
        self: *Self,
        out: *std.ArrayListUnmanaged(listener_lane.ReadyEvent),
        release_not_ready_for: ?Guid,
    ) void {
        if (release_not_ready_for) |g| {
            for (self.pending_match_events.items) |*ev| {
                if (ev.guid.eql(g) and ev.kind == .match and !ev.flag and ev.awaiting_not_ready) {
                    ev.awaiting_not_ready = false;
                    break;
                }
            }
        }
        out.ensureUnusedCapacity(self.alloc, self.pending_match_events.items.len) catch return;
        var kept: usize = 0;
        for (self.pending_match_events.items) |ev| {
            var blocked = ev.awaiting_not_ready;
            if (!blocked) {
                for (self.pending_match_events.items[0..kept]) |k| {
                    if (k.guid.eql(ev.guid)) {
                        blocked = true;
                        break;
                    }
                }
            }
            if (blocked) {
                self.pending_match_events.items[kept] = ev;
                kept += 1;
            } else {
                out.appendAssumeCapacity(.{ .kind = ev.kind, .guid = ev.guid, .ready = ev.flag });
            }
        }
        self.pending_match_events.items.len = kept;
    }

    /// Drains unblocked per-peer match transitions alongside an optional
    /// protocol-ready transition onto `self.listeners`: `ready=true` queues
    /// strictly after unblocked matches (or defers behind its peer's pending
    /// `ready=false` barrier if a rematch raced departure), while `ready=false`
    /// queues first and releases its matching departure event strictly after it.
    fn flushPeerEvents(self: *Self, ready_event: ?listener_lane.ReadyEvent) void {
        const has_group = self.listeners.group != null;
        if (has_group) self.match_event_mu.lock();
        defer if (has_group) self.match_event_mu.unlock();
        var batch: std.ArrayListUnmanaged(listener_lane.ReadyEvent) = .empty;
        defer batch.deinit(self.alloc);
        if (ready_event) |ev| {
            if (!ev.ready) {
                self.dispatchOrPostEvent(ev);
                self.mu.lock();
                self.takeUnblockedMatchEventsLocked(&batch, ev.guid);
                self.mu.unlock();
                for (batch.items) |m| self.dispatchOrPostEvent(m);
                return;
            }
        }
        var deferred_ready = false;
        self.mu.lock();
        if (ready_event) |ev| {
            if (self.isGuidBlockedLocked(ev.guid)) {
                self.pending_match_events.append(self.alloc, .{
                    .kind = .ready,
                    .guid = ev.guid,
                    .flag = true,
                }) catch {};
                deferred_ready = true;
            }
        }
        self.takeUnblockedMatchEventsLocked(&batch, null);
        self.mu.unlock();
        for (batch.items) |m| self.dispatchOrPostEvent(m);
        if (!deferred_ready) if (ready_event) |ev| self.dispatchOrPostEvent(ev);
    }

    fn dispatchReadyFn(ctx: *anyopaque, event: listener_lane.ReadyEvent) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const box = self.acquireListener();
        defer box.releaseRef(self.alloc);
        const maybe_cb = switch (event.kind) {
            .ready => box.listener.on_reliable_writer_ready,
            .match => box.listener.on_writer_match_changed,
        };
        if (maybe_cb) |cb| {
            if (!listener_lane.admit(box)) return;
            listener_box_mod.enterCall();
            defer listener_box_mod.leaveCall();
            cb(self.publicationHandle(event.guid), event.ready, box.listener.listener_data);
        }
    }

    /// Wakes the StatusCondition for `kind`, which the caller changed, then
    /// raises its listener: queued on the participant's listener context
    /// when there is one, otherwise invoked here. The caller holds no lock
    /// and this reader's `quiesce`.
    fn raise(self: *Self, kind: DDS.StatusMask) void {
        if (self.status_cond) |sc| sc.notifyWakeup();
        if (!self.listeners.post(kind)) dispatchStatusFn(self, kind);
    }

    /// Resolves, claims and invokes the listener for status `kind`.
    fn dispatchStatusFn(ctx: *anyopaque, kind: DDS.StatusMask) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        switch (kind) {
            DDS.DATA_AVAILABLE_STATUS => _ = self.dispatchDataAvailable(),
            listener_lane.NOTIFY_DATA_AVAILABLE => _ = self.dispatchReaderDataAvailable(),
            DDS.SAMPLE_REJECTED_STATUS => self.dispatchSampleRejected(),
            DDS.SAMPLE_LOST_STATUS => self.dispatchSampleLost(),
            DDS.SUBSCRIPTION_MATCHED_STATUS => self.dispatchSubscriptionMatched(),
            DDS.LIVELINESS_CHANGED_STATUS => self.dispatchLivelinessChanged(),
            DDS.REQUESTED_DEADLINE_MISSED_STATUS => self.dispatchDeadlineMissed(),
            DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS => self.dispatchIncompatibleQos(),
            else => unreachable,
        }
    }

    fn StatusCb(comptime field: []const u8) type {
        return listener_fallback.Callback(DDS.DataReaderListener, field);
    }

    /// The callback for `field` (a `DDS.DataReaderListener` callback) from
    /// the nearest level of the DDS 1.4 §2.2.4.1.5 "nearest enclosing
    /// non-null listener" chain: this reader, its Subscriber, then its
    /// DomainParticipant. Not yet invoked, or null when no level has one or
    /// its identity is running elsewhere (`listener_lane.admit`);
    /// whichever level runs, it is invoked with this reader's own handle. The status notifiers
    /// update the status under `mu` and `raise` it; its dispatch resolves,
    /// then claims it under `mu` (`claimStatusLocked`) and invokes after
    /// unlocking, so the claim snapshots and resets the status at one boundary
    /// (`docs/design/concurrency/listeners.md#status-ordering-requirements`):
    /// an update during the callback stays pending, and a getter that runs
    /// first takes the change instead of the listener. Release the result
    /// with no lock held. The caller holds this reader's `quiesce`.
    fn resolveListener(self: *Self, comptime field: []const u8, bit: DDS.StatusMask) ?listener_fallback.Resolved(StatusCb(field)) {
        const mask = @atomicLoad(DDS.StatusMask, &self.listener_mask, .monotonic);
        const r = listener_fallback.resolveBox(StatusCb(field), field, mask, bit, self.acquireListener(), self.alloc) orelse blk: {
            if (nil.isNil(self.subscriber)) return null;
            const sub: *subscriber_mod.SubscriberImpl = @ptrCast(@alignCast(self.subscriber.ptr));
            break :blk sub.resolveReaderFallback(StatusCb(field), field, bit) orelse return null;
        };
        // Its identity running elsewhere parks this turn: nothing to invoke.
        if (!listener_lane.admit(r)) {
            r.release();
            return null;
        }
        return r;
    }

    /// With `mu` held: claims status `bit` for a listener `resolved`, if it
    /// is still changed (a getter may have consumed it since the update).
    /// The caller snapshots the status and, when this returns true, resets
    /// its change fields before unlocking. Clears the changed bit.
    fn claimStatusLocked(self: *Self, bit: DDS.StatusMask, resolved: bool) bool {
        if (!resolved or self.status_changes & bit == 0) return false;
        self.status_changes &= ~bit;
        return true;
    }

    /// With `mu` held: resets DATA_AVAILABLE for a read or take (any
    /// variant), which DDS 1.4 §2.2.4.2.2 resets on every call, whatever it
    /// returns. Samples left in the cache don't keep it set; a ReadCondition
    /// is how to wait on those
    /// (`docs/design/concurrency/listeners.md#reader-data-available-reset`).
    fn resetDataAvailableLocked(self: *Self) void {
        self.status_changes &= ~DDS.DATA_AVAILABLE_STATUS;
        if (self.subscriberImpl()) |sub| sub.resetDataOnReaders();
    }

    /// With `mu` held: data arrived. Sets DATA_AVAILABLE, and its
    /// Subscriber's DATA_ON_READERS.
    pub fn markDataAvailableLocked(self: *Self) void {
        self.status_changes |= DDS.DATA_AVAILABLE_STATUS;
        if (self.subscriberImpl()) |sub| sub.markDataOnReaders();
    }

    fn subscriberImpl(self: *Self) ?*subscriber_mod.SubscriberImpl {
        if (nil.isNil(self.subscriber)) return null;
        return @ptrCast(@alignCast(self.subscriber.ptr));
    }

    /// Invokes `on_data_available` from the nearest level of the fallback
    /// chain if DATA_AVAILABLE is still changed, resetting it first, as the
    /// plain statuses are claimed (see `resolveListener`): a read or take
    /// since the change has consumed it, and a change during the callback
    /// stays pending. Returns whether a callback ran. The caller holds this
    /// reader's `quiesce`, or is an application call on it.
    /// A Subscriber or participant listener taking DATA_ON_READERS is
    /// invoked instead (SubscriberImpl.dispatchDataOnReaders).
    pub fn dispatchDataAvailable(self: *Self) bool {
        if (self.subscriberImpl()) |sub| if (sub.dispatchDataOnReaders()) |ran| return ran;
        return self.dispatchReaderDataAvailable();
    }

    /// `dispatchDataAvailable`'s on_data_available, never on_data_on_readers:
    /// for `notify_datareaders`, which on_data_on_readers calls, and for its
    /// call left to this reader's turn (`listener_lane.NOTIFY_DATA_AVAILABLE`).
    pub fn dispatchReaderDataAvailable(self: *Self) bool {
        const target = self.resolveListener("on_data_available", DDS.DATA_AVAILABLE_STATUS) orelse return false;
        defer target.release();
        if (!self.claimDataAvailable()) return false;
        target.invoke(vtable.get_c_abi_handle(self), .{});
        return true;
    }

    /// Claims DATA_AVAILABLE for an `on_data_available` the caller has
    /// resolved: resets it and returns true if it is still changed.
    pub fn claimDataAvailable(self: *Self) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.claimStatusLocked(DDS.DATA_AVAILABLE_STATUS, true)) return false;
        if (self.subscriberImpl()) |sub| sub.resetDataOnReaders();
        return true;
    }

    // Neither navigational getter below is gated on enabled state -- see
    // publisher.zig's vtGetParticipant comment for why.
    fn vtGetTopicDesc(ctx: *anyopaque) DDS.TopicDescription {
        const self = cast(ctx);
        if (self.deleted()) return nil.nil_topic_description;
        return self.topic_desc;
    }

    fn vtGetSubscriber(ctx: *anyopaque) DDS.Subscriber {
        const self = cast(ctx);
        if (self.deleted()) return nil.nil_subscriber;
        return self.subscriber;
    }

    fn vtGetSampleRejected(ctx: *anyopaque, status: *DDS.SampleRejectedStatus) DDS.ReturnCode_t {
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        status.* = .{
            .total_count = self.sample_rejected_total,
            .total_count_change = self.sample_rejected_total_change,
            .last_reason = self.sample_rejected_last_reason,
            .last_instance_handle = self.sample_rejected_last_handle,
        };
        self.sample_rejected_total_change = 0;
        self.status_changes &= ~DDS.SAMPLE_REJECTED_STATUS;
        return DDS.RETCODE_OK;
    }

    fn vtGetLivelinessChanged(ctx: *anyopaque, status: *DDS.LivelinessChangedStatus) DDS.ReturnCode_t {
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        status.* = .{
            .alive_count = self.liveliness_alive_count,
            .not_alive_count = self.liveliness_not_alive_count,
            .alive_count_change = self.liveliness_alive_count_change,
            .not_alive_count_change = self.liveliness_not_alive_count_change,
            .last_publication_handle = self.liveliness_last_handle,
        };
        self.liveliness_alive_count_change = 0;
        self.liveliness_not_alive_count_change = 0;
        self.status_changes &= ~DDS.LIVELINESS_CHANGED_STATUS;
        return DDS.RETCODE_OK;
    }

    fn vtGetDeadlineMissed(ctx: *anyopaque, status: *DDS.RequestedDeadlineMissedStatus) DDS.ReturnCode_t {
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        status.* = .{
            .total_count = self.deadline_missed_total,
            .total_count_change = self.deadline_missed_total_change,
        };
        self.deadline_missed_total_change = 0;
        self.status_changes &= ~DDS.REQUESTED_DEADLINE_MISSED_STATUS;
        return DDS.RETCODE_OK;
    }

    fn vtGetIncompatQos(ctx: *anyopaque, status: *DDS.RequestedIncompatibleQosStatus) DDS.ReturnCode_t {
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.mu.lock();
        defer self.mu.unlock();
        // Filled first: when it cannot be, nothing is consumed.
        self.incompat_policies.fill(self.alloc, &status.policies) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        status.total_count = self.incompat_total.load(.monotonic);
        status.total_count_change = self.incompat_total_change;
        status.last_policy_id = self.incompat_last_policy;
        self.incompat_total_change = 0;
        self.status_changes &= ~DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS;
        return DDS.RETCODE_OK;
    }

    fn vtGetSubMatched(ctx: *anyopaque, status: *DDS.SubscriptionMatchedStatus) DDS.ReturnCode_t {
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        status.* = .{
            .total_count = self.sub_matched_total,
            .total_count_change = self.sub_matched_total_change,
            .current_count = self.sub_matched_current,
            .current_count_change = self.sub_matched_current_change,
            .last_publication_handle = self.sub_matched_last_handle,
        };
        self.sub_matched_total_change = 0;
        self.sub_matched_current_change = 0;
        self.status_changes &= ~DDS.SUBSCRIPTION_MATCHED_STATUS;
        return DDS.RETCODE_OK;
    }

    fn vtGetSampleLost(ctx: *anyopaque, status: *DDS.SampleLostStatus) DDS.ReturnCode_t {
        if (cast(ctx).deleted()) return DDS.RETCODE_ALREADY_DELETED;
        const self = cast(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        status.* = .{
            .total_count = self.sample_lost_total,
            .total_count_change = self.sample_lost_total_change,
        };
        self.sample_lost_total_change = 0;
        self.status_changes &= ~DDS.SAMPLE_LOST_STATUS;
        return DDS.RETCODE_OK;
    }

    /// Waits for the writers matched now that owe this reader history to
    /// deliver it (docs/design/concurrency/operations.md#historical-data-wait-contract):
    /// OK at once for a VOLATILE or BEST_EFFORT reader, or with no such
    /// writer; ERROR if one unmatches first; ALREADY_DELETED if the reader
    /// is deleted first.
    fn vtWaitForHistorical(ctx: *anyopaque, max_wait: *const DDS.Duration_t) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        const timeout_ns = writer_mod.waitTimeoutNs(max_wait.*) catch return DDS.RETCODE_BAD_PARAMETER;
        if (self.qos.durability.kind == .VOLATILE_DURABILITY_QOS) return DDS.RETCODE_OK;
        if (self.qos.reliability.kind == .BEST_EFFORT_RELIABILITY_QOS) {
            if (!self.warned_best_effort_history.swap(true, .monotonic))
                log_mod.dcps.warn("reader: wait_for_historical_data on a BEST_EFFORT reader returns at once: nothing is owed it", .{});
            return DDS.RETCODE_OK;
        }
        if (!self.acquireQuiesce()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.releaseQuiesce();
        if (!self.acquireProto()) return DDS.RETCODE_ALREADY_DELETED;
        defer self.proto_reader.quiesceRelease();

        var waiter = proto.waiter.Waiter.init(self.listeners.runtimeOf(), timeout_ns);
        defer waiter.deinit();
        var cap: proto.history_wait.Capture = .{ .waiter = &waiter };
        waiter.expect();
        self.proto_reader.beginHistoryWait(&cap) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        defer self.proto_reader.endHistoryWait(&cap);
        return switch (waiter.wait()) {
            .satisfied => DDS.RETCODE_OK,
            .timed_out => DDS.RETCODE_TIMEOUT,
            .part_failed => DDS.RETCODE_ERROR,
            .closed => DDS.RETCODE_ALREADY_DELETED,
        };
    }

    fn vtGetMatchedPubs(ctx: *anyopaque, handles: ?*DDS.InstanceHandleSeq) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const seq = handles orelse return DDS.RETCODE_BAD_PARAMETER;
        const self = cast(ctx);
        var guids: std.ArrayListUnmanaged(Guid) = .empty;
        defer guids.deinit(self.alloc);
        self.proto_reader.listMatchedWriters(self.alloc, &guids) catch
            return DDS.RETCODE_OUT_OF_RESOURCES;
        if (seq._release) {
            if (seq._buffer) |ob| self.alloc.free(ob[0..seq._maximum]);
        }
        seq.* = .{};
        const n = guids.items.len;
        if (n == 0) return DDS.RETCODE_OK;
        const buf = self.alloc.alloc(DDS.InstanceHandle_t, n) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (guids.items, 0..) |guid, i| buf[i] = self.publicationHandleLocked(guid);
        }
        seq._buffer = buf.ptr;
        seq._length = @intCast(n);
        seq._maximum = @intCast(n);
        seq._release = true;
        return DDS.RETCODE_OK;
    }

    fn vtGetMatchedPubData(ctx: *anyopaque, data: *DDS.PublicationBuiltinTopicData, handle: DDS.InstanceHandle_t) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const self = cast(ctx);
        var guids: std.ArrayListUnmanaged(Guid) = .empty;
        defer guids.deinit(self.alloc);
        self.proto_reader.listMatchedWriters(self.alloc, &guids) catch
            return DDS.RETCODE_BAD_PARAMETER;
        for (guids.items) |guid| {
            if (self.publicationHandle(guid) == handle) {
                if (comptime builtin.os.tag == .freestanding) return DDS.RETCODE_UNSUPPORTED;
                // As DCPSPublication has it. The participant knows every
                // writer discovery matched; one matched otherwise, as tests
                // do, gets its key and names alone.
                if (self.matched_publication_data) |m| {
                    const rc = m.get(m.ctx, guid, data);
                    if (rc != DDS.RETCODE_BAD_PARAMETER) return rc;
                }
                // topic_name/type_name must be duped into fresh, caller-owned
                // storage here, not aliased to topic_desc's own strings directly
                // -- see DomainParticipantImpl.vtGetDiscoveredTopicData's matching
                // comment for why (the topic description's own storage would
                // otherwise get double-freed at teardown). Always c_allocator,
                // decoupling this from self.alloc, matching
                // factoryGetDefaultParticipantConfig's identical reasoning.
                //
                // Duped into locals first, and *data's prior content freed
                // only once both dupes have succeeded -- see
                // vtGetDiscoveredTopicData's matching comment for why.
                const topic_name = std.heap.c_allocator.dupe(u8, self.topic_desc.get_name()) catch return DDS.RETCODE_OUT_OF_RESOURCES;
                const type_name = std.heap.c_allocator.dupe(u8, self.topic_desc.get_type_name()) catch {
                    std.heap.c_allocator.free(topic_name);
                    return DDS.RETCODE_OUT_OF_RESOURCES;
                };
                data.deinit(std.heap.c_allocator);
                data.* = .{};
                data.key = writer_mod.guidToBuiltinKey(guid);
                data.topic_name = topic_name;
                data.type_name = type_name;
                return DDS.RETCODE_OK;
            }
        }
        return DDS.RETCODE_BAD_PARAMETER;
    }

    const RawFilter = struct {
        maybe_ih: ?DDS.InstanceHandle_t,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
        maybe_qc: ?*const waitset.QueryConditionImpl,
    };

    /// Resolves take_raw/read_raw/take_next_instance_raw/read_next_instance_raw's
    /// instance_handle/a_condition/explicit-mask params into what the
    /// underlying core methods need. A non-nil a_condition REPLACES the
    /// explicit masks with the condition's own stored ones -- mirrors the
    /// typed API's take_w_condition, where a condition and explicit masks
    /// are mutually exclusive ways to express the same filter, never
    /// combined (see dcps.idl's doc comment on take_raw). instance_handle
    /// stays independent either way. Mirrors bootstrap.zig's (now-deleted)
    /// unboxReadCondition, minus the C-ABI unboxAsView step -- a_condition
    /// already arrives as a native Zig fat-pointer view here.
    fn resolveRawFilter(
        instance_handle: DDS.InstanceHandle_t,
        a_condition: DDS.ReadCondition,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
    ) RawFilter {
        const maybe_ih: ?DDS.InstanceHandle_t = if (instance_handle == DDS.HANDLE_NIL) null else instance_handle;
        const plain = RawFilter{ .maybe_ih = maybe_ih, .sample_states = sample_states, .view_states = view_states, .instance_states = instance_states, .maybe_qc = null };
        if (nil.isNil(a_condition)) return plain;
        const rc: *const waitset.ReadConditionImpl = blk: {
            if (a_condition.vtable == &waitset.ReadConditionImpl.vtable) break :blk @ptrCast(@alignCast(a_condition.ptr));
            if (a_condition.vtable == &waitset.QueryConditionImpl.rc_thunk_vtable) {
                const qc: *waitset.QueryConditionImpl = @ptrCast(@alignCast(a_condition.ptr));
                break :blk &qc.rc;
            }
            return plain;
        };
        return .{ .maybe_ih = maybe_ih, .sample_states = rc.sample_state_mask, .view_states = rc.view_state_mask, .instance_states = rc.instance_state_mask, .maybe_qc = rc.owner_qc };
    }

    fn vtTakeRaw(
        ctx: *anyopaque,
        cdr_payloads: ?*DDS.OctetSeqSeq,
        key_hashes: ?*DDS.OctetSeq,
        sample_infos: ?*DDS.SampleInfoSeq,
        instance_handle: DDS.InstanceHandle_t,
        a_condition: DDS.ReadCondition,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
        max_samples: i32,
    ) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const f = resolveRawFilter(instance_handle, a_condition, sample_states, view_states, instance_states);
        return cast(ctx).rawReadOrTake(cdr_payloads, key_hashes, sample_infos, f, max_samples, true);
    }

    fn vtReadRaw(
        ctx: *anyopaque,
        cdr_payloads: ?*DDS.OctetSeqSeq,
        key_hashes: ?*DDS.OctetSeq,
        sample_infos: ?*DDS.SampleInfoSeq,
        instance_handle: DDS.InstanceHandle_t,
        a_condition: DDS.ReadCondition,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
        max_samples: i32,
    ) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const f = resolveRawFilter(instance_handle, a_condition, sample_states, view_states, instance_states);
        return cast(ctx).rawReadOrTake(cdr_payloads, key_hashes, sample_infos, f, max_samples, false);
    }

    fn vtTakeNextInstanceRaw(
        ctx: *anyopaque,
        cdr_payloads: ?*DDS.OctetSeqSeq,
        key_hashes: ?*DDS.OctetSeq,
        sample_infos: ?*DDS.SampleInfoSeq,
        previous_handle: DDS.InstanceHandle_t,
        a_condition: DDS.ReadCondition,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
        max_samples: i32,
    ) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const f = resolveRawFilter(DDS.HANDLE_NIL, a_condition, sample_states, view_states, instance_states);
        return cast(ctx).rawReadOrTakeNextInstance(cdr_payloads, key_hashes, sample_infos, previous_handle, f, max_samples, true);
    }

    fn vtReadNextInstanceRaw(
        ctx: *anyopaque,
        cdr_payloads: ?*DDS.OctetSeqSeq,
        key_hashes: ?*DDS.OctetSeq,
        sample_infos: ?*DDS.SampleInfoSeq,
        previous_handle: DDS.InstanceHandle_t,
        a_condition: DDS.ReadCondition,
        sample_states: DDS.SampleStateMask,
        view_states: DDS.ViewStateMask,
        instance_states: DDS.InstanceStateMask,
        max_samples: i32,
    ) DDS.ReturnCode_t {
        {
            const rc = cast(ctx).checkEnabledPrecondition();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const f = resolveRawFilter(DDS.HANDLE_NIL, a_condition, sample_states, view_states, instance_states);
        return cast(ctx).rawReadOrTakeNextInstance(cdr_payloads, key_hashes, sample_infos, previous_handle, f, max_samples, false);
    }

    /// Frees/resets whatever the caller left in these inout params, matching
    /// the existing generic-op convention (e.g. vtGetMatchedSubs). Shared by
    /// every raw read/take op below.
    fn resetRawOutputs(self: *Self, payloads_seq: *DDS.OctetSeqSeq, hashes_seq: *DDS.OctetSeq, infos_seq: *DDS.SampleInfoSeq) void {
        if (payloads_seq._release) {
            if (payloads_seq._buffer) |b| self.alloc.free(b[0..payloads_seq._maximum]);
        }
        if (hashes_seq._release) {
            if (hashes_seq._buffer) |b| self.alloc.free(b[0..hashes_seq._maximum]);
        }
        if (infos_seq._release) {
            if (infos_seq._buffer) |b| self.alloc.free(b[0..infos_seq._maximum]);
        }
        payloads_seq.* = .{};
        hashes_seq.* = .{};
        infos_seq.* = .{};
    }

    /// Shared implementation for take_raw (destructive)/read_raw. See
    /// dcps.idl's doc comment on take_raw for the full max_len==0 (loan vs
    /// copy) contract. Every output (cdr_payloads, its individual entries,
    /// sample_infos) is `_release = false` regardless of mode -- always
    /// release via return_loan_raw, never the generic sequence-free path:
    /// the generated OctetSeqSeq.deinit() only frees the outer descriptor
    /// array, not each entry's own borrowed/owned buffer (no per-element
    /// recursion), so a generic free would silently leak every sample's data
    /// in copy mode and, in loan mode, leak the pin itself -- permanently
    /// blocking checkDeletePrecondition since outstanding_loans would never
    /// decrement. key_hashes is the one exception: always a plain,
    /// independently-owned copy with nothing to recurse into, so it's
    /// `_release = true` and outside return_loan_raw's own signature --
    /// ordinary generated free is correct and sufficient for it.
    fn rawReadOrTake(
        self: *Self,
        cdr_payloads: ?*DDS.OctetSeqSeq,
        key_hashes: ?*DDS.OctetSeq,
        sample_infos: ?*DDS.SampleInfoSeq,
        f: RawFilter,
        max_samples: i32,
        destructive: bool,
    ) DDS.ReturnCode_t {
        const payloads_seq = cdr_payloads orelse return DDS.RETCODE_BAD_PARAMETER;
        const hashes_seq = key_hashes orelse return DDS.RETCODE_BAD_PARAMETER;
        const infos_seq = sample_infos orelse return DDS.RETCODE_BAD_PARAMETER;
        const loan_mode = payloads_seq._maximum == 0;
        self.resetRawOutputs(payloads_seq, hashes_seq, infos_seq);

        // Regression for a real concurrent use-after-free (Greptile PR #69
        // review): without this guard, delete_datareader()'s
        // checkDeletePrecondition() could observe outstanding_loans == 0,
        // then a raw loan-mode take_raw racing on another thread pins a
        // sample and returns a live loan, then deinit() proceeds to free
        // `self` (including loan_table) out from under that just-returned
        // loan -- the exact bug raw_ops.zig's acquireQuiesce()/
        // releaseQuiesce() already exists to prevent for every other
        // application-facing entry point (see that pair's own doc comment
        // on DataReaderImpl). In copy mode this acquire/release wraps just
        // this call, same as every other raw_ops.zig-style operation --
        // nothing outlives the call. In loan mode, if a real batch ends up
        // pinned, the ref is deliberately NOT released here: it transfers to
        // whichever return_loan_raw() call eventually releases the loan (see
        // below and vtReturnLoanRaw), so the entity cannot be freed while a
        // loan this call handed out is still live, regardless of what
        // checkDeletePrecondition() observed before the loan was created.
        if (!self.acquireQuiesce()) return DDS.RETCODE_ALREADY_DELETED;
        var release_now = true;
        defer if (release_now) self.releaseQuiesce();
        // Regression for a real, distinct race (Greptile PR #69 review,
        // round 3): self.acquireQuiesce() above only keeps the
        // DataReaderImpl struct itself alive -- it says nothing about
        // self.proto_reader, a separately torn-down RTPS object
        // (destroy_proto_reader, called from subscriber.zig's deinit loop,
        // is not gated by self's own quiesce state at all). Without this, a
        // checkDeleteContainedPrecondition() check racing this call could
        // observe zero outstanding loans, this loan then pins successfully,
        // and delete_subscriber/delete_datareader proceeds to destroy
        // proto_reader while the loan is still outstanding. proto_reader
        // already has its own EntityQuiesce (see protocol_adapters.zig's
        // RtpsProtocolReader, built for a different reason -- deferring
        // add_matched_writer send I/O) whose deinit() already defers real
        // teardown until this refcount hits zero; acquiring it here for the
        // loan's whole lifetime (released alongside self's own ref in
        // vtReturnLoanRaw) closes the race regardless of check timing.
        // Symmetric with vtWriteRaw/vtLoanRaw's identical fix in writer.zig.
        if (!self.acquireProto()) {
            return DDS.RETCODE_ALREADY_DELETED;
        }
        var release_proto_now = true;
        defer if (release_proto_now) self.proto_reader.quiesceRelease();

        self.rawReadOrTakeImpl(payloads_seq, hashes_seq, infos_seq, f, max_samples, destructive, loan_mode) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        if (loan_mode and payloads_seq._buffer != null) {
            release_now = false;
            release_proto_now = false;
        }
        return DDS.RETCODE_OK;
    }

    fn rawReadOrTakeImpl(
        self: *Self,
        payloads_seq: *DDS.OctetSeqSeq,
        hashes_seq: *DDS.OctetSeq,
        infos_seq: *DDS.SampleInfoSeq,
        f: RawFilter,
        max_samples: i32,
        destructive: bool,
        loan_mode: bool,
    ) !void {
        // The output is made before the selection, so nothing fails after it.
        var output: RawOutput = .{ .reader = self, .loan = loan_mode };
        defer output.deinit();
        if (loan_mode) {
            const pcs: []*PendingChange = if (destructive)
                try self.takeSamplesForLoanPrepared(f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_ih, f.maybe_qc, output.prepareOutput())
            else
                try self.pinSamplesForLoanPrepared(f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_ih, f.maybe_qc, output.prepareOutput());
            try self.buildRawOutputFromPins(&output, .{ .pcs = pcs, .taken = destructive }, payloads_seq, hashes_seq, infos_seq);
        } else {
            var out: std.ArrayListUnmanaged(TakenSample) = .empty;
            defer out.deinit(self.alloc);
            if (destructive)
                try self.takeFilteredPrepared(&out, f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_ih, f.maybe_qc, output.prepareOutput())
            else
                try self.readRawPrepared(&out, f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_ih, f.maybe_qc, output.prepareOutput());
            try self.buildRawOutputFromTaken(&output, out.items, payloads_seq, hashes_seq, infos_seq);
        }
    }

    /// Shared implementation for take_next_instance_raw (destructive)/
    /// read_next_instance_raw -- see rawReadOrTake's doc comment, identical
    /// contract, just backed by the next-instance-cursor core methods.
    fn rawReadOrTakeNextInstance(
        self: *Self,
        cdr_payloads: ?*DDS.OctetSeqSeq,
        key_hashes: ?*DDS.OctetSeq,
        sample_infos: ?*DDS.SampleInfoSeq,
        previous_handle: DDS.InstanceHandle_t,
        f: RawFilter,
        max_samples: i32,
        destructive: bool,
    ) DDS.ReturnCode_t {
        const payloads_seq = cdr_payloads orelse return DDS.RETCODE_BAD_PARAMETER;
        const hashes_seq = key_hashes orelse return DDS.RETCODE_BAD_PARAMETER;
        const infos_seq = sample_infos orelse return DDS.RETCODE_BAD_PARAMETER;
        const loan_mode = payloads_seq._maximum == 0;
        self.resetRawOutputs(payloads_seq, hashes_seq, infos_seq);

        // See rawReadOrTake's identical guards for the full race this closes.
        if (!self.acquireQuiesce()) return DDS.RETCODE_ALREADY_DELETED;
        var release_now = true;
        defer if (release_now) self.releaseQuiesce();
        if (!self.acquireProto()) {
            return DDS.RETCODE_ALREADY_DELETED;
        }
        var release_proto_now = true;
        defer if (release_proto_now) self.proto_reader.quiesceRelease();

        self.rawReadOrTakeNextInstanceImpl(payloads_seq, hashes_seq, infos_seq, previous_handle, f, max_samples, destructive, loan_mode) catch return DDS.RETCODE_OUT_OF_RESOURCES;
        if (loan_mode and payloads_seq._buffer != null) {
            release_now = false;
            release_proto_now = false;
        }
        return DDS.RETCODE_OK;
    }

    fn rawReadOrTakeNextInstanceImpl(
        self: *Self,
        payloads_seq: *DDS.OctetSeqSeq,
        hashes_seq: *DDS.OctetSeq,
        infos_seq: *DDS.SampleInfoSeq,
        previous_handle: DDS.InstanceHandle_t,
        f: RawFilter,
        max_samples: i32,
        destructive: bool,
        loan_mode: bool,
    ) !void {
        var output: RawOutput = .{ .reader = self, .loan = loan_mode };
        defer output.deinit();
        if (loan_mode) {
            const pcs: []*PendingChange = if (destructive)
                try self.takeNextInstanceForLoanPrepared(previous_handle, f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_qc, output.prepareOutput())
            else
                try self.pinNextInstanceForLoanPrepared(previous_handle, f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_qc, output.prepareOutput());
            try self.buildRawOutputFromPins(&output, .{ .pcs = pcs, .taken = destructive }, payloads_seq, hashes_seq, infos_seq);
        } else {
            var out: std.ArrayListUnmanaged(TakenSample) = .empty;
            defer out.deinit(self.alloc);
            if (destructive)
                try self.takeNextInstanceFilteredPrepared(&out, previous_handle, f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_qc, output.prepareOutput())
            else
                try self.readNextInstanceFilteredPrepared(&out, previous_handle, f.sample_states, f.view_states, f.instance_states, max_samples, f.maybe_qc, output.prepareOutput());
            try self.buildRawOutputFromTaken(&output, out.items, payloads_seq, hashes_seq, infos_seq);
        }
    }

    /// Builds cdr_payloads/key_hashes/sample_infos (loan mode) from a pinned
    /// (`pinSamplesForLoan`/`pinNextInstanceForLoan`) or taken
    /// (`takeSamplesForLoan`/`takeNextInstanceForLoan`) batch, and registers
    /// the batch in `loan_table` (keyed by the descriptor array's pointer
    /// identity) so `return_loan_raw` can find it again. Takes ownership of
    /// `pcs` (frees the slice itself on every path, including empty/error).
    fn buildRawOutputFromPins(self: *Self, output: *RawOutput, loan: Loan, payloads_seq: *DDS.OctetSeqSeq, hashes_seq: *DDS.OctetSeq, infos_seq: *DDS.SampleInfoSeq) !void {
        const pcs = loan.pcs;
        if (pcs.len == 0) {
            self.alloc.free(pcs);
            return;
        }
        errdefer self.endLoan(loan, null);
        try output.fit(pcs.len);
        for (pcs, 0..) |pc, i| {
            output.descriptors[i] = .{ ._buffer = pc.data.ptr, ._length = @intCast(pc.data.len), ._maximum = @intCast(pc.data.len), ._release = false };
            output.hashes[i * 16 ..][0..16].* = pc.key_hash;
            output.infos[i] = pc.info;
        }
        {
            self.loan_table_mu.lock();
            defer self.loan_table_mu.unlock();
            self.loan_table.putAssumeCapacityNoClobber(output.descriptors.ptr, loan);
            self.loan_table_reserved -= 1;
            output.loan_slot = false;
        }
        output.handOut(payloads_seq, hashes_seq, infos_seq);
    }

    /// Builds cdr_payloads/key_hashes/sample_infos (copy mode) from a
    /// `readRaw`/`takeFiltered`/`readNextInstanceFiltered`/
    /// `takeNextInstanceFiltered` result. Does not own/free `taken` itself
    /// (caller's ArrayListUnmanaged keeps handling its own deinit); each
    /// `TakenSample.data` ownership transfers into a descriptor entry.
    fn buildRawOutputFromTaken(self: *Self, output: *RawOutput, taken: []const TakenSample, payloads_seq: *DDS.OctetSeqSeq, hashes_seq: *DDS.OctetSeq, infos_seq: *DDS.SampleInfoSeq) !void {
        if (taken.len == 0) return;
        errdefer for (taken) |t| self.alloc.free(t.data);
        try output.fit(taken.len);
        for (taken, 0..) |t, i| {
            output.descriptors[i] = .{ ._buffer = t.data.ptr, ._length = @intCast(t.data.len), ._maximum = @intCast(t.data.len), ._release = false };
            output.hashes[i * 16 ..][0..16].* = t.key_hash;
            output.infos[i] = t.info;
        }
        output.handOut(payloads_seq, hashes_seq, infos_seq);
    }

    /// The output arrays of a raw read or take, made before it selects
    /// (`PrepareOutput`), and in loan mode a `loan_table` slot, so filling
    /// them after cannot fail and lose what was taken.
    const RawOutput = struct {
        reader: *Self,
        loan: bool,
        descriptors: []DDS.OctetSeq = &.{},
        hashes: []u8 = &.{},
        infos: []DDS.SampleInfo = &.{},
        /// Holds one of `loan_table_reserved`.
        loan_slot: bool = false,

        fn prepareOutput(self: *RawOutput) PrepareOutput {
            return .{ .ctx = self, .prepare = prepare };
        }

        fn prepare(ctx: *anyopaque, n: usize) error{OutOfMemory}!void {
            const self: *RawOutput = @ptrCast(@alignCast(ctx));
            if (n == 0) return;
            const r = self.reader;
            const descriptors = try r.alloc.alloc(DDS.OctetSeq, n);
            errdefer r.alloc.free(descriptors);
            const hashes = try r.alloc.alloc(u8, n * 16);
            errdefer r.alloc.free(hashes);
            const infos = try r.alloc.alloc(DDS.SampleInfo, n);
            errdefer r.alloc.free(infos);
            if (self.loan) {
                r.loan_table_mu.lock();
                defer r.loan_table_mu.unlock();
                try r.loan_table.ensureUnusedCapacity(r.alloc, r.loan_table_reserved + 1);
                r.loan_table_reserved += 1;
                self.loan_slot = true;
            }
            self.descriptors = descriptors;
            self.hashes = hashes;
            self.infos = infos;
        }

        /// Sizes the arrays to `n` samples. They were made for as many as
        /// were selected, which is `n` but for a sample the selection could
        /// not pin (see `pinSamplesForLoan`).
        fn fit(self: *RawOutput, n: usize) error{OutOfMemory}!void {
            if (self.descriptors.len == n) return;
            const a = self.reader.alloc;
            self.descriptors = try a.realloc(self.descriptors, n);
            self.hashes = try a.realloc(self.hashes, n * 16);
            self.infos = try a.realloc(self.infos, n);
        }

        /// Hands the arrays to the caller's sequences, which then own them.
        fn handOut(self: *RawOutput, payloads_seq: *DDS.OctetSeqSeq, hashes_seq: *DDS.OctetSeq, infos_seq: *DDS.SampleInfoSeq) void {
            payloads_seq.* = .{ ._buffer = self.descriptors.ptr, ._length = @intCast(self.descriptors.len), ._maximum = @intCast(self.descriptors.len), ._release = false };
            hashes_seq.* = .{ ._buffer = self.hashes.ptr, ._length = @intCast(self.hashes.len), ._maximum = @intCast(self.hashes.len), ._release = false };
            infos_seq.* = .{ ._buffer = self.infos.ptr, ._length = @intCast(self.infos.len), ._maximum = @intCast(self.infos.len), ._release = true };
            self.descriptors = &.{};
            self.hashes = &.{};
            self.infos = &.{};
        }

        /// Frees what was made and not handed out.
        fn deinit(self: *RawOutput) void {
            const a = self.reader.alloc;
            if (self.descriptors.len > 0) a.free(self.descriptors);
            if (self.hashes.len > 0) a.free(self.hashes);
            if (self.infos.len > 0) a.free(self.infos);
            if (self.loan_slot) {
                self.reader.loan_table_mu.lock();
                defer self.reader.loan_table_mu.unlock();
                self.reader.loan_table_reserved -= 1;
            }
        }
    };

    /// Release the result of a prior take_raw()/read_raw() call. Works
    /// uniformly regardless of whether that call was loan-mode or copy-mode:
    /// looks `cdr_payloads._buffer`'s pointer identity up in `loan_table` --
    /// present means loan-mode (release the tracked pins, which frees each
    /// sample via PendingChange.reallyFree once its refcount hits zero, same
    /// as any other pin release); absent means copy-mode (each descriptor
    /// independently owns its own buffer, freed directly here).
    fn vtReturnLoanRaw(ctx: *anyopaque, cdr_payloads: ?*DDS.OctetSeqSeq, key_hashes: ?*DDS.OctetSeq, sample_infos: ?*DDS.SampleInfoSeq) DDS.ReturnCode_t {
        return cast(ctx).returnLoanRaw(cdr_payloads, key_hashes, sample_infos, null);
    }

    fn vtReturnLoanRawFailed(ctx: *anyopaque, cdr_payloads: ?*DDS.OctetSeqSeq, key_hashes: ?*DDS.OctetSeq, sample_infos: ?*DDS.SampleInfoSeq, failed: ?*const DDS.OctetSeq) DDS.ReturnCode_t {
        return cast(ctx).returnLoanRaw(cdr_payloads, key_hashes, sample_infos, failed orelse return DDS.RETCODE_BAD_PARAMETER);
    }

    fn vtSetKeepUndecodable(ctx: *anyopaque, keep: bool) DDS.ReturnCode_t {
        const self = cast(ctx);
        const rc = self.checkEnabled();
        if (rc != DDS.RETCODE_OK) return rc;
        self.keep_undecodable.store(keep, .monotonic);
        return DDS.RETCODE_OK;
    }

    /// `return_loan_raw`, and with `failed`, `return_loan_raw_failed`.
    fn returnLoanRaw(self: *Self, cdr_payloads: ?*DDS.OctetSeqSeq, key_hashes: ?*DDS.OctetSeq, sample_infos: ?*DDS.SampleInfoSeq, failed: ?*const DDS.OctetSeq) DDS.ReturnCode_t {
        {
            // A deleted reader still takes its loans back.
            const rc = self.checkEnabled();
            if (rc != DDS.RETCODE_OK) return rc;
        }
        const payloads_seq = cdr_payloads orelse return DDS.RETCODE_BAD_PARAMETER;
        const hashes_seq = key_hashes orelse return DDS.RETCODE_BAD_PARAMETER;
        const infos_seq = sample_infos orelse return DDS.RETCODE_BAD_PARAMETER;
        const failed_flags: ?[]const u8 = if (failed) |f|
            (if (f._buffer) |b| b[0..f._length] else &.{})
        else
            null;

        // Whether this call must release the transferred quiesce refs (both
        // self's own and proto_reader's -- see below). Deferred to the very
        // end of the function, after every other `self.`-touching statement
        // (Greptile PR #69 review, round 4): self's own release can
        // synchronously free self, so nothing may read any `self.*` field
        // -- not just self.proto_reader, but self.alloc too -- afterward.
        var release_refs = false;

        if (payloads_seq._buffer) |descriptors_ptr| {
            const n = payloads_seq._maximum;
            const descriptors = descriptors_ptr[0..n];

            const found = blk: {
                self.loan_table_mu.lock();
                defer self.loan_table_mu.unlock();
                if (failed_flags) |flags| {
                    // Checked before anything is released: a refused call
                    // leaves the result as it was.
                    const loan = self.loan_table.get(descriptors_ptr) orelse return DDS.RETCODE_PRECONDITION_NOT_MET;
                    if (flags.len != loan.pcs.len) return DDS.RETCODE_BAD_PARAMETER;
                }
                break :blk self.loan_table.fetchRemove(descriptors_ptr);
            };

            if (found) |kv| {
                self.endLoan(kv.value, failed_flags);
                // Only a loan-mode result (found in loan_table) carries the
                // quiesce refs the originating loan-mode take_raw()/
                // read_raw() call transferred here instead of releasing
                // itself -- see rawReadOrTake's doc comment. A copy-mode
                // result's own call already released both refs before
                // returning.
                release_refs = true;
            } else {
                for (descriptors) |d| {
                    if (d._buffer) |b| self.alloc.free(b[0..d._maximum]);
                }
            }
            self.alloc.free(descriptors);
        } else if (failed_flags) |flags| {
            // An empty result: nothing to have failed.
            if (flags.len != 0) return DDS.RETCODE_BAD_PARAMETER;
        }
        if (hashes_seq._buffer) |hb| self.alloc.free(hb[0..hashes_seq._maximum]);
        if (infos_seq._buffer) |ib| self.alloc.free(ib[0..infos_seq._maximum]);

        payloads_seq.* = .{};
        hashes_seq.* = .{};
        infos_seq.* = .{};
        if (release_refs) {
            // proto_reader's ref first, while self is still guaranteed
            // alive; self's own ref last, since it may free self.
            self.proto_reader.quiesceRelease();
            self.releaseQuiesce();
        }
        return DDS.RETCODE_OK;
    }

    fn vtDeinit(ctx: *anyopaque) void {
        cast(ctx).deinit();
    }

    // ── status helper for StatusConditionImpl ─────────────────────────────────

    fn getStatusFn(entity_ptr: *anyopaque) DDS.StatusMask {
        const self = cast(entity_ptr);
        self.mu.lock();
        defer self.mu.unlock();
        return self.status_changes;
    }

    fn cast(ctx: *anyopaque) *Self {
        return @ptrCast(@alignCast(ctx));
    }
};

// ── Unit tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const time_test = @import("../util/time.zig");

test "coherent access: WaitSet trigger survives multiple queued committed sets (regression, hasPendingDataFn)" {
    // hasPendingDataFn backs ReadConditionImpl's has_data_fn -- the only signal a
    // WaitSet-driven wait() -> begin_access() -> take() -> end_access() loop has
    // that there's more coherent data to fetch. commitCoherentPendingLocked only
    // ever promotes ONE committed set per call (see its own doc comment), so with
    // N>1 sets queued, the trigger must stay true across the whole
    // drain-set-1-then-empty cycle, or the app never calls begin_access() again
    // and sets 2..N are stranded in coherent_committed forever. Found via
    // integration-tests/zig/coherent-sets (docs/design/integration-test-tier.md):
    // a real cross-process GROUP-coherent-access scenario hung after its first
    // group for exactly this reason -- this is that hang, reproduced in-process.
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    const pres = DDS.PresentationQosPolicy{ .coherent_access = true };

    var dr = DataReaderImpl{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
        .subscriber_presentation = pres,
    };
    defer {
        var it = dr.coherent_wip.valueIterator();
        while (it.next()) |e| {
            for (e.samples.items) |pc| pc.deinit();
            e.samples.deinit(alloc);
        }
        dr.coherent_wip.deinit(alloc);
        for (dr.coherent_committed.items) |*set| set.deinit(alloc);
        dr.coherent_committed.deinit(alloc);
        for (dr.pending.items) |pc| {
            pc.deinit();
            alloc.destroy(pc);
        }
        dr.pending.deinit(alloc);
        dr.deinitInstances(alloc);
        dr.retired_listeners.deinit(alloc);
        dr.listener_ex_box.releaseHold(alloc);
    }

    // Two already-complete coherent sets queued, as if two GROUP-scope
    // begin/end_coherent_changes() brackets had both already arrived and been
    // fully reassembled -- endCoherentWipLocked's own job, covered by
    // the other tests in this file, is bypassed here to isolate
    // hasPendingDataFn/commitCoherentPendingLocked's interaction.
    const info = DDS.SampleInfo{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = 1, .valid_data = true };
    const writer = std.mem.zeroes(Guid);
    var set1: CommittedSet = .{ .writer_guid = writer, .publisher = writer, .group_cs = null, .complete = true };
    try set1.samples.append(alloc, PendingChange{ .data = try alloc.dupe(u8, &.{0x01}), .alloc = alloc, .info = info });
    try dr.coherent_committed.append(alloc, set1);
    var set2: CommittedSet = .{ .writer_guid = writer, .publisher = writer, .group_cs = null, .complete = true };
    try set2.samples.append(alloc, PendingChange{ .data = try alloc.dupe(u8, &.{0x02}), .alloc = alloc, .info = info });
    try dr.coherent_committed.append(alloc, set2);
    dr.coherent_committed_ready = true;

    try testing.expect(dr.hasSelectableData(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, null));

    // First begin_access(): promotes set 1 only. Set 2 stays queued.
    dr.commitCoherentPendingLocked();
    try testing.expectEqual(@as(usize, 1), dr.pending.items.len);
    try testing.expect(dr.coherent_committed_ready);

    // The application takes set 1's sample, draining `pending` back to empty --
    // the exact moment the bug manifested.
    {
        const pc = dr.pending.items[0];
        dr.pending.items.len = 0;
        pc.quiesce.beginTeardown(pc, PendingChange.reallyFree);
    }

    // The regression: without also checking coherent_committed_ready, this
    // would wrongly return false here, permanently starving the WaitSet even
    // though set 2 is still waiting.
    try testing.expect(dr.hasSelectableData(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, null));

    // Second begin_access(): promotes set 2. Nothing left after this.
    dr.commitCoherentPendingLocked();
    try testing.expectEqual(@as(usize, 1), dr.pending.items.len);
    try testing.expect(!dr.coherent_committed_ready);
    {
        const pc = dr.pending.items[0];
        dr.pending.items.len = 0;
        pc.quiesce.beginTeardown(pc, PendingChange.reallyFree);
    }

    try testing.expect(!dr.hasSelectableData(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, null));
}

test "takeRaw: expired LIFESPAN sample is silently discarded" {
    // Covers lines 1105-1107: a sample whose expiry_ns has passed is removed
    // from pending and takeRaw returns null rather than a stale sample.
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = DataReaderImpl{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };
    defer {
        for (dr.pending.items) |pc| pc.quiesce.beginTeardown(pc, PendingChange.reallyFree);
        dr.pending.deinit(alloc);
        dr.coherent_wip.deinit(alloc);
        dr.coherent_committed.deinit(alloc);
        dr.deinitInstances(alloc);
        dr.retired_listeners.deinit(alloc);
        dr.listener_ex_box.releaseHold(alloc);
    }

    const d = try alloc.dupe(u8, &.{0xAA});
    const pc0 = try alloc.create(PendingChange);
    pc0.* = .{
        .data = d,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = 1, .valid_data = true },
        .expiry_ns = 1, // nanosecond 1 — far in the past
    };
    try dr.pending.append(alloc, pc0);

    try testing.expect(dr.takeRaw() == null);
    try testing.expectEqual(@as(usize, 0), dr.pending.items.len);
}

test "takeRaw: a payload the reader alone holds moves out; one shared is copied" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);
    const info: DDS.SampleInfo = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = 1, .valid_data = true };

    // Held as a handle (a reassembled sample, say), and by nobody else.
    const sole = try history_mod.PayloadRef.copy(alloc, "sole");
    // Held as a handle that something else (an out-of-order buffer) shares.
    const shared = try history_mod.PayloadRef.copy(alloc, "shared");
    const other = shared.retain();
    defer other.release();
    for ([_]history_mod.PayloadRef{ sole, shared }) |p| {
        const pc = try alloc.create(PendingChange);
        pc.* = .{ .data = @constCast(p.bytes), .owner = p.owner, .alloc = alloc, .info = info };
        try dr.pending.append(alloc, pc);
    }

    const a = dr.takeRaw().?;
    defer alloc.free(a.data);
    try testing.expectEqual(@intFromPtr(sole.bytes.ptr), @intFromPtr(a.data.ptr));
    const b = dr.takeRaw().?;
    defer alloc.free(b.data);
    try testing.expectEqualStrings("shared", b.data);
    try testing.expect(b.data.ptr != other.bytes.ptr);
    try testing.expectEqualStrings("shared", other.bytes);
}

fn mkTestReaderForGenerationTests(alloc: std.mem.Allocator, clock: *time_test.ManualClock) DataReaderImpl {
    return DataReaderImpl{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)) catch unreachable,
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };
}

fn deinitTestReader(dr: *DataReaderImpl, alloc: std.mem.Allocator) void {
    for (dr.pending.items) |pc| pc.quiesce.beginTeardown(pc, PendingChange.reallyFree);
    dr.pending.deinit(alloc);
    dr.coherent_wip.deinit(alloc);
    dr.coherent_committed.deinit(alloc);
    dr.deinitInstances(alloc);
    dr.retired_listeners.deinit(alloc);
    dr.listener_ex_box.releaseHold(alloc);
    dr.loan_holds.deinit(alloc);
}

test "InstanceEntry.applyChange: disposed_generation_count increments only on resurrection from DISPOSED" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    var entry: InstanceEntry = .{ .handle = 1 };

    const s1 = entry.applyChange(.alive);
    try testing.expectEqual(@as(i32, 0), s1.disposed_generation_count);
    try testing.expectEqual(@as(i32, 0), s1.no_writers_generation_count);

    // Disposing does not itself bump the counter — only resurrection does.
    const s2 = entry.applyChange(.not_alive_disposed);
    try testing.expectEqual(@as(i32, 0), s2.disposed_generation_count);

    const s3 = entry.applyChange(.alive);
    try testing.expectEqual(DDS.NEW_VIEW_STATE, s3.view);
    try testing.expectEqual(@as(i32, 1), s3.disposed_generation_count);
    try testing.expectEqual(@as(i32, 0), s3.no_writers_generation_count);
}

test "InstanceEntry.applyChange: no_writers_generation_count increments only on resurrection from NO_WRITERS" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    var entry: InstanceEntry = .{ .handle = 2 };

    _ = entry.applyChange(.alive);
    const s2 = entry.applyChange(.not_alive_unregistered);
    try testing.expectEqual(@as(i32, 0), s2.no_writers_generation_count);

    const s3 = entry.applyChange(.alive);
    try testing.expectEqual(DDS.NEW_VIEW_STATE, s3.view);
    try testing.expectEqual(@as(i32, 0), s3.disposed_generation_count);
    try testing.expectEqual(@as(i32, 1), s3.no_writers_generation_count);
}

test "readRaw: sample_rank/generation_rank/absolute_generation_rank span a generation boundary in one batch" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    const ih = (try dr.instanceForKeyLocked(std.mem.zeroes([16]u8), DDS.HANDLE_NIL)).handle;

    // Three samples for the same instance, spanning one dispose/resurrect cycle:
    // gen 0 (alive) -> gen 0 (dispose) -> gen 1 (alive again).
    const d0 = try alloc.dupe(u8, &.{0x00});
    const pc0 = try alloc.create(PendingChange);
    pc0.* = .{
        .data = d0,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true, .disposed_generation_count = 0, .no_writers_generation_count = 0 },
    };
    try dr.pending.append(alloc, pc0);
    const d1 = try alloc.dupe(u8, &.{});
    const pc1 = try alloc.create(PendingChange);
    pc1.* = .{
        .data = d1,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NOT_NEW_VIEW_STATE, .instance_state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .instance_handle = ih, .valid_data = false, .disposed_generation_count = 0, .no_writers_generation_count = 0 },
    };
    try dr.pending.append(alloc, pc1);
    const d2 = try alloc.dupe(u8, &.{0x02});
    const pc2 = try alloc.create(PendingChange);
    pc2.* = .{
        .data = d2,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true, .disposed_generation_count = 1, .no_writers_generation_count = 0 },
    };
    try dr.pending.append(alloc, pc2);

    // Live instance state matches the most recent (highest-generation) sample.
    dr.instanceOfHandleLocked(ih).?.* = .{ .handle = ih, .instance_state = DDS.ALIVE_INSTANCE_STATE, .disposed_generation_count = 1, .no_writers_generation_count = 0 };

    var out: std.ArrayListUnmanaged(TakenSample) = .empty;
    defer {
        for (out.items) |s| alloc.free(s.data);
        out.deinit(alloc);
    }
    try dr.readRaw(&out, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);

    try testing.expectEqual(@as(usize, 3), out.items.len);

    try testing.expectEqual(@as(i32, 2), out.items[0].info.sample_rank);
    try testing.expectEqual(@as(i32, 1), out.items[0].info.generation_rank);
    try testing.expectEqual(@as(i32, 1), out.items[0].info.absolute_generation_rank);

    try testing.expectEqual(@as(i32, 1), out.items[1].info.sample_rank);
    try testing.expectEqual(@as(i32, 1), out.items[1].info.generation_rank);
    try testing.expectEqual(@as(i32, 1), out.items[1].info.absolute_generation_rank);

    try testing.expectEqual(@as(i32, 0), out.items[2].info.sample_rank);
    try testing.expectEqual(@as(i32, 0), out.items[2].info.generation_rank);
    try testing.expectEqual(@as(i32, 0), out.items[2].info.absolute_generation_rank);
}

test "takeRaw: absolute_generation_rank reflects live generation ahead of a stale queued sample" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    const ih = (try dr.instanceForKeyLocked(std.mem.zeroes([16]u8), DDS.HANDLE_NIL)).handle;
    const d = try alloc.dupe(u8, &.{0xAA});
    const pc = try alloc.create(PendingChange);
    pc.* = .{
        .data = d,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true, .disposed_generation_count = 0, .no_writers_generation_count = 0 },
    };
    try dr.pending.append(alloc, pc);
    // Instance has since disposed and resurrected once more, advancing the live count
    // past what this still-queued sample was stamped with at receipt time.
    dr.instanceOfHandleLocked(ih).?.* = .{ .handle = ih, .instance_state = DDS.ALIVE_INSTANCE_STATE, .disposed_generation_count = 1, .no_writers_generation_count = 0 };

    const taken = dr.takeRaw() orelse return error.TestExpectedNonNull;
    defer alloc.free(taken.data);
    try testing.expectEqual(@as(i32, 0), taken.info.sample_rank);
    try testing.expectEqual(@as(i32, 0), taken.info.generation_rank);
    try testing.expectEqual(@as(i32, 1), taken.info.absolute_generation_rank);
}

/// A queued sample of the instance with `key_hash`, for the autopurge tests.
fn appendTestSample(dr: *DataReaderImpl, alloc: std.mem.Allocator, key_hash: [16]u8, byte: u8) !void {
    const ih = (try dr.instanceForKeyLocked(key_hash, DDS.HANDLE_NIL)).handle;
    const pc = try alloc.create(PendingChange);
    pc.* = .{
        .data = try alloc.dupe(u8, &.{byte}),
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true },
        .key_hash = key_hash,
    };
    try dr.pending.append(alloc, pc);
}

test "purgeDueLocked: purging inside begin_access's window keeps later arrivals out of it" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);
    dr.autopurge_disposed_ns.store(std.time.ns_per_s, .monotonic);

    var key_a = std.mem.zeroes([16]u8);
    key_a[15] = 1;
    const key_b = std.mem.zeroes([16]u8);
    try appendTestSample(&dr, alloc, key_a, 0xA1);
    try appendTestSample(&dr, alloc, key_a, 0xA2);
    try appendTestSample(&dr, alloc, key_b, 0xB1);
    try dr.not_alive_since.put(alloc, key_a, .{ .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .since_ns = 0 });
    // begin_access() ordered these three; more arrive after it, one of them
    // of the purged instance.
    dr.ordered_access_watermark = dr.pending.items.len;
    try appendTestSample(&dr, alloc, key_b, 0xB2);
    try appendTestSample(&dr, alloc, key_a, 0xA3);

    dr.purgeDueLocked(std.time.ns_per_s);
    try testing.expectEqual(@as(?usize, 1), dr.ordered_access_watermark);
    const taken = dr.takeRaw() orelse return error.TestExpectedNonNull;
    defer alloc.free(taken.data);
    try testing.expectEqual(@as(u8, 0xB1), taken.data[0]);
    try testing.expect(dr.takeRaw() == null);
}

test "purgeDueLocked: an instance a coherent set holds samples of is purged again once they are given to the application" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);
    dr.autopurge_disposed_ns.store(std.time.ns_per_s, .monotonic);

    const key = std.mem.zeroes([16]u8);
    try appendTestSample(&dr, alloc, key, 0x01);
    const writer = std.mem.zeroes(Guid);
    var set: CommittedSet = .{ .writer_guid = writer, .publisher = writer, .group_cs = null, .complete = true };
    try set.samples.append(alloc, PendingChange{
        .data = try alloc.dupe(u8, &.{0x02}),
        .alloc = alloc,
        .info = dr.pending.items[0].info,
        .key_hash = key,
    });
    try dr.coherent_committed.append(alloc, set);
    try dr.not_alive_since.put(alloc, key, .{ .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .since_ns = 0 });

    // Due: its queued sample goes, but the set's is held, and so is the
    // instance's purge, which is not timed meanwhile.
    dr.purgeDueLocked(std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), dr.pending.items.len);
    try testing.expect(dr.not_alive_since.get(key).?.held);
    try testing.expectEqual(@as(?i64, null), dr.nextPurgeDueLocked());

    // begin_access() gives the set's sample to the application: it is due.
    dr.promoteCommittedSetLocked(0);
    try testing.expectEqual(@as(usize, 1), dr.pending.items.len);
    try testing.expectEqual(@as(?i64, std.time.ns_per_s), dr.nextPurgeDueLocked());
    dr.purgeDueLocked(std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), dr.pending.items.len);
    try testing.expect(dr.not_alive_since.get(key) == null);
}

test "purgeDueLocked: an instance held by a coherent set that is discarded is purged and forgotten" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);
    dr.autopurge_disposed_ns.store(std.time.ns_per_s, .monotonic);

    const key = std.mem.zeroes([16]u8);
    const ih = (try dr.instanceForKeyLocked(key, DDS.HANDLE_NIL)).handle;
    dr.instanceOfHandleLocked(ih).?.instance_state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE;
    const writer = std.mem.zeroes(Guid);
    var set: CommittedSet = .{ .writer_guid = writer, .publisher = writer, .group_cs = null, .complete = false };
    try set.samples.append(alloc, PendingChange{
        .data = try alloc.dupe(u8, &.{0x01}),
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .instance_handle = ih, .valid_data = false },
        .key_hash = key,
    });
    try dr.coherent_committed.append(alloc, set);
    try dr.not_alive_since.put(alloc, key, .{ .state = DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, .since_ns = 0 });

    dr.purgeDueLocked(std.time.ns_per_s);
    try testing.expect(dr.not_alive_since.get(key).?.held);
    try testing.expectEqual(@as(u32, 1), dr.instances.count());

    // begin_access() discards the set, as part of an incomplete group set:
    // the instance is due again, and the purge forgets it.
    dr.discardCommittedSetLocked(0);
    try testing.expectEqual(@as(?i64, std.time.ns_per_s), dr.nextPurgeDueLocked());
    dr.purgeDueLocked(std.time.ns_per_s);
    try testing.expect(dr.not_alive_since.get(key) == null);
    try testing.expectEqual(@as(u32, 0), dr.instances.count());
}

test "pinSamplesForLoan/releasePinnedSamples: round trip tracks outstanding_loans and frees on release" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    const ih: DDS.InstanceHandle_t = 1;
    const d0 = try alloc.dupe(u8, &.{0xAA});
    const pc0 = try alloc.create(PendingChange);
    pc0.* = .{
        .data = d0,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true },
    };
    try dr.pending.append(alloc, pc0);
    const d1 = try alloc.dupe(u8, &.{0xBB});
    const pc1 = try alloc.create(PendingChange);
    pc1.* = .{
        .data = d1,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true },
    };
    try dr.pending.append(alloc, pc1);

    try testing.expectEqual(@as(usize, 0), dr.outstanding_loans.load(.monotonic));
    const pinned = try dr.pinSamplesForLoan(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);
    defer alloc.free(pinned);
    try testing.expectEqual(@as(usize, 2), pinned.len);
    try testing.expectEqual(@as(usize, 2), dr.outstanding_loans.load(.monotonic));
    // Non-destructive: the samples are still visible in `pending`, now READ.
    try testing.expectEqual(@as(usize, 2), dr.pending.items.len);
    try testing.expectEqual(DDS.READ_SAMPLE_STATE, pc0.info.sample_state);

    dr.releasePinnedSamples(pinned);
    try testing.expectEqual(@as(usize, 0), dr.outstanding_loans.load(.monotonic));
    // Samples are still in `pending` (releasing a loan doesn't retire them --
    // only eviction does); the real leak check is `deinitTestReader`'s own
    // teardown sweep freeing them cleanly under the testing allocator.
    try testing.expectEqual(@as(usize, 2), dr.pending.items.len);
}

test "takeSamplesForLoan/releasePinnedSamples: destructive -- removes from pending immediately, frees on release" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    const ih: DDS.InstanceHandle_t = 1;
    const d0 = try alloc.dupe(u8, &.{0xAA});
    const pc0 = try alloc.create(PendingChange);
    pc0.* = .{
        .data = d0,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true },
    };
    try dr.pending.append(alloc, pc0);
    const d1 = try alloc.dupe(u8, &.{0xBB});
    const pc1 = try alloc.create(PendingChange);
    pc1.* = .{
        .data = d1,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = ih, .valid_data = true },
    };
    try dr.pending.append(alloc, pc1);

    try testing.expectEqual(@as(usize, 0), dr.outstanding_loans.load(.monotonic));
    const taken = try dr.takeSamplesForLoan(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);
    defer alloc.free(taken);
    try testing.expectEqual(@as(usize, 2), taken.len);
    try testing.expectEqual(@as(usize, 2), dr.outstanding_loans.load(.monotonic));
    // Destructive: removed from pending immediately, unlike pinSamplesForLoan.
    try testing.expectEqual(@as(usize, 0), dr.pending.items.len);
    try testing.expectEqualSlices(u8, &.{0xAA}, taken[0].data);
    try testing.expectEqualSlices(u8, &.{0xBB}, taken[1].data);

    // Ended as return_loan_raw ends it, releasing its instance holds too.
    dr.endLoanSamples(taken, true, null);
    try testing.expectEqual(@as(usize, 0), dr.outstanding_loans.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), dr.loan_holds.count());
    // Freed for real here (not deferred to deinitTestReader's sweep, since
    // pending is already empty) -- testing.allocator's leak check at scope
    // exit is the actual assertion that this didn't leak.
}

test "pinSamplesForLoan: a pinned sample survives eviction, freed only once the loan is released" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    const d0 = try alloc.dupe(u8, &.{0xCC});
    const pc0 = try alloc.create(PendingChange);
    pc0.* = .{
        .data = d0,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = 1, .valid_data = true },
    };
    try dr.pending.append(alloc, pc0);

    const pinned = try dr.pinSamplesForLoan(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);
    defer alloc.free(pinned);
    try testing.expectEqual(@as(usize, 1), pinned.len);
    try testing.expectEqual(@as(*PendingChange, pc0), pinned[0]);

    // Simulate the sample's LIFESPAN having now elapsed, then trigger the
    // same expiry-purge loop takeRaw() runs at its own top.
    pc0.expiry_ns = 1; // nanosecond 1 -- far in the past
    try testing.expect(dr.takeRaw() == null);
    try testing.expectEqual(@as(usize, 0), dr.pending.items.len);

    // Evicted from history, but the outstanding loan kept it alive: reading
    // through the pin is still valid, nothing was freed yet.
    try testing.expectEqualSlices(u8, &.{0xCC}, pinned[0].data);
    try testing.expectEqual(@as(usize, 1), dr.outstanding_loans.load(.monotonic));

    // Releasing the last reference frees it now (leak-checked by the
    // testing allocator if this doesn't happen).
    dr.releasePinnedSamples(pinned);
    try testing.expectEqual(@as(usize, 0), dr.outstanding_loans.load(.monotonic));
}

test "checkDeletePrecondition: PRECONDITION_NOT_MET while a loan is outstanding, OK once released" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    var dr = mkTestReaderForGenerationTests(alloc, &clock);
    defer deinitTestReader(&dr, alloc);

    try testing.expectEqual(DDS.RETCODE_OK, dr.checkDeletePrecondition());

    const d0 = try alloc.dupe(u8, &.{0xDD});
    const pc0 = try alloc.create(PendingChange);
    pc0.* = .{
        .data = d0,
        .alloc = alloc,
        .info = .{ .sample_state = DDS.NOT_READ_SAMPLE_STATE, .view_state = DDS.NEW_VIEW_STATE, .instance_state = DDS.ALIVE_INSTANCE_STATE, .instance_handle = 1, .valid_data = true },
    };
    try dr.pending.append(alloc, pc0);

    const pinned = try dr.pinSamplesForLoan(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1, null, null);
    defer alloc.free(pinned);
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, dr.checkDeletePrecondition());

    dr.releasePinnedSamples(pinned);
    try testing.expectEqual(DDS.RETCODE_OK, dr.checkDeletePrecondition());
}

test "late read and query conditions retire while reader storage remains pinned" {
    // Pause a create after admission, delete the reader, then finish tracking.
    // A second native reference keeps storage alive after the create returns.
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    const dr = try alloc.create(DataReaderImpl);
    dr.* = .{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };

    // Simulate vtCreateReadCondition's opening move: a create call has
    // validly entered (dr is still fully alive -- nothing has started
    // tearing it down yet) and successfully acquired a quiesce reference.
    try testing.expect(dr.quiesce.acquire());
    try testing.expect(dr.quiesce.acquire());
    defer dr.quiesce.release(dr, DataReaderImpl.reallyDeinit);

    // Now race in the reader's own deinit(). Our simulated create above
    // still holds a reference, so this must NOT free `dr` yet -- if it did,
    // everything below would be a use-after-free.
    dr.deinit();

    // Finish both creation paths after the retirement loop has already run.
    const rc = try waitset.ReadConditionImpl.init(
        alloc,
        dr.toDDSDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        DataReaderImpl.hasPendingDataFn,
        dr,
        DataReaderImpl.addDataNotifier,
        DataReaderImpl.removeDataNotifier,
        DataReaderImpl.removeReadCondition,
        DataReaderImpl.readerQuiesceAcquire,
        DataReaderImpl.readerQuiesceRelease,
    );
    try testing.expect(dr.trackReadCondition(rc.toCondition()));
    const qc = try waitset.QueryConditionImpl.init(
        alloc,
        dr.toDDSDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "",
        .{},
        DataReaderImpl.hasPendingDataFn,
        dr,
        DataReaderImpl.addDataNotifier,
        DataReaderImpl.removeDataNotifier,
        DataReaderImpl.removeReadCondition,
        DataReaderImpl.readerQuiesceAcquire,
        DataReaderImpl.readerQuiesceRelease,
    );
    try testing.expect(dr.trackReadCondition(qc.toCondition()));
    dr.quiesce.release(dr, DataReaderImpl.reallyDeinit); // create returns
    try testing.expectEqual(@as(usize, 2), dr.read_conditions.items.len);

    const ws = try waitset.WaitSetImpl.init(alloc);
    defer ws.deinit();
    for ([_]DDS.Condition{ rc.toCondition(), qc.toCondition() }) |condition| {
        const h = condition.vtable.get_c_abi_handle(condition.ptr);
        try testing.expect(@import("zidl_bindings").isEntityBoxRetired(h));
        try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, ws.toDDSWaitSet().attach_condition(condition));
    }
    // The remaining reference's deferred release frees both tracked conditions;
    // testing.allocator catches a leak or double free during that cleanup.
}

test "vtDeleteReadCondition: winning the race removes the condition before reallyDeinit's bulk loop can double-free it" {
    // Delete-side half of the same Greptile finding as the create-side test
    // above: without vtDeleteReadCondition holding a quiesce reference
    // across its own delete, reallyDeinit()'s bulk loop (from its own
    // already-taken read_conditions snapshot) and an explicit
    // delete_readcondition() call could independently decide to free the
    // same condition -- a double free.
    //
    // Driven deterministically for the same reason as the create-side test:
    // a real-thread version of this test also segfaults on
    // quiesce.acquire() dereferencing an already-freed reader whenever
    // delete_datareader() happens to win outright before the spawned
    // thread's delete_readcondition() call is even scheduled -- confirmed
    // directly, not hypothetically -- which is a different, out-of-scope
    // hazard, not the double-free this fix addresses.
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    const dr = try alloc.create(DataReaderImpl);
    dr.* = .{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };

    // Create and track a real condition up front -- single-threaded, no
    // race yet. This is the condition both "sides" below race to free.
    const rc = try waitset.ReadConditionImpl.init(
        alloc,
        dr.toDDSDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        DataReaderImpl.hasPendingDataFn,
        dr,
        DataReaderImpl.addDataNotifier,
        DataReaderImpl.removeDataNotifier,
        DataReaderImpl.removeReadCondition,
        DataReaderImpl.readerQuiesceAcquire,
        DataReaderImpl.readerQuiesceRelease,
    );
    try dr.read_conditions.append(alloc, rc.toCondition());

    // Simulate vtDeleteReadCondition's opening move: a delete call has
    // validly entered (dr is still fully alive) and successfully acquired.
    try testing.expect(dr.quiesce.acquire());

    // Race in the reader's own deinit(). Our simulated delete above still
    // holds a reference, so this must NOT free `dr` (or touch `rc`) yet.
    dr.deinit();

    // Simulate the rest of vtDeleteReadCondition: actually delete the
    // condition. This removes it from dr.read_conditions (via
    // ReadConditionImpl.deinit() -> remove_condition_fn ->
    // removeReadCondition, mu-locked) and frees it.
    rc.toCondition().deinit();

    // Release our simulated delete's reference -- the last one outstanding
    // (deinit() already dropped its own), so this must synchronously
    // trigger reallyDeinit() now. Its bulk loop must find read_conditions
    // already empty (rc removed itself above) and must not try to free
    // `rc` a second time.
    dr.quiesce.release(dr, DataReaderImpl.reallyDeinit);

    // If reallyDeinit() had incorrectly also tried to free `rc` above (the
    // bug this regresses), this would be a double free --
    // testing.allocator's DebugAllocator catches it.
}

// The two tests above simulate vtCreateReadCondition's/vtDeleteReadCondition's
// own acquire()/…/release() sequence by hand -- they prove the *protocol*
// (quiesce coordination + read_conditions bookkeeping) is correct if
// followed, but calling dr.quiesce.acquire() directly means they'd still
// pass even if the real guard were deleted from those two functions. The
// two tests below close that gap: they call the real, public
// create_readcondition()/delete_readcondition() and check the guard is
// actually there, using a spare held reference (rather than a second
// thread) to keep `dr` alive past deinit() without ever risking the
// already-freed-pointer hazard explained above.

test "vtCreateReadCondition: refuses to create once reader teardown has started" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    const dr = try alloc.create(DataReaderImpl);
    dr.* = .{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };

    // Hold a spare reference so deinit() below sets the tearing-down flag
    // without being able to free `dr` out from under this test yet.
    try testing.expect(dr.quiesce.acquire());
    dr.deinit();

    // With the fix, create_readcondition() must see the tearing-down flag
    // and refuse -- returning nil without ever touching read_conditions.
    // Without it, it would construct and track a real condition anyway
    // (dr.mu/read_conditions are still perfectly valid memory here, thanks
    // to the spare reference above), which no later snapshot could ever
    // find or tear down once this test's own release drops the reference.
    const rc = dr.toDDSDataReader().create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE);
    try testing.expectEqual(nil.nil_readcondition.ptr, rc.ptr);
    try testing.expectEqual(@as(usize, 0), dr.read_conditions.items.len);

    // Release the spare reference -- the last one outstanding, so this
    // correctly and synchronously tears `dr` down now.
    dr.quiesce.release(dr, DataReaderImpl.reallyDeinit);
}

test "vtDeleteReadCondition: backs off entirely once reader teardown has started" {
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    const dr = try alloc.create(DataReaderImpl);
    dr.* = .{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };

    // Create and track a real condition up front, single-threaded.
    const rc = try waitset.ReadConditionImpl.init(
        alloc,
        dr.toDDSDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        DataReaderImpl.hasPendingDataFn,
        dr,
        DataReaderImpl.addDataNotifier,
        DataReaderImpl.removeDataNotifier,
        DataReaderImpl.removeReadCondition,
        DataReaderImpl.readerQuiesceAcquire,
        DataReaderImpl.readerQuiesceRelease,
    );
    try dr.read_conditions.append(alloc, rc.toCondition());

    // Hold a spare reference so deinit() below sets the tearing-down flag
    // without being able to free `dr` (or tear down `rc` via its own bulk
    // loop) out from under this test yet.
    try testing.expect(dr.quiesce.acquire());
    dr.deinit();

    // With the fix, delete_readcondition() must see the tearing-down flag
    // and back off, touching neither `rc` nor read_conditions at all --
    // leaving `rc` for reallyDeinit()'s own bulk loop to free once this
    // test's release below lets it actually run. Without the fix, this call
    // would free `rc` here itself, and then reallyDeinit()'s bulk loop
    // would try to free the same (now-dangling) entry again.
    _ = dr.toDDSDataReader().delete_readcondition(rc.toDDSReadCondition());
    try testing.expectEqual(@as(usize, 1), dr.read_conditions.items.len);

    dr.quiesce.release(dr, DataReaderImpl.reallyDeinit);
}

test "ReadConditionImpl.deinit: a direct call (bypassing delete_readcondition) also backs off once reader teardown has started" {
    // A second real gap in the same Greptile finding as the two tests
    // above: vtDeleteReadCondition's own guard only covered
    // delete_readcondition() -- a direct `.deinit()` call on the handle is
    // an equally valid, documented way to destroy a condition (see
    // remove_condition_fn's doc comment; a Zig-native caller can reach it
    // without going through the C-ABI's delete_readcondition() at all), and
    // was still completely unguarded. Fixed by moving the guard down into
    // ReadConditionImpl.deinit()/QueryConditionImpl.deinit() themselves, so
    // every caller gets it regardless of entry point. This test is
    // identical to the one above except for calling `.deinit()` straight on
    // the handle instead of going through delete_readcondition().
    const alloc = testing.allocator;
    var clock = time_test.ManualClock.init(0);
    const dr = try alloc.create(DataReaderImpl);
    dr.* = .{
        .alloc = alloc,
        .topic_desc = nil.nil_topic_description,
        .subscriber = nil.nil_subscriber,
        .proto_reader = undefined,
        .qos = .{},
        .listener_ex_box = try ListenerBox(ZZDDS.DataReaderListenerEx).create(alloc, listenerExFromBase(nil.nil_dr_listener)),
        .listener_mask = 0,
        .instance_handle = 1,
        .status_changes = 0,
        .status_cond = null,
        .timer_clock = clock.clock(),
        .last_received_ns = .init(clock.clock().nowNs()),
        .data_notifiers = .empty,
        .read_conditions = .empty,
        .pending = .empty,
        .coherent_wip = .{},
        .coherent_committed = .empty,
        .coherent_committed_ready = false,
        .mu = .{},
    };

    const rc = try waitset.ReadConditionImpl.init(
        alloc,
        dr.toDDSDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        DataReaderImpl.hasPendingDataFn,
        dr,
        DataReaderImpl.addDataNotifier,
        DataReaderImpl.removeDataNotifier,
        DataReaderImpl.removeReadCondition,
        DataReaderImpl.readerQuiesceAcquire,
        DataReaderImpl.readerQuiesceRelease,
    );
    try dr.read_conditions.append(alloc, rc.toCondition());

    try testing.expect(dr.quiesce.acquire());
    dr.deinit();

    // Direct call, not through delete_readcondition()/vtDeleteReadCondition
    // at all -- must still see the tearing-down flag and back off.
    rc.deinit();
    try testing.expectEqual(@as(usize, 1), dr.read_conditions.items.len);

    dr.quiesce.release(dr, DataReaderImpl.reallyDeinit);
}

test "lifespanExpiryNs keeps expiry on same clock domain across wall-clock and no-RTC modes" {
    const ls_ns: i64 = 5 * std.time.ns_per_s;
    const epoch_src = history_mod.RtpsTimestamp.fromTime(.{ .sec = 1_700_000_000, .nanosec = 0 });
    const wall_now = time_mod.Time{ .sec = 1_700_000_001, .nanosec = 0 };
    const boot_now_ns: i64 = 10 * std.time.ns_per_s;

    // Hosted / wall-clock reader + valid source timestamp: uses source timestamp.
    try testing.expectEqual(
        epoch_src.toTime().toNs() + ls_ns,
        DataReaderImpl.lifespanExpiryNs(epoch_src, ls_ns, wall_now, wall_now.toNs()),
    );
    // Hosted / wall-clock reader + no-RTC writer: anchors to local clock.
    try testing.expectEqual(
        wall_now.toNs() + ls_ns,
        DataReaderImpl.lifespanExpiryNs(.invalid, ls_ns, wall_now, wall_now.toNs()),
    );
    // No-RTC reader + hosted peer (valid Unix-epoch source_timestamp): anchors
    // to local monotonic clock so expiry is reachable instead of epoch-mismatched.
    try testing.expectEqual(
        boot_now_ns + ls_ns,
        DataReaderImpl.lifespanExpiryNs(epoch_src, ls_ns, .invalid, boot_now_ns),
    );
    // No-RTC reader + no-RTC writer: anchors to local monotonic clock.
    try testing.expectEqual(
        boot_now_ns + ls_ns,
        DataReaderImpl.lifespanExpiryNs(.invalid, ls_ns, .invalid, boot_now_ns),
    );
}
