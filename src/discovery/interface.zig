//! Discovery plugin interface.
//!
//! Discovery is responsible for announcing local participants and endpoints to
//! remote participants, and for delivering notifications when remote participants
//! and endpoints are found or lost.
//!
//! The default implementation (spdp.zig + sedp.zig) uses the RTPS SPDP and SEDP
//! built-in endpoints over the transport layer. Alternatives include:
//!   - static.zig   — reads a config file; no network traffic
//!   - broker       — connects to a centralized discovery service (future)
//!   - mDNS/DNS-SD  — zero-configuration discovery (future)
//!
//! Discovery sits ABOVE the transport layer. The default SPDP/SEDP implementation
//! uses the transport to send/receive discovery traffic. Alternative implementations
//! may use entirely different mechanisms.

const std = @import("std");
const transport = @import("../transport/interface.zig");
const guid_mod = @import("../rtps/guid.zig");
const header_mod = @import("../rtps/message/header.zig");
const Runtime = @import("../runtime/core.zig").Runtime;
const trace = @import("../trace.zig");
const xtypes = @import("../xtypes/root.zig");
pub const origin = @import("origin.zig");
const PayloadRef = @import("../rtps/payload.zig").PayloadRef;
const Locator = transport.Locator;
const Transport = transport.Transport;

/// Typed DDS QoS (from dcps.idl codegen) and the RTPS discovery wire structs
/// (from idl/rtps_discovery.idl). The discovery plugin interface is expressed
/// directly in these — the old flat `QosSnapshot` is gone.
pub const DDS = @import("zzdds_generated").DDS;
pub const wire = @import("zzdds_disc_generated");

pub const Guid = guid_mod.Guid;
pub const GuidPrefix = guid_mod.GuidPrefix;
pub const EntityId = guid_mod.EntityId;
pub const EntityIds = guid_mod.EntityIds;
pub const VendorId = header_mod.VendorId;

/// Convenience aliases for the generated discovery wire structs.
pub const DiscoveredWriterData = wire.DiscoveredWriterData;
pub const DiscoveredReaderData = wire.DiscoveredReaderData;

// ── Field accessors over the generated Discovered{Writer,Reader}Data structs ──
// Both structs share these member names/shapes; the helpers are generic so
// call sites (participant.zig, qos_match.zig) need not branch W vs R or repeat
// the wire-encoding conventions (reliability is 1-based on the wire; several
// QoS members are @optional and absent => the DDS spec default).

/// Internal reliability kind: 0 = BEST_EFFORT, 1 = RELIABLE (wire is 1-based).
pub fn discReliabilityKind(q: anytype) u8 {
    return if (q.reliability.kind >= 2) 1 else 0;
}
pub fn discDurabilityKind(q: anytype) u8 {
    return @intCast(q.durabilityKind);
}
/// Liveliness kind ordinal; absent => AUTOMATIC (0).
pub fn discLivelinessKind(q: anytype) u8 {
    return if (q.liveliness) |l| @intCast(l.kind) else 0;
}
pub fn discOwnershipKind(q: anytype) u8 {
    return @intCast(q.ownershipKind);
}
/// Destination-order kind; absent (readers, off the wire) => BY_RECEPTION (0).
pub fn discDestOrderKind(q: anytype) u8 {
    const d = q.destinationOrder;
    return switch (@typeInfo(@TypeOf(d))) {
        .optional => @intCast(d orelse 0),
        else => @intCast(d),
    };
}
/// USER_DATA bytes, borrowed from the struct; empty when absent.
pub fn discUserData(q: anytype) []const u8 {
    const u = q.userData orelse return &.{};
    const b = u._buffer orelse return &.{};
    return b[0..u._length];
}
/// GROUP_DATA bytes (the endpoint's Publisher's or Subscriber's), borrowed
/// from the struct; empty when absent.
pub fn discGroupData(q: anytype) []const u8 {
    const g = q.groupData orelse return &.{};
    const b = g._buffer orelse return &.{};
    return b[0..g._length];
}

/// TOPIC_DATA bytes (the endpoint's Topic's), as `discGroupData`.
pub fn discTopicData(q: anytype) []const u8 {
    const t = q.topicData orelse return &.{};
    const b = t._buffer orelse return &.{};
    return b[0..t._length];
}

/// Whether two participants are in the same domain: RTPS 2.5 §8.5.5.1 checks
/// domain ID and domain tag, the tag compared exactly (case-sensitive, no
/// normalization), before any association.
pub fn sameDomain(a_id: u32, a_tag: []const u8, b_id: u32, b_tag: []const u8) bool {
    return a_id == b_id and std.mem.eql(u8, a_tag, b_tag);
}

/// Whether a decoded parameter list carries a standard parameter its decoder
/// did not recognize that has the must-understand bit (0x4000) set: RTPS 2.5
/// Table 9.6 treats one as an error, ignoring the submessage that carries it.
/// Vendor-specific PIDs (0x8000) are the vendor's own numbering and exempt.
pub fn hasUnknownMustUnderstand(unknown_params: anytype) bool {
    for (unknown_params) |p| {
        if (p.pid & 0xC000 == 0x4000) return true;
    }
    return false;
}

/// Information about the local participant broadcast to remote peers.
pub const ParticipantAnnouncement = struct {
    guid: Guid,
    domain_id: u32,
    /// RTPS domain tag (PID_DOMAIN_TAG), at most 256 bytes; empty is
    /// untagged. Peers associate only when `sameDomain`.
    domain_tag: []const u8 = "",
    /// Human-readable participant name (may be empty).
    name: []const u8,
    /// The participant's USER_DATA bytes (may be empty).
    user_data: []const u8 = &.{},
    /// Metatraffic locators: where this participant receives SPDP/SEDP messages.
    metatraffic_unicast_locators: []const Locator,
    metatraffic_multicast_locators: []const Locator,
    /// Default data locators: where this participant receives user DataWriter traffic.
    default_unicast_locators: []const Locator,
    default_multicast_locators: []const Locator,
    /// Lease duration in milliseconds. Remote peer removes this participant
    /// from its view if no announcement is received within this window.
    lease_duration_ms: u32,
    /// Whether this participant discovers peers by SPDP. Off, its remote
    /// participants come only from another source (the broker's view): SPDP
    /// announces to no one, and ignores what peers announce, while the
    /// participant's own endpoints still match through its own SEDP.
    peer_discovery: bool = true,
    /// Additional unicast peers to contact at startup (IP:port strings).
    /// Forwarded from the UDP config; used by SPDP to seed unicast locators
    /// on networks without multicast.
    initial_peers: []const []const u8 = &.{},
    /// Bit mask of built-in endpoints this participant supports (RTPS §8.5.4.2).
    builtin_endpoint_set: u32,
    /// zzdds vendor parameters for the SPDP payload, encoded little-endian
    /// and padded, without a sentinel: the broker service capabilities
    /// (0x8004) when this participant takes part in broker discovery. They
    /// are part of the canonical sample every peer sees.
    service_parameters: []const u8 = &.{},
    /// Hands out the participant's origin versions: each local sample SPDP
    /// builds takes the next one (PID_ZZDDS_ORIGIN_VERSION). Null announces
    /// none. Outlives the plugin's use of it.
    origin_clock: ?*origin.Clock = null,
    /// Optional reachability check for this participant's user-data transport,
    /// when it differs from the discovery transport (e.g. TCP data + UDP
    /// discovery). Null (the default) means the data transport IS the
    /// discovery transport — SPDP/SEDP's own discovery-filtered locators are
    /// already correct for user-data purposes too, and no separate filtering
    /// pass is needed. Set only by DomainParticipantImpl when it constructed
    /// a dedicated data transport.
    data_reachable: ?DataLocatorReachability = null,
    /// Traces this participant's discovery endpoints (SPDP, SEDP, WLP) for
    /// as long as the plugin serves it. Null traces nothing. A plugin with
    /// no RTPS endpoints of its own ignores it.
    tracer: ?trace.Tracer = null,
    /// Optional cap on distinct remote participants retained by SPDP (0 = unlimited).
    max_remote_participants: u32 = 0,
    /// Optional cap on distinct remote endpoints retained by discovery (0 = unlimited).
    max_remote_endpoints: u32 = 0,
    /// The participant's `rtps.fragment_size`: its builtin writers (SEDP,
    /// WLP, TypeLookup) fragment what they send at it, as its own writers do.
    fragment_size: u16 = @import("../rtps/writer_sm.zig").DEFAULT_FRAG_SIZE,
    /// The participant's registered type metadata, which a TypeLookup
    /// service answers from. Null serves none. Outlives the plugin's use of it.
    type_metadata: ?*xtypes.Registry = null,
    /// Whether the participant runs the TypeLookup service, in a library
    /// built with it (config `xtypes.type_lookup_enabled`). Without it, the
    /// service is neither advertised nor run, and `typeJudgement` has no
    /// answers.
    type_lookup: bool = true,
};

/// Injected capability letting discovery (SPDP/SEDP, always UDP) ask whether a
/// locator is reachable by the *participant's* user-data transport, without
/// discovery ever holding a reference to that transport itself.
pub const DataLocatorReachability = struct {
    ctx: *anyopaque,
    can_reach: *const fn (ctx: *anyopaque, loc: *const Locator) bool,

    pub fn reaches(self: DataLocatorReachability, loc: *const Locator) bool {
        return self.can_reach(self.ctx, loc);
    }
};

/// Information about a local DataWriter endpoint.
pub const WriterAnnouncement = struct {
    guid: Guid,
    participant_guid: Guid,
    /// Publisher group GUID for GROUP-scope coherent sets (PID_GROUP_GUID = 0x0052).
    /// Null for writers not in a GROUP presentation publisher.
    group_guid: ?Guid = null,
    topic_name: []const u8,
    type_name: []const u8,
    /// The writer's DataWriter QoS. SEDP runs it through `qos_adapter` to build
    /// the wire struct.
    qos: DDS.DataWriterQos,
    /// The parent Publisher's PRESENTATION QoS (Publisher-level, not on the
    /// DataWriter QoS).
    presentation: DDS.PresentationQosPolicy = .{},
    /// The parent Publisher's PARTITION names. Empty = default partition ("").
    /// Borrowed for the duration of the `prepare_writer` call.
    partition_names: []const []const u8 = &.{},
    /// The parent Publisher's GROUP_DATA bytes. Empty = none. Borrowed as
    /// `partition_names` is.
    group_data: []const u8 = &.{},
    /// The Topic's TOPIC_DATA bytes, as `group_data`.
    topic_data: []const u8 = &.{},
    /// TypeObject bytes (zidl-generated), or empty slice if not available.
    type_object: []const u8,
    /// CDR-encoded XTypes TypeInformation blob (PID_TYPE_INFORMATION = 0x0075).
    /// Empty slice if not available; SEDP will omit the PID in that case.
    type_info_cdr: []const u8,
    /// This content's origin version (PID_ZZDDS_ORIGIN_VERSION), allocated
    /// once when the change is prepared. Null announces none.
    origin: ?origin.Version = null,
    /// The version the endpoint's disposal carries, should it be deleted
    /// with this content: a later revision than `origin`, allocated with it
    /// so that retracting cannot fail.
    removal_origin: ?origin.Version = null,

    /// A copy owning every slice, and the QoS fields that own heap storage,
    /// for a holder that keeps the announcement past the call. Free with
    /// `deinit`.
    pub fn clone(self: WriterAnnouncement, alloc: std.mem.Allocator) !WriterAnnouncement {
        var out = self;
        out.topic_name = try alloc.dupe(u8, self.topic_name);
        errdefer alloc.free(out.topic_name);
        out.type_name = try alloc.dupe(u8, self.type_name);
        errdefer alloc.free(out.type_name);
        out.partition_names = try dupeNames(alloc, self.partition_names);
        errdefer freeNames(alloc, out.partition_names);
        out.group_data = try alloc.dupe(u8, self.group_data);
        errdefer alloc.free(out.group_data);
        out.topic_data = try alloc.dupe(u8, self.topic_data);
        errdefer alloc.free(out.topic_data);
        out.type_object = try alloc.dupe(u8, self.type_object);
        errdefer alloc.free(out.type_object);
        out.type_info_cdr = try alloc.dupe(u8, self.type_info_cdr);
        errdefer alloc.free(out.type_info_cdr);
        out.qos = try cloneEndpointQos(alloc, self.qos);
        return out;
    }

    /// Frees a `clone`.
    pub fn deinit(self: *WriterAnnouncement, alloc: std.mem.Allocator) void {
        alloc.free(self.topic_name);
        alloc.free(self.type_name);
        freeNames(alloc, self.partition_names);
        alloc.free(self.group_data);
        alloc.free(self.topic_data);
        alloc.free(self.type_object);
        alloc.free(self.type_info_cdr);
        deinitEndpointQos(alloc, &self.qos);
    }
};

/// Information about a local DataReader endpoint.
pub const ReaderAnnouncement = struct {
    guid: Guid,
    participant_guid: Guid,
    /// As `WriterAnnouncement.origin` and `.removal_origin`.
    origin: ?origin.Version = null,
    removal_origin: ?origin.Version = null,
    topic_name: []const u8,
    type_name: []const u8,
    qos: DDS.DataReaderQos,
    presentation: DDS.PresentationQosPolicy = .{},
    partition_names: []const []const u8 = &.{},
    /// The parent Subscriber's GROUP_DATA bytes, as `WriterAnnouncement`'s.
    group_data: []const u8 = &.{},
    /// The Topic's TOPIC_DATA bytes, as `WriterAnnouncement`'s.
    topic_data: []const u8 = &.{},
    /// CDR-encoded XTypes TypeInformation blob (PID_TYPE_INFORMATION = 0x0075).
    /// Empty slice if not available; SEDP will omit the PID in that case.
    type_info_cdr: []const u8,

    /// As `WriterAnnouncement.clone`.
    pub fn clone(self: ReaderAnnouncement, alloc: std.mem.Allocator) !ReaderAnnouncement {
        var out = self;
        out.topic_name = try alloc.dupe(u8, self.topic_name);
        errdefer alloc.free(out.topic_name);
        out.type_name = try alloc.dupe(u8, self.type_name);
        errdefer alloc.free(out.type_name);
        out.partition_names = try dupeNames(alloc, self.partition_names);
        errdefer freeNames(alloc, out.partition_names);
        out.group_data = try alloc.dupe(u8, self.group_data);
        errdefer alloc.free(out.group_data);
        out.topic_data = try alloc.dupe(u8, self.topic_data);
        errdefer alloc.free(out.topic_data);
        out.type_info_cdr = try alloc.dupe(u8, self.type_info_cdr);
        errdefer alloc.free(out.type_info_cdr);
        out.qos = try cloneEndpointQos(alloc, self.qos);
        return out;
    }

    /// Frees a `clone`.
    pub fn deinit(self: *ReaderAnnouncement, alloc: std.mem.Allocator) void {
        alloc.free(self.topic_name);
        alloc.free(self.type_name);
        freeNames(alloc, self.partition_names);
        alloc.free(self.group_data);
        alloc.free(self.topic_data);
        alloc.free(self.type_info_cdr);
        deinitEndpointQos(alloc, &self.qos);
    }
};

fn dupeNames(alloc: std.mem.Allocator, names: []const []const u8) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |n| alloc.free(n);
        alloc.free(out);
    }
    for (names) |n| {
        out[copied] = try alloc.dupe(u8, n);
        copied += 1;
    }
    return out;
}

fn freeNames(alloc: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| alloc.free(n);
    alloc.free(names);
}

/// A copy of an endpoint QoS owning its heap fields: the ones the
/// participant clones for its own endpoint records (USER_DATA and
/// DATA_REPRESENTATION).
fn cloneEndpointQos(alloc: std.mem.Allocator, qos: anytype) !@TypeOf(qos) {
    var out = qos;
    if (comptime @import("build_options").xtypes) {
        out.data_representation.value = try qos.data_representation.value.clone(alloc);
    }
    errdefer if (comptime @import("build_options").xtypes) out.data_representation.value.deinit(alloc);
    out.user_data = try cloneUserData(alloc, qos.user_data);
    return out;
}

fn deinitEndpointQos(alloc: std.mem.Allocator, qos: anytype) void {
    if (comptime @import("build_options").xtypes) qos.data_representation.value.deinit(alloc);
    freeUserData(alloc, qos.user_data);
}

/// A copy of USER_DATA owning its buffer; free with `freeUserData`.
pub fn cloneUserData(
    alloc: std.mem.Allocator,
    source: DDS.UserDataQosPolicy,
) !DDS.UserDataQosPolicy {
    var result = source;
    const len = source.value._length;
    if (len == 0) {
        result.value = .{};
        return result;
    }
    const buffer = try alloc.alloc(u8, len);
    @memcpy(buffer, source.value._buffer.?[0..len]);
    result.value = .{
        ._maximum = len,
        ._length = len,
        ._buffer = buffer.ptr,
        ._release = true,
    };
    return result;
}

pub fn freeUserData(alloc: std.mem.Allocator, value: DDS.UserDataQosPolicy) void {
    if (value.value._release and value.value._buffer != null) {
        alloc.free(value.value._buffer.?[0..value.value._maximum]);
    }
}

/// Data about a discovered remote participant.
pub const ParticipantData = struct {
    guid: Guid,
    domain_id: u32,
    /// The participant's domain tag; empty when it announced none.
    domain_tag: []const u8 = "",
    name: []const u8,
    /// The participant's USER_DATA bytes; empty when it sent none.
    user_data: []const u8 = &.{},
    metatraffic_unicast_locators: []const Locator,
    metatraffic_multicast_locators: []const Locator,
    default_unicast_locators: []const Locator,
    default_multicast_locators: []const Locator,
    /// Same locators as default_unicast_locators/default_multicast_locators,
    /// but filtered for reachability by the local participant's user-data
    /// transport (via ParticipantAnnouncement.data_reachable) instead of the
    /// discovery transport. Empty when no data_reachable check was configured
    /// for the local participant (the common case — see filterKnownParticipantLocators).
    default_unicast_locators_for_data: []const Locator = &.{},
    default_multicast_locators_for_data: []const Locator = &.{},
    lease_duration_ms: u32,
    builtin_endpoint_set: u32,
    /// VendorId from the RTPS Message header (§9.4.1) that carried this
    /// participant's SPDP announcement. Used to work around known per-vendor
    /// RTPS wire-format quirks (see header_mod.needsPidCoherentSetMarker).
    vendor_id: VendorId,
    /// The announcement's origin version, from a zzdds peer that sent one.
    origin: ?origin.Version = null,
    /// Raw PL_CDR parameter list (encap header + params + sentinel) exactly as
    /// received. Borrowed for the callback's duration only. Left empty by the
    /// default SPDP/SEDP path — a broker discovery plugin that persists
    /// participant records owns that lifetime decision (design doc §6).
    raw_parameter_list: []const u8 = &.{},
};

/// Data about a discovered remote DataWriter.
pub const WriterData = struct {
    guid: Guid,
    participant_guid: Guid,
    topic_name: []const u8,
    type_name: []const u8,
    /// The decoded RTPS wire QoS, borrowed for the callback's duration.
    /// `unknown_params` retains every unrecognised PID verbatim (lossless).
    qos: *const DiscoveredWriterData,
    /// PARTITION names for this writer — the legacy PID_PARTITION (0x0035)
    /// sequence when the peer sent that, else the decoded `qos.partition`
    /// member. Materialised by `sedp.zig` so match sites need not re-walk the
    /// sequence; borrowed for the callback's duration (the consumer deep-copies).
    partition_names: []const []const u8 = &.{},
    /// Unicast locators for direct writer → reader messaging.
    unicast_locators: []const Locator,
    multicast_locators: []const Locator,
    /// Remote XTypes TypeInformation blob (PID_TYPE_INFORMATION), may be empty.
    type_object: []const u8 = &.{},
    /// As `ParticipantData.origin`.
    origin: ?origin.Version = null,
    /// Raw PL_CDR parameter list as received; borrowed for the callback's
    /// duration only. Empty unless populated by the plugin.
    raw_parameter_list: []const u8 = &.{},
};

/// Data about a discovered remote DataReader.
pub const ReaderData = struct {
    guid: Guid,
    participant_guid: Guid,
    topic_name: []const u8,
    type_name: []const u8,
    qos: *const DiscoveredReaderData,
    partition_names: []const []const u8 = &.{},
    unicast_locators: []const Locator,
    multicast_locators: []const Locator,
    type_object: []const u8 = &.{},
    /// Its PID_TYPE_CONSISTENCY; null when it announced none.
    type_consistency: ?TypeConsistency = null,
    origin: ?origin.Version = null,
    raw_parameter_list: []const u8 = &.{},
};

/// Callbacks delivered to the DCPS/RTPS layer when discovery events occur.
/// All callbacks are invoked from the discovery plugin's internal thread(s).
/// Implementations must not block; they should enqueue the event and return.
pub const Callbacks = struct {
    ctx: *anyopaque,
    /// SPDP reports changes to built-in endpoints or locators here when
    /// there is no accompanying participant USER_DATA update.
    on_participant_routes_changed: ?*const fn (*anyopaque, *const ParticipantData) void = null,
    on_participant_discovered: *const fn (ctx: *anyopaque, data: *const ParticipantData) void,
    on_participant_lost: *const fn (ctx: *anyopaque, guid: Guid) void,
    on_writer_discovered: *const fn (ctx: *anyopaque, data: *const WriterData) void,
    on_writer_lost: *const fn (ctx: *anyopaque, guid: Guid) void,
    on_reader_discovered: *const fn (ctx: *anyopaque, data: *const ReaderData) void,
    on_reader_lost: *const fn (ctx: *anyopaque, guid: Guid) void,
    /// WLP (RTPS §8.4.13): a remote participant's ParticipantMessageData
    /// arrived, asserting liveliness for `kind` (LivelinessQosPolicyKind
    /// ordinal -- 0=AUTOMATIC, 1=MANUAL_BY_PARTICIPANT) across its whole
    /// participant. `prefix` identifies the remote participant, not a
    /// specific writer -- the callee must refresh every matched writer from
    /// that prefix with that kind.
    on_wlp_alive: *const fn (ctx: *anyopaque, prefix: GuidPrefix, kind: u8) void,
    /// The origin disposed an endpoint, with its removal's origin version:
    /// told instead of `on_writer_lost` or `on_reader_lost` when set.
    on_endpoint_removed: ?*const fn (ctx: *anyopaque, guid: Guid, is_writer: bool, removal: origin.Version) void = null,
    /// A newly discovered remote endpoint was dropped by the discovery layer
    /// because `max_remote_endpoints` was reached.
    on_endpoint_dropped: ?*const fn (ctx: *anyopaque, guid: Guid, is_writer: bool) void = null,
    /// A known participant now serves types. Retry its unresolved pairs.
    on_type_server_available: ?*const fn (ctx: *anyopaque, prefix: GuidPrefix) void = null,
    /// XTypes: the types of endpoints of the participant `prefix` were
    /// judged (see `Discovery.typeJudgement`): their pairs that waited can
    /// be decided.
    on_types_judged: ?*const fn (ctx: *anyopaque, prefix: GuidPrefix) void = null,
};

/// A DataReader's TypeConsistencyEnforcementQosPolicy (DDS-XTypes 1.3
/// §7.6.3.4), as PID_TYPE_CONSISTENCY carries it: a short kind, then five
/// booleans. The defaults are 1.3's.
pub const TypeConsistency = struct {
    /// ALLOW_TYPE_COERCION (kind 1): the reader's type need only be
    /// assignable from the writer's. DISALLOW_TYPE_COERCION (kind 0): it
    /// must be equivalent.
    allow_type_coercion: bool = true,
    ignore_sequence_bounds: bool = true,
    ignore_string_bounds: bool = true,
    ignore_member_names: bool = false,
    prevent_type_widening: bool = false,
    force_type_validation: bool = false,

    pub const pid: u16 = 0x0074;

    /// A local DataReader's policy: its QoS's TYPE_CONSISTENCY, or the 1.3
    /// defaults without XTypes.
    pub fn ofReaderQos(qos: *const DDS.DataReaderQos) TypeConsistency {
        if (comptime !@hasField(DDS.DataReaderQos, "type_consistency")) return .{};
        const p = qos.type_consistency;
        return .{
            .allow_type_coercion = p.kind != .DISALLOW_TYPE_COERCION,
            .ignore_sequence_bounds = p.ignore_sequence_bounds,
            .ignore_string_bounds = p.ignore_string_bounds,
            .ignore_member_names = p.ignore_member_names,
            .prevent_type_widening = p.prevent_type_widening,
            .force_type_validation = p.force_type_validation,
        };
    }

    /// A remote reader that announces none: the 1.3 defaults when it
    /// announces TypeInformation, else DISALLOW_TYPE_COERCION, as 1.3 says
    /// for a reader without XTypes. 1.3 §7.6.3.4.1 says DISALLOW for both;
    /// see docs/design/type-consistency.md for why zzdds doesn't.
    pub fn ofAbsent(has_type_information: bool) TypeConsistency {
        return if (has_type_information) .{} else disallowed;
    }

    const disallowed: TypeConsistency = .{
        .allow_type_coercion = false,
        .ignore_sequence_bounds = false,
        .ignore_string_bounds = false,
        .prevent_type_widening = true,
    };

    /// The parameter's value, 8 bytes with padding.
    pub fn encode(self: TypeConsistency, little_endian: bool) [8]u8 {
        var out: [8]u8 = @splat(0);
        std.mem.writeInt(u16, out[0..2], @intFromBool(self.allow_type_coercion), if (little_endian) .little else .big);
        out[2] = @intFromBool(self.ignore_sequence_bounds);
        out[3] = @intFromBool(self.ignore_string_bounds);
        out[4] = @intFromBool(self.ignore_member_names);
        out[5] = @intFromBool(self.prevent_type_widening);
        out[6] = @intFromBool(self.force_type_validation);
        return out;
    }

    /// A received value. One with only the kind takes the kind's defaults
    /// (1.3 §7.6.3.4.1); an unknown kind is taken as DISALLOW, the stricter.
    /// DISALLOW sets the assignability options, but not
    /// force_type_validation, which applies with either kind (§7.6.3.4.2).
    pub fn decode(bytes: []const u8, little_endian: bool) TypeConsistency {
        if (bytes.len < 2) return disallowed;
        const kind = std.mem.readInt(u16, bytes[0..2], if (little_endian) .little else .big);
        if (kind != 1) {
            var d = disallowed;
            if (bytes.len >= 7) d.force_type_validation = bytes[6] != 0;
            return d;
        }
        if (bytes.len < 7) return .{};
        return .{
            .ignore_sequence_bounds = bytes[2] != 0,
            .ignore_string_bounds = bytes[3] != 0,
            .ignore_member_names = bytes[4] != 0,
            .prevent_type_widening = bytes[5] != 0,
            .force_type_validation = bytes[6] != 0,
        };
    }
};

/// Whether a reader's type is assignable from a writer's, when one is local
/// and the other a remote endpoint whose type differs.
pub const TypeQuery = struct {
    /// The remote endpoint.
    endpoint: Guid,
    is_writer: bool,
    /// Its type name, for logs.
    type_name: []const u8,
    /// Its PID_TYPE_INFORMATION.
    type_information: []const u8,
    /// The local endpoint's minimal type identifier.
    local: xtypes.TypeKey,
    /// The reader's policy: the remote's for a remote reader, the local's
    /// for a remote writer.
    consistency: TypeConsistency,
    /// Whether the pair's data representation is encoding version 2: the
    /// remote endpoint's, which a match requires the local one's to equal.
    /// Appendable types are delimited only in version 2 (§7.2.4.2).
    encoding_version_2: bool,
};

/// A TypeQuery's answer once the remote type is fetched and compared.
pub const TypeJudgement = enum {
    assignable,
    not_assignable,
    /// The remote type couldn't be had: its participant serves none, or it
    /// was too large. Such a pair waits and never matches.
    unresolved,
    /// The remote TypeObjects were malformed, or beyond the comparison's
    /// limits.
    invalid,
};

/// Per-tick facts fed into a Discovery plugin's WLP periodic driver (RTPS
/// §8.7.2.2.3), gathered by participant.zig's checkTimers() from its
/// active_writers. The plugin (see discovery/wlp.zig) owns all timing
/// decisions -- this is raw input only.
pub const WlpTickInfo = struct {
    has_automatic: bool,
    min_automatic_lease_ns: i64,
    has_manual_by_participant: bool,
    min_manual_lease_ns: i64,
    /// max(per-writer last-assert timestamp) across MANUAL_BY_PARTICIPANT
    /// writers -- write()/assert_liveliness()/dispose()/unregister_instance()
    /// all count as an assertion (writer.zig's liveliness_last_ns).
    manual_asserted_since_ns: i64,
};

/// The Discovery plugin vtable.
pub const Discovery = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// Begin discovery. The plugin should start sending participant announcements
        /// and listening for remote announcements. Callbacks are stored and invoked
        /// as peers are discovered. A plugin serves one participant at a
        /// time: it fails while another participant's discovery runs or is
        /// stopping, and once `stop` returns serves the next participant as
        /// a new plugin would.
        /// After a failure, nothing is left running and `stop` is not called.
        start: *const fn (
            ctx: *anyopaque,
            local: *const ParticipantAnnouncement,
            callbacks: *const Callbacks,
        ) anyerror!void,

        /// Stop discovery and release resources. No callbacks will be invoked after
        /// this returns. Called only after a successful `start`.
        stop: *const fn (ctx: *anyopaque) void,

        /// Reserves what announcing the local DataWriter `info` describes
        /// needs, and what disposing it once announced needs, so neither
        /// `announce_writer` nor `retract_writer` can fail for lack of local
        /// resources (docs/design/concurrency/architecture.md#local-endpoint-publication-announcement-and-disposal).
        /// Called again for the same GUID, holds `info` as its replacement,
        /// undecided: `adopt_writer` makes it what is announced, and
        /// `abandon_writer` drops it, keeping what was. May be called before
        /// `start`. Fails changing nothing.
        prepare_writer: *const fn (ctx: *anyopaque, info: *const WriterAnnouncement) anyerror!void,

        /// Makes the replacement `prepare_writer` holds for the local
        /// DataWriter `guid` what its next `announce_writer` commits. Does
        /// nothing when there is none. Null for a plugin that holds none.
        adopt_writer: ?*const fn (ctx: *anyopaque, guid: Guid) void = null,

        /// Drops the replacement `prepare_writer` holds for the local
        /// DataWriter `guid`, keeping what it replaced. Does nothing when
        /// there is none. Null for a plugin that holds none.
        abandon_writer: ?*const fn (ctx: *anyopaque, guid: Guid) void = null,

        /// Commits the prepared announcement of the local DataWriter `guid`
        /// to the discovery record, from which it reaches remote peers. Does
        /// nothing for a writer not prepared. The participant never calls it
        /// for a writer it has retracted, nor `retract_writer` while it runs,
        /// nor again for the same writer before it returns: what it commits
        /// last is what was adopted last.
        announce_writer: *const fn (ctx: *anyopaque, guid: Guid) void,

        /// Disposes of the local DataWriter `guid` (e.g. on
        /// delete_datawriter) if announced, and releases what
        /// `prepare_writer` reserved. Does nothing for a writer not prepared.
        retract_writer: *const fn (ctx: *anyopaque, guid: Guid) void,

        /// `prepare_writer`, for a local DataReader.
        prepare_reader: *const fn (ctx: *anyopaque, info: *const ReaderAnnouncement) anyerror!void,

        /// `adopt_writer`, for a local DataReader.
        adopt_reader: ?*const fn (ctx: *anyopaque, guid: Guid) void = null,

        /// `abandon_writer`, for a local DataReader.
        abandon_reader: ?*const fn (ctx: *anyopaque, guid: Guid) void = null,

        /// `announce_writer`, for a local DataReader.
        announce_reader: *const fn (ctx: *anyopaque, guid: Guid) void,

        /// `retract_writer`, for a local DataReader.
        retract_reader: *const fn (ctx: *anyopaque, guid: Guid) void,

        /// Free the discovery plugin instance.
        deinit: *const fn (ctx: *anyopaque) void,

        /// RTPS §8.7.2.2.3: drive WLP's periodic AUTOMATIC/MANUAL_BY_PARTICIPANT
        /// liveliness broadcast. Called from participant.zig's checkTimers(),
        /// which runs only when an endpoint's timer check is due, not on a
        /// fixed period: a plugin must not depend on one. No-op for plugins
        /// that don't implement WLP (standalone SpdpEndpoints, DirectDiscovery).
        wlp_tick: *const fn (ctx: *anyopaque, now_ns: i64, info: WlpTickInfo) void,

        /// Puts the plugin's own work on the participant's runtime, before
        /// `start`: its timers on the runtime clock, and what it receives
        /// queued for runtime contexts. Fails while another participant's
        /// discovery runs, or is stopping, on a different runtime; otherwise
        /// the runtime replaces one an earlier participant used, and a failure
        /// fails the participant's creation. A plugin must start no thread of
        /// its own. Null for a plugin with no work of its own.
        attach_runtime: ?*const fn (ctx: *anyopaque, rt: *Runtime) anyerror!void = null,

        /// After a successful `start`, before `stop`: the participant's
        /// unicast locators changed (an interface was added or removed), and
        /// its announcement should carry these from now on, sent at once.
        /// Fails changing nothing; the participant tries again at the next
        /// change. Null for a plugin whose announcement carries no locators.
        update_locators: ?*const fn (ctx: *anyopaque, metatraffic_unicast: []const Locator, default_unicast: []const Locator) anyerror!void = null,

        /// After a successful `start`, before `stop`: the participant's
        /// USER_DATA changed, and its announcement should carry `user_data`
        /// (borrowed for the call) from now on, sent at once, so peers
        /// report it as an update of the participant. Fails changing
        /// nothing. Null for a plugin whose announcement carries none.
        update_user_data: ?*const fn (ctx: *anyopaque, user_data: []const u8) anyerror!void = null,

        /// After a successful `start`, before `stop`: a copy, in `alloc`, of
        /// the participant data payload announced now, exactly, so a broker
        /// introduction can carry it. Null from the call before `start`, and
        /// the field null for a plugin that announces no such payload.
        copy_local_sample: ?*const fn (ctx: *anyopaque, alloc: std.mem.Allocator) error{OutOfMemory}!?[]u8 = null,

        /// Every local endpoint's last committed announcement, in `alloc`,
        /// for a broker inventory cut. Null for a plugin that keeps none.
        committed_endpoints: ?*const fn (ctx: *anyopaque, alloc: std.mem.Allocator) error{OutOfMemory}![]CommittedEndpoint = null,

        /// Tells `observer` of each local endpoint change committed from
        /// now on; null to stop. Null for a plugin that keeps none.
        set_endpoint_observer: ?*const fn (ctx: *anyopaque, observer: ?EndpointObserver) void = null,

        /// Evidence of a remote entity from the broker's view, reconciled
        /// with what direct discovery holds of it before the participant
        /// hears of it. Not under a lock the plugin's callbacks take. Null
        /// for a plugin that takes none.
        broker_evidence: ?*const fn (ctx: *anyopaque, evidence: *const BrokerEvidence) void = null,
        /// Optional: configure the pending receive queue depth before `attach_runtime`.
        set_ingress_pending_limit: ?*const fn (ctx: *anyopaque, limit: u32) void = null,
        /// XTypes: the answer to `query`, if known. Otherwise null: the
        /// remote type is fetched from the endpoint's participant (TypeLookup,
        /// DDS-XTypes 1.3 §7.6.3.3.4) and compared, and `on_types_judged`
        /// told. Queues the work and returns: callers may hold their own
        /// locks. Null for a plugin that can't fetch types.
        type_judgement: ?*const fn (ctx: *anyopaque, query: *const TypeQuery) ?TypeJudgement = null,
    };

    // Forwarding helpers

    pub fn start(self: Discovery, local: *const ParticipantAnnouncement, callbacks: *const Callbacks) anyerror!void {
        return self.vtable.start(self.ctx, local, callbacks);
    }

    pub fn stop(self: Discovery) void {
        self.vtable.stop(self.ctx);
    }

    pub fn prepareWriter(self: Discovery, info: *const WriterAnnouncement) anyerror!void {
        return self.vtable.prepare_writer(self.ctx, info);
    }

    pub fn adoptWriter(self: Discovery, guid: Guid) void {
        if (self.vtable.adopt_writer) |f| f(self.ctx, guid);
    }

    pub fn abandonWriter(self: Discovery, guid: Guid) void {
        if (self.vtable.abandon_writer) |f| f(self.ctx, guid);
    }

    pub fn announceWriter(self: Discovery, guid: Guid) void {
        self.vtable.announce_writer(self.ctx, guid);
    }

    pub fn retractWriter(self: Discovery, guid: Guid) void {
        self.vtable.retract_writer(self.ctx, guid);
    }

    pub fn prepareReader(self: Discovery, info: *const ReaderAnnouncement) anyerror!void {
        return self.vtable.prepare_reader(self.ctx, info);
    }

    pub fn adoptReader(self: Discovery, guid: Guid) void {
        if (self.vtable.adopt_reader) |f| f(self.ctx, guid);
    }

    pub fn abandonReader(self: Discovery, guid: Guid) void {
        if (self.vtable.abandon_reader) |f| f(self.ctx, guid);
    }

    pub fn announceReader(self: Discovery, guid: Guid) void {
        self.vtable.announce_reader(self.ctx, guid);
    }

    pub fn retractReader(self: Discovery, guid: Guid) void {
        self.vtable.retract_reader(self.ctx, guid);
    }

    pub fn deinit(self: Discovery) void {
        self.vtable.deinit(self.ctx);
    }

    pub fn wlpTick(self: Discovery, now_ns: i64, info: WlpTickInfo) void {
        self.vtable.wlp_tick(self.ctx, now_ns, info);
    }

    pub fn attachRuntime(self: Discovery, rt: *Runtime) anyerror!void {
        if (self.vtable.attach_runtime) |f| try f(self.ctx, rt);
    }

    pub fn updateLocators(self: Discovery, metatraffic_unicast: []const Locator, default_unicast: []const Locator) anyerror!void {
        if (self.vtable.update_locators) |f| try f(self.ctx, metatraffic_unicast, default_unicast);
    }

    pub fn updateUserData(self: Discovery, user_data: []const u8) anyerror!void {
        if (self.vtable.update_user_data) |f| try f(self.ctx, user_data);
    }

    /// Null when the plugin announces no participant data payload.
    pub fn copyLocalSample(self: Discovery, alloc: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const f = self.vtable.copy_local_sample orelse return null;
        return f(self.ctx, alloc);
    }

    /// The caller deinits each and frees the slice. Empty for a plugin that
    /// keeps none.
    pub fn committedEndpoints(self: Discovery, alloc: std.mem.Allocator) error{OutOfMemory}![]CommittedEndpoint {
        const f = self.vtable.committed_endpoints orelse return &.{};
        return f(self.ctx, alloc);
    }

    pub fn setEndpointObserver(self: Discovery, observer: ?EndpointObserver) void {
        if (self.vtable.set_endpoint_observer) |f| f(self.ctx, observer);
    }

    /// Whether the plugin takes broker evidence.
    pub fn takesBrokerEvidence(self: Discovery) bool {
        return self.vtable.broker_evidence != null;
    }

    pub fn brokerEvidence(self: Discovery, evidence: *const BrokerEvidence) void {
        if (self.vtable.broker_evidence) |f| f(self.ctx, evidence);
    }

    pub fn setIngressPendingLimit(self: Discovery, limit: u32) void {
        if (self.vtable.set_ingress_pending_limit) |f| f(self.ctx, limit);
    }

    /// Null while the answer waits; `.unresolved` from a plugin that can't
    /// fetch types.
    pub fn typeJudgement(self: Discovery, query: *const TypeQuery) ?TypeJudgement {
        const f = self.vtable.type_judgement orelse return .unresolved;
        return f(self.ctx, query);
    }
};

/// A change to what the broker's view holds of a remote entity.
pub const BrokerEvidence = struct {
    kind: Kind,
    /// The entity's GUID, as bytes: its participant's for a participant.
    guid: [16]u8,
    change: union(enum) {
        /// The record: its version, the vendor that announced it, and its
        /// SPDP or SEDP sample, encapsulation included, valid for the call.
        upsert: struct {
            version: origin.Version,
            vendor_id: VendorId,
            payload: []const u8,
        },
        /// The origin removed it, at this version.
        remove: origin.Version,
        /// The view no longer holds it.
        withdraw,
    },

    pub const Kind = enum { participant, writer, reader };
};

/// A local endpoint's committed announcement, as a broker inventory cut
/// takes it.
pub const CommittedEndpoint = struct {
    kind: Kind,
    /// The endpoint's GUID, as bytes.
    guid: [16]u8,
    version: ?origin.Version,
    /// The SEDP sample, encapsulation included: held, released by `deinit`.
    payload: PayloadRef,

    pub const Kind = enum { writer, reader };

    pub fn deinit(self: CommittedEndpoint) void {
        self.payload.release();
    }
};

/// Told of each local endpoint change as it commits, outside discovery's
/// locks: for a broker client to follow.
pub const EndpointObserver = struct {
    ctx: *anyopaque,
    /// An announcement committed: its SEDP sample, valid for the call.
    committed: *const fn (ctx: *anyopaque, kind: CommittedEndpoint.Kind, guid: [16]u8, version: ?origin.Version, sample: []const u8) void,
    /// A committed endpoint retracted, with its removal's version.
    retracted: *const fn (ctx: *anyopaque, kind: CommittedEndpoint.Kind, guid: [16]u8, removal: ?origin.Version) void,
};

// ── Shared discovery utilities ────────────────────────────────────────────────

/// Whether `addr` is the IPv6 loopback address (`::1`).
fn isV6Loopback(addr: [16]u8) bool {
    for (addr[0..15]) |b| {
        if (b != 0) return false;
    }
    return addr[15] == 1;
}

/// Whether `loc` is an IP loopback locator (`127.0.0.0/8` or `::1`, UDP or TCP).
/// Shared-memory locators are intentionally excluded: `ShmemTransport.canReach()`
/// already enforces same-host reachability via its host token.
pub fn isIpLoopback(loc: Locator) bool {
    return switch (loc) {
        .udp_v4 => |u| u.addr[0] == 127,
        .tcp_v4 => |t| t.addr[0] == 127,
        .udp_v6 => |u| isV6Loopback(u.addr),
        .tcp_v6 => |t| isV6Loopback(t.addr),
        else => false,
    };
}

/// Whether `loc` is a unicast, non-loopback IPv4 locator (UDP or TCP).
fn isNonLoopbackV4(loc: Locator) bool {
    return switch (loc) {
        .udp_v4, .tcp_v4 => !isIpLoopback(loc) and !loc.isMulticast() and !loc.isInvalidOrReserved(),
        else => false,
    };
}

/// Whether `loc` is a unicast, non-loopback IPv6 locator (UDP or TCP).
fn isNonLoopbackV6(loc: Locator) bool {
    return switch (loc) {
        .udp_v6, .tcp_v6 => !isIpLoopback(loc) and !loc.isMulticast() and !loc.isInvalidOrReserved(),
        else => false,
    };
}

/// Extract the IPv4 address from a UDP or TCP IPv4 locator.
fn v4Addr(loc: Locator) ?[4]u8 {
    return switch (loc) {
        .udp_v4 => |u| u.addr,
        .tcp_v4 => |t| t.addr,
        else => null,
    };
}

/// Extract the IPv6 address from a UDP or TCP IPv6 locator.
fn v6Addr(loc: Locator) ?[16]u8 {
    return switch (loc) {
        .udp_v6 => |u| u.addr,
        .tcp_v6 => |t| t.addr,
        else => null,
    };
}

/// Whether IP loopback locators (`127.0.0.0/8`, `::1`) advertised by a remote
/// peer should be retained.
///
/// A peer on another host may advertise `127.0.0.1` alongside its LAN IP
/// (`UdpTransport` always appends `127.0.0.1` for same-host reliability).
/// Keeping a remote host's loopback locator causes `locator_selector` (which
/// ranks `.loopback` above `.private`/`.public`) to discard the peer's LAN IP
/// and send traffic to our own loopback interface instead.
///
/// Loopback locators are retained only when:
///   - `peer_locators` has no non-loopback IP locators (loopback-only peer),
///   - `local_locators` has no non-loopback IP locators (e.g. loopback-only
///     host or mock/test transport), or
///   - there is at least one shared address family (IPv4 and/or IPv6) with
///     non-loopback addresses on both sides, and within every shared family
///     every non-loopback IP address in `peer_locators` also appears in
///     `local_locators` (ignoring port and UDP/TCP kind). Comparing per shared
///     family preserves same-host IPv4-only vs dual-stack peers while requiring
///     all addresses in a shared family to match prevents two different hosts
///     sharing a common bridge address (e.g. Docker's `172.17.0.1`) from
///     mistaking each other for the same host.
pub fn allowsPeerLoopback(peer_locators: []const Locator, local_locators: []const Locator) bool {
    var peer_has_v4 = false;
    var peer_has_v6 = false;
    for (peer_locators) |loc| {
        if (isNonLoopbackV4(loc)) peer_has_v4 = true;
        if (isNonLoopbackV6(loc)) peer_has_v6 = true;
    }
    if (!peer_has_v4 and !peer_has_v6) return true;

    var local_has_v4 = false;
    var local_has_v6 = false;
    for (local_locators) |loc| {
        if (isNonLoopbackV4(loc)) local_has_v4 = true;
        if (isNonLoopbackV6(loc)) local_has_v6 = true;
    }
    if (!local_has_v4 and !local_has_v6) return true;

    const shared_v4 = peer_has_v4 and local_has_v4;
    const shared_v6 = peer_has_v6 and local_has_v6;
    if (!shared_v4 and !shared_v6) return false;

    if (shared_v4) {
        for (peer_locators) |peer_loc| {
            if (!isNonLoopbackV4(peer_loc)) continue;
            const peer_ip = v4Addr(peer_loc).?;
            var matched_local = false;
            for (local_locators) |local_loc| {
                if (!isNonLoopbackV4(local_loc)) continue;
                if (std.mem.eql(u8, &peer_ip, &v4Addr(local_loc).?)) {
                    matched_local = true;
                    break;
                }
            }
            if (!matched_local) return false;
        }
    }
    if (shared_v6) {
        for (peer_locators) |peer_loc| {
            if (!isNonLoopbackV6(peer_loc)) continue;
            const peer_ip = v6Addr(peer_loc).?;
            var matched_local = false;
            for (local_locators) |local_loc| {
                if (!isNonLoopbackV6(local_loc)) continue;
                if (std.mem.eql(u8, &peer_ip, &v6Addr(local_loc).?)) {
                    matched_local = true;
                    break;
                }
            }
            if (!matched_local) return false;
        }
    }
    return true;
}

/// Filter a locator slice to those reachable by tr, allocating a new slice.
/// Silently drops opaque custom locators that no transport claims, and
/// shared-memory locators: a peer on another host, or under another user,
/// announces one that no transport here can reach, as expected. Also drops
/// foreign IP loopback locators when `allowsPeerLoopback` determines the peer
/// is on a different host.
/// Logs a once-per-kind warning for known-but-unreachable kinds via warn_self,
/// which must implement warnUnsupportedLocatorOnce(self, Locator, []const u8).
pub fn filterReachableLocators(
    alloc: std.mem.Allocator,
    locators: []const Locator,
    tr: Transport,
    context: []const u8,
    warn_self: anytype,
) []Locator {
    var has_ip_loopback = false;
    for (locators) |loc| {
        if (isIpLoopback(loc)) {
            has_ip_loopback = true;
            break;
        }
    }
    var allow_loopback = true;
    if (has_ip_loopback) {
        var local_locs: std.ArrayListUnmanaged(Locator) = .empty;
        defer local_locs.deinit(alloc);
        if (tr.unicastLocators(&local_locs, alloc)) |_| {
            allow_loopback = allowsPeerLoopback(locators, local_locs.items);
        } else |_| {}
    }
    return filterReachableLocatorsWithLoopback(alloc, locators, tr, context, warn_self, allow_loopback);
}

/// Like `filterReachableLocators`, with an explicit `allow_loopback` decision
/// (for callers such as SPDP that compute same-host status once across a
/// participant's locator lists).
pub fn filterReachableLocatorsWithLoopback(
    alloc: std.mem.Allocator,
    locators: []const Locator,
    tr: Transport,
    context: []const u8,
    warn_self: anytype,
    allow_loopback: bool,
) []Locator {
    var out: std.ArrayList(Locator) = .empty;
    for (locators) |loc| {
        if (loc.isInvalidOrReserved()) continue;
        if (!allow_loopback and isIpLoopback(loc)) continue;
        if (tr.canReach(&loc)) {
            out.append(alloc, loc) catch {
                out.deinit(alloc);
                return &.{};
            };
            continue;
        }
        // Unknown custom locators are opaque extension/vendor locators.
        // If no configured transport claims them, ignore them without
        // promoting them into participant or endpoint locator lists.
        if (loc.isOpaqueCustom() or loc == .shmem) continue;
        warn_self.warnUnsupportedLocatorOnce(loc, context);
    }
    return out.toOwnedSlice(alloc) catch {
        out.deinit(alloc);
        return &.{};
    };
}

/// Like filterReachableLocators, but checks reachability via an injected
/// DataLocatorReachability capability instead of a concrete discovery
/// Transport. No unsupported-locator-kind warning is logged here — a locator
/// unreachable by the data transport but reachable by discovery is expected
/// and unremarkable (e.g. every UDP-only peer's locators, when the local data
/// transport is TCP), not a configuration problem worth flagging.
pub fn filterReachableLocatorsForData(
    alloc: std.mem.Allocator,
    locators: []const Locator,
    reach: DataLocatorReachability,
) []Locator {
    return filterReachableLocatorsForDataWithLoopback(alloc, locators, reach, true);
}

/// Like `filterReachableLocatorsForData`, optionally stripping IP loopback
/// locators when `allow_loopback` is false.
pub fn filterReachableLocatorsForDataWithLoopback(
    alloc: std.mem.Allocator,
    locators: []const Locator,
    reach: DataLocatorReachability,
    allow_loopback: bool,
) []Locator {
    var out: std.ArrayList(Locator) = .empty;
    for (locators) |loc| {
        if (loc.isInvalidOrReserved()) continue;
        if (!allow_loopback and isIpLoopback(loc)) continue;
        if (reach.reaches(&loc)) {
            out.append(alloc, loc) catch {
                out.deinit(alloc);
                return &.{};
            };
        }
    }
    return out.toOwnedSlice(alloc) catch {
        out.deinit(alloc);
        return &.{};
    };
}

test "filterReachableLocators drops unreachable shared-memory and custom locators without a warning" {
    const mock = @import("../transport/mock.zig");
    const alloc = std.testing.allocator;
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const tr = try mock.MockTransport.init(alloc, net, &.{});
    defer tr.deinit();
    const Warnings = struct {
        n: usize = 0,
        pub fn warnUnsupportedLocatorOnce(self: *@This(), _: Locator, _: []const u8) void {
            self.n += 1;
        }
    };
    var warnings: Warnings = .{};
    const udp = Locator.udp4(.{ 127, 0, 0, 1 }, 7411);
    const in = [_]Locator{
        .{ .shmem = .{ .host = 1, .key = 2, .version = 1 } },
        .{ .custom = .{ .kind = 0x7f00_0000, .port = 0, .address = @splat(0) } },
        udp,
    };
    const out = filterReachableLocators(alloc, &in, tr.transport(), "test", &warnings);
    defer alloc.free(out);
    try std.testing.expectEqualSlices(Locator, &.{udp}, out);
    try std.testing.expectEqual(@as(usize, 0), warnings.n);
}

test "allowsPeerLoopback distinguishes same-host, remote-host, and loopback-only peers" {
    const lo4 = Locator.udp4(.{ 127, 0, 0, 1 }, 53410);
    const local_lan = Locator.udp4(.{ 192, 168, 8, 181 }, 53410);
    const remote_lan = Locator.udp4(.{ 192, 168, 8, 101 }, 53410);
    const local_tcp = Locator.tcp4(.{ 192, 168, 8, 181 }, 40000);
    const remote_tcp = Locator.tcp4(.{ 192, 168, 8, 101 }, 40000);
    const lo4_tcp = Locator.tcp4(.{ 127, 0, 0, 1 }, 40000);
    var v6_lo_addr: [16]u8 = @splat(0);
    v6_lo_addr[15] = 1;
    var v6_local_addr: [16]u8 = @splat(0);
    v6_local_addr[0] = 0x2a;
    v6_local_addr[15] = 1;
    var v6_remote_addr: [16]u8 = @splat(0);
    v6_remote_addr[0] = 0x2a;
    v6_remote_addr[15] = 2;
    const lo6 = Locator.udp6(v6_lo_addr, 53410);
    const local_v6 = Locator.udp6(v6_local_addr, 53410);
    const remote_v6 = Locator.udp6(v6_remote_addr, 53410);

    // Remote IPv4 host advertising LAN + loopback -> strip loopback.
    try std.testing.expect(!allowsPeerLoopback(&.{ remote_lan, lo4 }, &.{ local_lan, lo4 }));
    // Same-host IPv4 peer advertising shared LAN + loopback -> keep loopback.
    try std.testing.expect(allowsPeerLoopback(&.{ local_lan, lo4 }, &.{ local_lan, lo4 }));
    // Loopback-only peer -> keep loopback.
    try std.testing.expect(allowsPeerLoopback(&.{lo4}, &.{ local_lan, lo4 }));
    // Local transport with no non-loopback IPs (e.g. mock or loopback-only) -> keep loopback.
    try std.testing.expect(allowsPeerLoopback(&.{ remote_lan, lo4 }, &.{}));
    try std.testing.expect(allowsPeerLoopback(&.{ remote_lan, lo4 }, &.{lo4}));
    // Cross-transport IP comparison (TCP data locator vs UDP discovery locator, IPv4 and IPv6).
    const local_tcp6 = Locator.tcp6(v6_local_addr, 40000);
    const remote_tcp6 = Locator.tcp6(v6_remote_addr, 40000);
    const lo6_tcp = Locator.tcp6(v6_lo_addr, 40000);
    try std.testing.expect(isIpLoopback(lo6_tcp));
    try std.testing.expect(allowsPeerLoopback(&.{ local_tcp, lo4_tcp }, &.{ local_lan, lo4 }));
    try std.testing.expect(allowsPeerLoopback(&.{ local_lan, lo4 }, &.{ local_tcp, lo4_tcp }));
    try std.testing.expect(!allowsPeerLoopback(&.{ remote_tcp, lo4_tcp }, &.{ local_lan, lo4 }));
    try std.testing.expect(allowsPeerLoopback(&.{ local_tcp6, lo6_tcp }, &.{ local_tcp6, lo6_tcp }));
    try std.testing.expect(!allowsPeerLoopback(&.{ remote_tcp6, lo6_tcp }, &.{ local_tcp6, lo6_tcp }));
    // IPv6 loopback and non-loopback matching / mismatching.
    try std.testing.expect(allowsPeerLoopback(&.{ local_v6, lo6 }, &.{ local_v6, lo6 }));
    try std.testing.expect(!allowsPeerLoopback(&.{ remote_v6, lo6 }, &.{ local_v6, lo6 }));
    // Remote IPv6-only peer vs IPv4-only local host -> strip loopback so we do not talk to ourselves.
    try std.testing.expect(!allowsPeerLoopback(&.{ remote_v6, lo4 }, &.{ local_lan, lo4 }));
    // Two different hosts sharing a common bridge IP (e.g. Docker 172.17.0.1) ->
    // remote host's non-shared LAN IP proves it is not this host, so strip loopback.
    const docker_bridge = Locator.udp4(.{ 172, 17, 0, 1 }, 53410);
    try std.testing.expect(!allowsPeerLoopback(
        &.{ remote_lan, docker_bridge, lo4 },
        &.{ local_lan, docker_bridge, lo4 },
    ));
    // Same host where both peers advertise the exact same LAN + bridge set -> keep loopback.
    try std.testing.expect(allowsPeerLoopback(
        &.{ local_lan, docker_bridge, lo4 },
        &.{ local_lan, docker_bridge, lo4 },
    ));
    // Same host: IPv4-only participant vs dual-stack participant -> shared IPv4 family
    // matches completely, so loopback (including TCP-on-127.0.0.1) is preserved.
    try std.testing.expect(allowsPeerLoopback(
        &.{ local_lan, local_v6, lo4 },
        &.{ local_lan, lo4 },
    ));
    try std.testing.expect(allowsPeerLoopback(
        &.{ local_lan, lo4 },
        &.{ local_lan, local_v6, lo4 },
    ));
    // Different hosts: IPv4-only local + dual-stack remote with shared bridge IP ->
    // remote IPv4 LAN address still fails the shared IPv4 check -> strip loopback.
    try std.testing.expect(!allowsPeerLoopback(
        &.{ remote_lan, docker_bridge, remote_v6, lo4 },
        &.{ local_lan, docker_bridge, lo4 },
    ));
}

/// Test-only stub transport exposing a fixed local unicast locator list.
pub const TestUnicastTransport = struct {
    local_locs: []const Locator,
    allow_v6: bool = true,

    fn send(_: *anyopaque, _: *const Locator, _: []const u8) anyerror!void {}
    fn listen(_: *anyopaque, _: *const Locator, _: transport.ReceiveHandler) anyerror!void {}
    fn unlisten(_: *anyopaque, _: *const Locator, _: transport.ReceiveHandler) void {}
    fn joinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {}
    fn leaveMulticast(_: *anyopaque, _: *const Locator) void {}
    fn canReach(ctx: *anyopaque, loc: *const Locator) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return switch (loc.*) {
            .udp_v4, .shmem => true,
            .udp_v6 => self.allow_v6,
            else => false,
        };
    }
    fn unicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try out.appendSlice(alloc, self.local_locs);
    }
    fn setLocatorChangeHandler(_: *anyopaque, _: ?transport.LocatorChangeHandler) void {}
    fn close(_: *anyopaque) void {}

    const vtable: Transport.Vtable = .{
        .capabilities = .{},
        .send = send,
        .listen = listen,
        .unlisten = unlisten,
        .join_multicast = joinMulticast,
        .leave_multicast = leaveMulticast,
        .can_reach = canReach,
        .unicast_locators = unicastLocators,
        .set_locator_change_handler = setLocatorChangeHandler,
        .close = close,
    };

    pub fn asTransport(self: *@This()) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "filterReachableLocators strips foreign loopback locators while preserving same-host loopback and shmem" {
    const Warnings = struct {
        n: usize = 0,
        pub fn warnUnsupportedLocatorOnce(self: *@This(), _: Locator, _: []const u8) void {
            self.n += 1;
        }
    };

    const alloc = std.testing.allocator;
    const local_lan = Locator.udp4(.{ 192, 168, 8, 181 }, 53410);
    const remote_lan = Locator.udp4(.{ 192, 168, 8, 101 }, 53410);
    const lo4 = Locator.udp4(.{ 127, 0, 0, 1 }, 53410);
    const shm: Locator = .{ .shmem = .{ .host = 1, .key = 2, .version = 1 } };
    var v6_remote_addr: [16]u8 = @splat(0);
    v6_remote_addr[0] = 0x2a;
    v6_remote_addr[15] = 2;
    const remote_v6 = Locator.udp6(v6_remote_addr, 53410);

    var stub: TestUnicastTransport = .{ .local_locs = &.{ local_lan, lo4 }, .allow_v6 = false };
    var warnings: Warnings = .{};

    // Remote peer: foreign 127.0.0.1 is dropped, remote LAN IP is kept.
    const remote_out = filterReachableLocators(alloc, &.{ remote_lan, lo4 }, stub.asTransport(), "test", &warnings);
    defer alloc.free(remote_out);
    try std.testing.expectEqualSlices(Locator, &.{remote_lan}, remote_out);

    // Same-host peer: both LAN IP and 127.0.0.1 (and reachable shmem) are kept.
    const same_out = filterReachableLocators(alloc, &.{ local_lan, lo4, shm }, stub.asTransport(), "test", &warnings);
    defer alloc.free(same_out);
    try std.testing.expectEqualSlices(Locator, &.{ local_lan, lo4, shm }, same_out);

    // Remote IPv6-only peer on an IPv4-only transport: raw IPv6 identifies it as
    // remote, so 127.0.0.1 is NOT mistakenly retained after IPv6 is filtered out.
    const v6_only_out = filterReachableLocators(alloc, &.{ remote_v6, lo4 }, stub.asTransport(), "test", &warnings);
    defer alloc.free(v6_only_out);
    try std.testing.expectEqual(@as(usize, 0), v6_only_out.len);

    // Data-transport helper with allow_loopback = false strips TCP loopback but keeps TCP LAN + shmem.
    const ReachAll = struct {
        fn reaches(_: *anyopaque, _: *const Locator) bool {
            return true;
        }
    };
    var dummy: u8 = 0;
    const dr: DataLocatorReachability = .{ .ctx = &dummy, .can_reach = ReachAll.reaches };
    const tcp_lan = Locator.tcp4(.{ 192, 168, 8, 101 }, 40000);
    const tcp_lo = Locator.tcp4(.{ 127, 0, 0, 1 }, 40000);
    const data_out = filterReachableLocatorsForDataWithLoopback(alloc, &.{ tcp_lan, tcp_lo, shm }, dr, false);
    defer alloc.free(data_out);
    try std.testing.expectEqualSlices(Locator, &.{ tcp_lan, shm }, data_out);
}

test "PID_TYPE_CONSISTENCY: the 1.3 defaults round-trip, and a short or unknown value is read as 1.3 says" {
    const testing = std.testing;
    const all: TypeConsistency = .{
        .ignore_sequence_bounds = false,
        .ignore_string_bounds = true,
        .ignore_member_names = true,
        .prevent_type_widening = true,
        .force_type_validation = true,
    };
    for ([_]bool{ true, false }) |le| {
        try testing.expectEqual(TypeConsistency{}, TypeConsistency.decode(&TypeConsistency.encode(.{}, le), le));
        try testing.expectEqual(all, TypeConsistency.decode(&TypeConsistency.encode(all, le), le));
    }
    try testing.expectEqualSlices(u8, &.{ 1, 0, 1, 1, 0, 0, 0, 0 }, &TypeConsistency.encode(.{}, true));
    try testing.expectEqualSlices(u8, &.{ 0, 1, 1, 1, 0, 0, 0, 0 }, &TypeConsistency.encode(.{}, false));
    // DISALLOW: its assignability options don't apply (§7.6.3.4.1), but
    // force_type_validation does (§7.6.3.4.2).
    const disallow = TypeConsistency.decode(&.{ 0, 0, 1, 1, 1, 0, 1, 0 }, true);
    try testing.expect(!disallow.allow_type_coercion);
    try testing.expect(disallow.prevent_type_widening and !disallow.ignore_sequence_bounds and !disallow.ignore_string_bounds and !disallow.ignore_member_names);
    try testing.expect(disallow.force_type_validation);
    try testing.expect(!TypeConsistency.decode(&.{ 0, 0, 1, 1, 1, 0, 0, 0 }, true).force_type_validation);
    try testing.expect(TypeConsistency.decode(&.{ 2, 0, 1, 1, 0, 0, 1, 0 }, true).force_type_validation);
    // The kind alone takes its defaults; an unknown kind, or none, is DISALLOW.
    try testing.expectEqual(TypeConsistency{}, TypeConsistency.decode(&.{ 1, 0 }, true));
    try testing.expect(!TypeConsistency.decode(&.{ 2, 0, 1, 1, 0, 0, 0, 0 }, true).allow_type_coercion);
    try testing.expect(!TypeConsistency.decode(&.{1}, true).allow_type_coercion);
    // Absent: 1.3's default with TypeInformation, else DISALLOW.
    try testing.expectEqual(TypeConsistency{}, TypeConsistency.ofAbsent(true));
    try testing.expect(!TypeConsistency.ofAbsent(false).allow_type_coercion);
}
