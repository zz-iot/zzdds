//! Adapter: typed DDS QoS (`DDS.DataWriterQos` / `DDS.DataReaderQos` +
//! `DDS.PresentationQosPolicy`) → the RTPS discovery wire structs generated
//! from `idl/rtps_discovery.idl`.
//!
//! This replaces `participant.zig`'s old `writerQosSnapshot` / `readerQosSnapshot`
//! (which produced the deleted `disc.QosSnapshot`). Every conditional-emission
//! decision the hand-rolled `sedp.zig` encoders made is reproduced here as an
//! `@optional` member set to `null` (skipped by `serializePlCdr`) vs. present.
//!
//! Duration conversion: DDS `Duration_t{sec,nanosec}` → RTPS `Duration_t
//! {seconds,fraction}` via `util/time.zig`'s `RtpsDuration.fromDuration`.
//!
//! What the adapter does NOT fill (the caller does, in `sedp.zig`):
//!   * `writerGuid` / `readerGuid`, `topicName`, `typeName`
//!   * `groupGuid` (GROUP-scope publisher only)
//!   * `partition` (from the Publisher/Subscriber PARTITION names)
//!   * `groupData` (from the Publisher/Subscriber GROUP_DATA; see `setGroupData`)
//!   * `topicData` (from the Topic's TOPIC_DATA; see `setTopicData`)
//!   * `unknown_params` (PID_TYPE_INFORMATION blob, writer only)

const std = @import("std");
const build_opts = @import("build_options");
const time_mod = @import("../util/time.zig");
const wire = @import("zzdds_disc_generated");

const DDS = @import("zzdds_generated").DDS;
const qos_match = @import("../dcps/qos_match.zig");

const Duration = time_mod.Duration;
const RtpsDuration = time_mod.RtpsDuration;

const DDS_INF_SEC: i32 = 0x7fff_ffff;
const DDS_INF_NS: u32 = 0xffff_ffff;

/// DDS `Duration_t` → RTPS wire `Duration_t`.
fn rtpsDur(sec: i32, nanosec: u32) wire.Duration_t {
    const rd = RtpsDuration.fromDuration(.{ .sec = sec, .nanosec = nanosec });
    return .{ .seconds = rd.seconds, .fraction = rd.fraction };
}

/// A DDS duration is "unset" when it is `{0,0}` (codegen default, meaning the
/// policy was never set) or the explicit INFINITE sentinel. The hand encoders
/// omitted DEADLINE / LATENCY_BUDGET / LIFESPAN / (default) LIVELINESS in that
/// case. Mirrors `writerQosSnapshot`'s `*_zero_*` normalisation.
fn durUnset(sec: i32, nanosec: u32) bool {
    if (sec == 0 and nanosec == 0) return true;
    if (sec == DDS_INF_SEC and nanosec == DDS_INF_NS) return true;
    return false;
}

/// LATENCY_BUDGET and TIME_BASED_FILTER, whose default is zero: omitted
/// then, as RTPS 2.5 §8.5.4.4 allows for a default value.
fn zeroOmitted(d: DDS.Duration_t) ?wire.Duration_t {
    if (d.sec == 0 and d.nanosec == 0) return null;
    return rtpsDur(d.sec, d.nanosec);
}

/// DURABILITY_SERVICE, omitted at its default: unset (all zero) or
/// DDS 1.4 §2.2.3's (no cleanup delay, KEEP_LAST 1, unlimited).
fn durabilityServiceWire(ds: DDS.DurabilityServiceQosPolicy) ?wire.DurabilityServiceWire {
    const no_delay = ds.service_cleanup_delay.sec == 0 and ds.service_cleanup_delay.nanosec == 0;
    const keep_last = ds.history_kind == .KEEP_LAST_HISTORY_QOS;
    const unset = ds.history_depth == 0 and ds.max_samples == 0 and ds.max_instances == 0 and ds.max_samples_per_instance == 0;
    const spec_default = ds.history_depth == 1 and ds.max_samples == DDS.LENGTH_UNLIMITED and
        ds.max_instances == DDS.LENGTH_UNLIMITED and ds.max_samples_per_instance == DDS.LENGTH_UNLIMITED;
    if (no_delay and keep_last and (unset or spec_default)) return null;
    return .{
        .service_cleanup_delay = rtpsDur(ds.service_cleanup_delay.sec, ds.service_cleanup_delay.nanosec),
        .history_kind = @backingInt(ds.history_kind),
        .history_depth = ds.history_depth,
        .max_samples = ds.max_samples,
        .max_instances = ds.max_instances,
        .max_samples_per_instance = ds.max_samples_per_instance,
    };
}

fn idsOf(policy: DDS.DataRepresentationQosPolicy) []const i16 {
    if (policy.value._buffer) |b| return b[0..policy.value._length];
    return &.{};
}

fn userDataOf(policy: DDS.UserDataQosPolicy) []const u8 {
    if (policy.value._buffer) |b| return b[0..policy.value._length];
    return &.{};
}

/// Static `sequence<short>` backings for `dataRepresentation` (the member
/// is always emitted; the adapter output borrows one of these or the QoS's
/// own list).
var REPR_XCDR1 = [_]i16{0};
var REPR_XCDR2 = [_]i16{2};
var REPR_READER_DEFAULT = [_]i16{ 2, 0 };

/// The generated inline sequence structs for `dataRepresentation` / `userData`
/// are structurally identical on `DiscoveredWriterData` and
/// `DiscoveredReaderData` but nominally distinct, so pass the target type.
fn reprSeq(comptime FT: type, xcdr2: bool) FT {
    return .{
        ._maximum = 1,
        ._length = 1,
        ._buffer = if (xcdr2) &REPR_XCDR2 else &REPR_XCDR1,
        ._release = false,
    };
}

/// A reader's whole list, borrowed, or `REPR_READER_DEFAULT` for none
/// (`qos_match.readerAccepts`).
fn readerReprSeq(comptime FT: type, ids: []const i16) FT {
    const list: []i16 = if (ids.len > 0) @constCast(ids) else &REPR_READER_DEFAULT;
    return .{
        ._maximum = @intCast(list.len),
        ._length = @intCast(list.len),
        ._buffer = list.ptr,
        ._release = false,
    };
}

fn OptChild(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn octetSeq(comptime FT: type, bytes: []const u8) OptChild(FT) {
    return .{
        ._maximum = @intCast(bytes.len),
        ._length = @intCast(bytes.len),
        ._buffer = @constCast(bytes.ptr),
        ._release = false,
    };
}

fn presentationWire(p: DDS.PresentationQosPolicy) ?wire.PresentationWire {
    const scope: u32 = @intCast(@backingInt(p.access_scope));
    if (scope == 0 and !p.coherent_access and !p.ordered_access) return null;
    return .{
        .access_scope = scope,
        .coherent_access = p.coherent_access,
        .ordered_access = p.ordered_access,
    };
}

fn livelinessWire(kind_ord: u32, lease_sec: i32, lease_ns: u32) ?wire.LivelinessWire {
    // {0,0} means "unset" → treat as INFINITE (matches writerQosSnapshot).
    const inf = lease_sec == 0 and lease_ns == 0;
    const s = if (inf) DDS_INF_SEC else lease_sec;
    const n = if (inf) DDS_INF_NS else lease_ns;
    // Hand encoder's `writeLivelinessPid`: omit only AUTOMATIC + INFINITE.
    if (kind_ord == 0 and s == DDS_INF_SEC and n == DDS_INF_NS) return null;
    return .{ .kind = kind_ord, .lease_duration = rtpsDur(s, n) };
}

/// `DDS.DataWriterQos` (+ its Publisher's PRESENTATION) → the QoS-derived
/// members of `DiscoveredWriterData`. Borrows `qos.user_data`'s buffer and a
/// static `dataRepresentation` backing; the returned struct is valid for as
/// long as `qos` is.
pub fn writerDiscoveredData(
    qos: DDS.DataWriterQos,
    presentation: DDS.PresentationQosPolicy,
) wire.DiscoveredWriterData {
    const reliable = qos.reliability.kind == .RELIABLE_RELIABILITY_QOS;
    const ud = userDataOf(qos.user_data);
    const keep_all = qos.history.kind == .KEEP_ALL_HISTORY_QOS;

    // Its offer (`qos_match.writerOffer`): the participant keeps each local
    // writer's QoS with its offer alone, having resolved it from its Topic's.
    const repr_xcdr2 = if (comptime build_opts.xtypes)
        qos_match.writerOffer(idsOf(qos.data_representation), &.{}) == qos_match.XCDR2
    else
        false; // non-XTypes writer advertised XCDR1

    return .{
        .reliability = .{
            .kind = if (reliable) 2 else 1,
            .max_blocking_time = rtpsDur(qos.reliability.max_blocking_time.sec, qos.reliability.max_blocking_time.nanosec),
        },
        .durabilityKind = @backingInt(qos.durability.kind),
        .userData = if (ud.len > 0) octetSeq(@FieldType(wire.DiscoveredWriterData, "userData"), ud) else null,
        .presentation = presentationWire(presentation),
        .deadline = if (durUnset(qos.deadline.period.sec, qos.deadline.period.nanosec))
            null
        else
            rtpsDur(qos.deadline.period.sec, qos.deadline.period.nanosec),
        .latencyBudget = zeroOmitted(qos.latency_budget.duration),
        .liveliness = livelinessWire(
            @backingInt(qos.liveliness.kind),
            qos.liveliness.lease_duration.sec,
            qos.liveliness.lease_duration.nanosec,
        ),
        .ownershipKind = @backingInt(qos.ownership.kind),
        .ownershipStrength = if (qos.ownership.kind == .EXCLUSIVE_OWNERSHIP_QOS)
            qos.ownership_strength.value
        else
            null,
        .destinationOrder = @backingInt(qos.destination_order.kind),
        .history = .{
            .kind = if (keep_all) 1 else 0,
            // KEEP_LAST depth must be >= 1; codegen default 0 → clamp.
            .depth = if (!keep_all and qos.history.depth < 1) 1 else qos.history.depth,
        },
        .lifespan = if (durUnset(qos.lifespan.duration.sec, qos.lifespan.duration.nanosec))
            null
        else
            rtpsDur(qos.lifespan.duration.sec, qos.lifespan.duration.nanosec),
        .durabilityService = durabilityServiceWire(qos.durability_service),
        .dataRepresentation = reprSeq(@FieldType(wire.DiscoveredWriterData, "dataRepresentation"), repr_xcdr2),
    };
}

/// `DDS.DataReaderQos` (+ its Subscriber's PRESENTATION) → the QoS-derived
/// members of `DiscoveredReaderData`.
pub fn readerDiscoveredData(
    qos: DDS.DataReaderQos,
    presentation: DDS.PresentationQosPolicy,
) wire.DiscoveredReaderData {
    const reliable = qos.reliability.kind == .RELIABLE_RELIABILITY_QOS;
    const ud = userDataOf(qos.user_data);

    // Every representation it accepts (`qos_match.readerAccepts`), so
    // writers of either match; non-XTypes accepts both too.
    const repr_ids: []const i16 = if (comptime build_opts.xtypes) idsOf(qos.data_representation) else &.{};

    return .{
        .reliability = .{
            .kind = if (reliable) 2 else 1,
            .max_blocking_time = rtpsDur(qos.reliability.max_blocking_time.sec, qos.reliability.max_blocking_time.nanosec),
        },
        .durabilityKind = @backingInt(qos.durability.kind),
        .ownershipKind = @backingInt(qos.ownership.kind),
        // MATCH ONLY: `encodeReaderData` nulls this before serialize so the
        // reader wire is unchanged (readers historically never emit it).
        .destinationOrder = @backingInt(qos.destination_order.kind),
        .userData = if (ud.len > 0) octetSeq(@FieldType(wire.DiscoveredReaderData, "userData"), ud) else null,
        .presentation = presentationWire(presentation),
        .deadline = if (durUnset(qos.deadline.period.sec, qos.deadline.period.nanosec))
            null
        else
            rtpsDur(qos.deadline.period.sec, qos.deadline.period.nanosec),
        .latencyBudget = zeroOmitted(qos.latency_budget.duration),
        .liveliness = livelinessWire(
            @backingInt(qos.liveliness.kind),
            qos.liveliness.lease_duration.sec,
            qos.liveliness.lease_duration.nanosec,
        ),
        .timeBasedFilter = zeroOmitted(qos.time_based_filter.minimum_separation),
        .dataRepresentation = readerReprSeq(@FieldType(wire.DiscoveredReaderData, "dataRepresentation"), repr_ids),
    };
}

/// Sets the GROUP_DATA member of a `DiscoveredWriterData` or
/// `DiscoveredReaderData` to its Publisher's or Subscriber's `bytes`,
/// borrowed; left absent when empty.
pub fn setGroupData(out: anytype, bytes: []const u8) void {
    const FT = @FieldType(@TypeOf(out.*), "groupData");
    out.groupData = if (bytes.len > 0) octetSeq(FT, bytes) else null;
}

/// `setGroupData`, for the TOPIC_DATA of the endpoint's Topic.
pub fn setTopicData(out: anytype, bytes: []const u8) void {
    const FT = @FieldType(@TypeOf(out.*), "topicData");
    out.topicData = if (bytes.len > 0) octetSeq(FT, bytes) else null;
}
