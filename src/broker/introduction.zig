//! Broker service introduction: the vendor SPDP parameters that announce and
//! request the broker service, the correlation hashes that bind introduction
//! and registration bytes, and version and feature selection
//! (docs/design/broker/wire.md "SPDP service revision" and "Version and
//! feature selection"). Draft revision 3 is provisional.
//!
//! The hashes correlate bytes. They do not authenticate anyone: the configured
//! binding and path validation supply authority.

const std = @import("std");
const zidl_cdr = @import("zidl_cdr");
const wire = @import("wire.zig");
const schema = wire.schema;

// ── Correlation hashes ───────────────────────────────────────────────────

pub const Digest = [32]u8;

/// H(label, blobs...): SHA-256 of `label` plus one NUL, then each blob as a
/// u64 little-endian length followed by its exact bytes.
pub fn hash(label: []const u8, blobs: []const []const u8) Digest {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(label);
    h.update(&.{0});
    for (blobs) |blob| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, blob.len, .little);
        h.update(&length);
        h.update(blob);
    }
    return h.finalResult();
}

/// A client's original encapsulated SPDP payload.
pub fn clientSampleDigest(payload: []const u8) Digest {
    return hash("zzdds-broker/client-spdp/v1", &.{payload});
}

/// A broker service participant's original encapsulated SPDP payload.
pub fn serverSampleDigest(payload: []const u8) Digest {
    return hash("zzdds-broker/server-spdp/v1", &.{payload});
}

/// The service path: the client's SPDP payload, the inline QoS list's
/// representation identifier (from its byte order), and the request
/// parameter's exact value bytes, padding included. PATH_CHALLENGE carries
/// this as `request_digest`.
pub fn servicePathDigest(client_payload: []const u8, request: Parameter) Digest {
    const representation: [2]u8 = switch (request.endian) {
        .big => .{ 0x00, 0x02 },
        .little => .{ 0x00, 0x03 },
    };
    return hash("zzdds-broker/service-path/v1", &.{ client_payload, &representation, request.value });
}

/// ACCEPT.transcript_binding: the introduction ID and the exact REGISTER
/// Frame body.
pub fn registrationBinding(introduction_id: *const schema.Id128, register_body: []const u8) Digest {
    return hash("zzdds-broker/register/v1", &.{ introduction_id, register_body });
}

/// ADMISSION_REJECT.request_digest over the rejected Frame body. Its framing
/// differs from `hash`: the operation is a u16 before the body's length.
pub fn rejectedRequestDigest(operation: wire.Operation, body: []const u8) Digest {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("zzdds-broker/rejected-request/v1\x00");
    var prefix: [10]u8 = undefined;
    std.mem.writeInt(u16, prefix[0..2], @backingInt(operation), .little);
    std.mem.writeInt(u64, prefix[2..10], body.len, .little);
    h.update(&prefix);
    h.update(body);
    return h.finalResult();
}

// ── Vendor SPDP parameters ───────────────────────────────────────────────

const pid_sentinel: u16 = 0x0001;

pub const ParameterError = error{ InvalidParameterList, DuplicateParameter };

/// A parameter's value, borrowed from the ParameterList it was found in.
pub const Parameter = struct {
    list: []const u8,
    /// Exact value bytes, including the padding its length counts.
    value: []const u8,
    endian: std.builtin.Endian,

    /// Decodes the value as a descriptor-version-1 service type: plain CDR in
    /// the list's byte order, aligned from the value's first byte. Only the
    /// padding to the next four bytes may follow it. Another descriptor
    /// version is refused before decoding, since its layout may differ.
    pub fn decode(self: Parameter, comptime T: type, out: *T) !void {
        if (self.value.len < 2) return error.EndOfStream;
        if (std.mem.readInt(u16, self.value[0..2], self.endian) != descriptor_version)
            return error.UnsupportedDescriptorVersion;
        const start = @intFromPtr(self.value.ptr) -% @intFromPtr(self.list.ptr);
        if (start < 4 or start > self.list.len or self.value.len > self.list.len - start)
            return error.InvalidParameterList;
        var reader: zidl_cdr.CdrReader = .{
            .data = self.list[start - 4 .. start + self.value.len],
            .pos = 4,
            .byte_order = if (self.endian == .little) .little else .big,
            .xcdr_version = .xcdr1,
            .is_pl_cdr = false,
        };
        try T.deserializeInto(out, &reader, std.mem.Allocator.failing);
        if (reader.data.len - reader.pos >= 4) return error.TrailingBytes;
    }
};

/// Finds `pid` in a ParameterList (no encapsulation) in `endian` order. The
/// list must be well formed through its sentinel; what follows the sentinel
/// is the caller's. PIDs match whole, must-understand bit included.
pub fn findParameter(list: []const u8, endian: std.builtin.Endian, pid: u16) ParameterError!?Parameter {
    var at: usize = 0;
    var found: ?Parameter = null;
    while (true) {
        if (list.len - at < 4) return error.InvalidParameterList;
        const id = std.mem.readInt(u16, list[at..][0..2], endian);
        const len = std.mem.readInt(u16, list[at + 2 ..][0..2], endian);
        at += 4;
        if (id == pid_sentinel) return found;
        if (len % 4 != 0 or len > list.len - at) return error.InvalidParameterList;
        if (id == pid) {
            if (found != null) return error.DuplicateParameter;
            found = .{ .list = list, .value = list[at..][0..len], .endian = endian };
        }
        at += len;
    }
}

/// Finds `pid` in an encapsulated PL_CDR SPDP payload.
pub fn findPayloadParameter(payload: []const u8, pid: u16) ParameterError!?Parameter {
    if (payload.len < 4 or payload[0] != 0) return error.InvalidParameterList;
    const endian: std.builtin.Endian = switch (payload[1]) {
        0x02 => .big,
        0x03 => .little,
        else => return error.InvalidParameterList,
    };
    return findParameter(payload[4..], endian, pid);
}

/// Writes `pid` with `value` (a descriptor-version-1 service type) as one
/// parameter into `out` in `endian` order: header, plain CDR value, then zero
/// padding to four bytes. Returns the bytes written; a full `out` is
/// `error.NoSpaceLeft`.
pub fn writeParameter(out: []u8, endian: std.builtin.Endian, pid: u16, value: anytype) ![]u8 {
    if (out.len < 4) return error.NoSpaceLeft;
    var w = zidl_cdr.RuntimeWriter.initFixed(out[4..], .xcdr1, if (endian == .little) .little else .big);
    @TypeOf(value).serialize(&w, value) catch |e| return if (e == error.Overflow) error.NoSpaceLeft else e;
    const n = w.len;
    const padded = std.mem.alignForward(usize, n, 4);
    if (padded > std.math.maxInt(u16) or padded > out.len - 4) return error.NoSpaceLeft;
    @memset(out[4 + n .. 4 + padded], 0);
    std.mem.writeInt(u16, out[0..2], pid, endian);
    std.mem.writeInt(u16, out[2..4], @intCast(padded), endian);
    return out[0 .. 4 + padded];
}

// ── Service values ───────────────────────────────────────────────────────

pub const descriptor_version: u16 = 1;
pub const pid_capabilities = schema.PID_ZZDDS_SERVICE_CAPABILITIES;
pub const pid_request = schema.PID_ZZDDS_SERVICE_REQUEST;
pub const pid_offer = schema.PID_ZZDDS_SERVICE_OFFER;
pub const broker_discovery = schema.SERVICE_BROKER_DISCOVERY;
const known_roles: u16 = schema.ROLE_CLIENT | schema.ROLE_SERVER;

/// The predefined bootstrap introduction endpoints' entity IDs.
pub const introduction_writer: schema.EntityIdBytes = entityId(schema.BROKER_WRITER_KIND);
pub const introduction_reader: schema.EntityIdBytes = entityId(schema.BROKER_READER_KIND);

fn entityId(kind: u8) schema.EntityIdBytes {
    const key = schema.BOOTSTRAP_ENTITY_KEY;
    return .{ @truncate(key >> 16), @truncate(key >> 8), @truncate(key), kind };
}

/// Local established endpoints take entity keys in CONTROL/STATE pairs
/// from a 24-bit space that excludes the bootstrap key.
pub const first_entity_key: u32 = 1;
pub const max_entity_key: u32 = (1 << 24) - 1;

/// Takes the next pair of entity keys from `next.*`, skipping the bootstrap
/// key; null once the space is spent.
pub fn allocateEntityKeys(next: *u32) ?u32 {
    var key = next.*;
    if (key <= schema.BOOTSTRAP_ENTITY_KEY and schema.BOOTSTRAP_ENTITY_KEY - key <= 1) key = schema.BOOTSTRAP_ENTITY_KEY + 1;
    if (key == 0 or key >= max_entity_key) return null;
    next.* = key + 2;
    return key;
}

/// The entity key of an endpoint GUID.
pub fn entityKey(guid: *const [16]u8) u32 {
    return std.mem.readInt(u24, guid[12..15], .big);
}

pub const ValueError = error{InvalidServiceValue};

/// Checks a decoded capabilities parameter: known role bits only, one
/// descriptor per service kind, well-formed version ranges, unique encodings,
/// strictly ascending feature IDs, and introduction endpoints of the vendor
/// writer and reader kinds.
pub fn validateCapabilities(caps: *const schema.ServiceCapabilities) ValueError!void {
    const services = caps.services.slice();
    for (services, 0..) |*s, i| {
        if (s.roles == 0 or s.roles & ~known_roles != 0) return error.InvalidServiceValue;
        for (services[0..i]) |*earlier| if (earlier.service_kind == s.service_kind) return error.InvalidServiceValue;
        try validateVersionRanges(s.versions.slice());
        const encodings = s.encodings.slice();
        for (encodings, 0..) |e, j| if (std.mem.findScalar(u16, encodings[0..j], e) != null) return error.InvalidServiceValue;
        try validateFeatureIds(s.supported_features.slice());
        if (s.introduction_writer[3] != schema.BROKER_WRITER_KIND or s.introduction_reader[3] != schema.BROKER_READER_KIND)
            return error.InvalidServiceValue;
    }
}

/// The descriptor for `service_kind`, if offered.
pub fn findService(caps: *const schema.ServiceCapabilities, service_kind: u16) ?*const schema.ServiceDescriptor {
    for (caps.services.slice()) |*s| if (s.service_kind == service_kind) return s;
    return null;
}

/// A directed request needs a nonzero attempt and nonce.
pub fn validateRequest(request: *const schema.ServiceRequestContext) ValueError!void {
    if (isZero(&request.admission_attempt) or isZero(&request.client_nonce)) return error.InvalidServiceValue;
}

/// An offer needs a nonzero introduction ID and broker epoch. Whether it
/// answers this client's attempt is `offerAnswers`.
pub fn validateOffer(offer: *const schema.ServiceOfferContext) ValueError!void {
    try validateRequest(&.{ .admission_attempt = offer.admission_attempt, .client_nonce = offer.client_nonce });
    if (isZero(&offer.introduction_id) or isZero(&offer.broker_epoch)) return error.InvalidServiceValue;
}

/// Whether `offer` answers `request` and binds the samples this client
/// retained for it (protocol.md "Canonical introduction binding").
pub fn offerAnswers(
    offer: *const schema.ServiceOfferContext,
    request: *const schema.ServiceRequestContext,
    client_digest: *const Digest,
    server_digest: *const Digest,
) bool {
    return offer.service_kind == request.service_kind and
        std.mem.eql(u8, &offer.admission_attempt, &request.admission_attempt) and
        std.mem.eql(u8, &offer.client_nonce, &request.client_nonce) and
        std.mem.eql(u8, &offer.client_sample_digest, client_digest) and
        std.mem.eql(u8, &offer.server_sample_digest, server_digest);
}

fn isZero(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return false;
    return true;
}

// ── Version and feature selection ────────────────────────────────────────

/// Each range has minimum ≤ maximum and overlaps no other range of its
/// major; gaps between ranges of one major are allowed.
pub fn validateVersionRanges(ranges: []const schema.VersionRange) ValueError!void {
    for (ranges, 0..) |r, i| {
        if (r.minimum_minor > r.maximum_minor) return error.InvalidServiceValue;
        for (ranges[0..i]) |e| {
            if (e.major_version == r.major_version and e.minimum_minor <= r.maximum_minor and r.minimum_minor <= e.maximum_minor) return error.InvalidServiceValue;
        }
    }
}

/// Feature IDs ascend strictly.
pub fn validateFeatureIds(ids: []const u32) ValueError!void {
    if (ids.len > 1) for (ids[0 .. ids.len - 1], ids[1..]) |a, b| if (a >= b) return error.InvalidServiceValue;
}

pub const Version = struct { major: u16, minor: u16 };

/// The highest major both sides support, then the highest minor both
/// support within it. Both lists must have passed `validateVersionRanges`.
pub fn selectVersion(local: []const schema.VersionRange, remote: []const schema.VersionRange) ?Version {
    var best: ?Version = null;
    for (local) |l| for (remote) |r| {
        if (l.major_version != r.major_version) continue;
        const low = @max(l.minimum_minor, r.minimum_minor);
        const high = @min(l.maximum_minor, r.maximum_minor);
        if (low > high) continue;
        if (best == null or l.major_version > best.?.major or (l.major_version == best.?.major and high > best.?.minor))
            best = .{ .major = l.major_version, .minor = high };
    };
    return best;
}

pub const feature_topic_candidates: u32 = schema.FEATURE_TOPIC_CANDIDATES;
pub const feature_downstream_resume: u32 = schema.FEATURE_DOWNSTREAM_RESUME;
pub const feature_topic_partition_candidates: u32 = schema.FEATURE_TOPIC_PARTITION_CANDIDATES;

/// The features this build can select, ascending. OPAQUE_PEER (3),
/// TYPE_LOOKUP_ROUTE (4) and SECURITY_ROUTE (5) are reserved and never
/// selected in v1.
pub const implemented_features = [_]u32{ feature_topic_candidates, feature_downstream_resume, feature_topic_partition_candidates };

pub const SelectionError = error{ RequiredFeatureUnavailable, InvalidServiceValue };

/// Selects `required` plus whatever of `wanted` the peer `offered` and this
/// build implements, ascending, into `out`. A required feature the peer did
/// not offer, or one this build lacks, fails rather than being dropped.
/// TOPIC_PARTITION_CANDIDATES needs TOPIC_CANDIDATES: wanted without it, it
/// is dropped; required without it, selection fails.
pub fn selectFeatures(out: *schema.FeatureIds, offered: []const u32, required: []const u32, wanted: []const u32) SelectionError!void {
    try validateFeatureIds(offered);
    for (required) |f| {
        if (!contains(&implemented_features, f) or !contains(offered, f)) return error.RequiredFeatureUnavailable;
    }
    var pick: [implemented_features.len]bool = undefined;
    for (implemented_features, &pick) |f, *p| {
        p.* = (contains(required, f) or contains(wanted, f)) and contains(offered, f);
    }
    const base = std.mem.findScalar(u32, &implemented_features, feature_topic_candidates).?;
    const partition = std.mem.findScalar(u32, &implemented_features, feature_topic_partition_candidates).?;
    if (pick[partition] and !pick[base]) {
        if (contains(required, feature_topic_partition_candidates)) return error.RequiredFeatureUnavailable;
        pick[partition] = false;
    }
    out.clearRetainingCapacity();
    for (implemented_features, pick) |f, p| if (p) out.appendAssumeCapacity(f);
}

fn contains(ids: []const u32, id: u32) bool {
    return std.mem.findScalar(u32, ids, id) != null;
}

/// Checks a peer's selection: ascending, implemented here, offered by this
/// side, containing everything this side requires, and with its
/// dependencies satisfied.
pub fn checkSelection(selected: []const u32, offered: []const u32, required: []const u32) SelectionError!void {
    try validateFeatureIds(selected);
    for (selected) |f| {
        if (!contains(&implemented_features, f) or !contains(offered, f)) return error.InvalidServiceValue;
    }
    for (required) |f| if (!contains(selected, f)) return error.RequiredFeatureUnavailable;
    if (contains(selected, feature_topic_partition_candidates) and !contains(selected, feature_topic_candidates))
        return error.InvalidServiceValue;
}

/// The features a view mode needs selected.
pub fn viewModeFeatures(view_mode: u16) []const u32 {
    return switch (view_mode) {
        schema.VIEW_TOPIC_CANDIDATES => &.{feature_topic_candidates},
        schema.VIEW_TOPIC_PARTITION_CANDIDATES => &.{ feature_topic_candidates, feature_topic_partition_candidates },
        else => &.{},
    };
}

// ── Participants ─────────────────────────────────────────────────────────

pub const Transport = enum {
    /// Plain UDP: path validation (PATH_CHALLENGE/RESPONSE) precedes the offer.
    udp,
    /// TCP: the connection is the return path, so the offer follows directly.
    tcp,
};

const pid_participant_guid: u16 = 0x0050;
const pid_domain_id: u16 = 0x000f;
const pid_domain_tag: u16 = 0x4014;

/// RTPS's PID_PARTICIPANT_LEASE_DURATION.
const pid_participant_lease_duration: u16 = 0x0002;
/// The participant lease RTPS assumes when SPDP carries none.
pub const default_participant_lease_ns: u64 = 100 * std.time.ns_per_s;

/// What admission needs from a canonical SPDP payload.
pub const Participant = struct {
    guid: [16]u8,
    capabilities: schema.ServiceCapabilities,
    service_index: usize,
    /// From the origin-version parameter, when the sample has one.
    incarnation_id: ?schema.Id128,
    /// The participant lease the sample advertises, to the nearest
    /// nanosecond; null for an infinite one. Absent, it is RTPS's default.
    lease_ns: ?u64 = default_participant_lease_ns,

    /// The broker discovery descriptor.
    pub fn service(self: *const Participant) *const schema.ServiceDescriptor {
        return &self.capabilities.services.slice()[self.service_index];
    }
};

/// An SPDP payload names exactly `domain_id` and `domain_tag` (an absent
/// tag is ""), as protocol.md "Domain scope checks at record boundaries"
/// requires of a broker client's.
pub fn checkScope(payload: []const u8, domain_id: u32, domain_tag: []const u8) error{Invalid}!void {
    const domain = (findPayloadParameter(payload, pid_domain_id) catch return error.Invalid) orelse return error.Invalid;
    if (domain.value.len != 4 or std.mem.readInt(u32, domain.value[0..4], domain.endian) != domain_id) return error.Invalid;
    const tag: []const u8 = if (findPayloadParameter(payload, pid_domain_tag) catch return error.Invalid) |t| blk: {
        if (t.value.len < 4) return error.Invalid;
        const n = std.mem.readInt(u32, t.value[0..4], t.endian);
        if (n == 0 or n > t.value.len - 4 or t.value[4 + n - 1] != 0) return error.Invalid;
        break :blk t.value[4..][0 .. n - 1];
    } else "";
    if (!std.mem.eql(u8, tag, domain_tag)) return error.Invalid;
}

/// Parses a canonical SPDP payload for broker admission: its GUID, its scope
/// (which must be `domain_id` and `domain_tag`; an absent tag is ""), and a
/// broker discovery descriptor with `role`. A malformed or other-scope
/// sample is `Invalid`; one without the service or role, or with another
/// descriptor version, is `Incompatible`.
pub fn parseParticipant(payload: []const u8, domain_id: u32, domain_tag: []const u8, role: u16) error{ Invalid, Incompatible }!Participant {
    const guid = (findPayloadParameter(payload, pid_participant_guid) catch return error.Invalid) orelse return error.Invalid;
    if (guid.value.len != 16) return error.Invalid;
    try checkScope(payload, domain_id, domain_tag);

    var out: Participant = .{ .guid = guid.value[0..16].*, .capabilities = .{}, .service_index = 0, .incarnation_id = null };
    // OriginVersion: the incarnation, then the revision aligned to eight.
    if (findPayloadParameter(payload, schema.PID_ZZDDS_ORIGIN_VERSION) catch return error.Invalid) |v| {
        if (v.value.len < 24) return error.Invalid;
        out.incarnation_id = v.value[0..16].*;
    }
    if (findPayloadParameter(payload, pid_participant_lease_duration) catch return error.Invalid) |lease| {
        if (lease.value.len < 8) return error.Invalid;
        out.lease_ns = leaseNs(std.mem.readInt(i32, lease.value[0..4], lease.endian), std.mem.readInt(u32, lease.value[4..8], lease.endian));
    }
    const caps = (findPayloadParameter(payload, pid_capabilities) catch return error.Invalid) orelse return error.Incompatible;
    caps.decode(schema.ServiceCapabilities, &out.capabilities) catch |e| return switch (e) {
        error.UnsupportedDescriptorVersion => error.Incompatible,
        else => error.Invalid,
    };
    validateCapabilities(&out.capabilities) catch return error.Invalid;
    const descriptor = findService(&out.capabilities, broker_discovery) orelse return error.Incompatible;
    if (descriptor.roles & role == 0) return error.Incompatible;
    out.service_index = (@intFromPtr(descriptor) - @intFromPtr(out.capabilities.services.slice().ptr)) / @sizeOf(schema.ServiceDescriptor);
    return out;
}

/// An RTPS Duration_t (seconds, 2^-32 fractions) in nanoseconds, rounded
/// to nearest, as `RtpsDuration.toDuration` does, which also undoes a
/// truncating encoder; null for DURATION_INFINITE, zero for a negative one.
/// The broker's wire code keeps to its own decoding rather than the DCPS
/// time types.
fn leaseNs(seconds: i32, fraction: u32) ?u64 {
    if (seconds == std.math.maxInt(i32) and fraction == std.math.maxInt(u32)) return null;
    if (seconds < 0) return 0;
    const frac_ns = (@as(u64, fraction) * std.time.ns_per_s + (1 << 31)) >> 32;
    return @as(u64, @intCast(seconds)) * std.time.ns_per_s + frac_ns;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(20000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// Independent vectors from docs/design/probes/broker_golden (service_*.hex,
// register_*.hex), generated by its Python scripts.
const Golden = struct {
    capabilities: []const u8,
    client_spdp: []const u8,
    server_spdp: []const u8,
    request_inline: []const u8,
    offer_inline: []const u8,
    client_digest: Digest,
    server_digest: Digest,
    path_digest: Digest,
};

const golden_le: Golden = .{
    .capabilities = &hex("01000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a000144"),
    .client_spdp = &hex("0003000050001000000102030405060708090a0b0c0d0e0f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000"),
    .server_spdp = &hex("0003000050001000101112131415161718191a1b1c1d1e1f0f0004000700000014400c000500000070726f64000000000480340001000000010000000100030001000000010000000000000001000000010000000200000007000000090000007a0001437a00014401000000"),
    .request_inline = &hex("0580240001000100010101010101010101010101010101010202020202020202020202020202020201000000"),
    .offer_inline = &hex("0680840001000100010101010101010101010101010101010202020202020202020202020202020203030303030303030303030303030303040404040404040404040404040404047a0023fcd96536ff47cd0445133f4e025203ccd8865f9069c4f823fd79da01c02597129986bf2a92a917eee5b52f298daac0c64953473ebe9f6403d8de8db5d801000000"),
    .client_digest = hex("7a0023fcd96536ff47cd0445133f4e025203ccd8865f9069c4f823fd79da01c0"),
    .server_digest = hex("2597129986bf2a92a917eee5b52f298daac0c64953473ebe9f6403d8de8db5d8"),
    .path_digest = hex("aea41d28ae380fdb060a4749b1291128ad03aebad3c61683e8fda6ff32bd0ca8"),
};

const golden_be: Golden = .{
    .capabilities = &hex("00010000000000010001000300000001000100000000000000000001000100000000000200000007000000097a0001437a000144"),
    .client_spdp = &hex("0002000000500010000102030405060708090a0b0c0d0e0f000f0004000000074014000c0000000570726f64000000008004003400010000000000010001000300000001000100000000000000000001000100000000000200000007000000097a0001437a00014400010000"),
    .server_spdp = &hex("0002000000500010101112131415161718191a1b1c1d1e1f000f0004000000074014000c0000000570726f64000000008004003400010000000000010001000300000001000100000000000000000001000100000000000200000007000000097a0001437a00014400010000"),
    .request_inline = &hex("8005002400010001010101010101010101010101010101010202020202020202020202020202020200010000"),
    .offer_inline = &hex("800600840001000101010101010101010101010101010101020202020202020202020202020202020303030303030303030303030303030304040404040404040404040404040404eb2a8df977a8fd14a595a50b8d605c3c2a746327ad39a6ef1b437bd4579fdc096bc366c78920d828e351584b946f7b468f4a416afd76c077810b1453a69c15ae00010000"),
    .client_digest = hex("eb2a8df977a8fd14a595a50b8d605c3c2a746327ad39a6ef1b437bd4579fdc09"),
    .server_digest = hex("6bc366c78920d828e351584b946f7b468f4a416afd76c077810b1453a69c15ae"),
    .path_digest = hex("92b8266e43129ca38378c39bdf568851b2c7a01609e7f2b60fd71064c12d53b8"),
};

test "service parameters decode, validate and re-encode byte for byte in both orders" {
    inline for (.{ golden_le, golden_be }, [_]std.builtin.Endian{ .little, .big }) |g, endian| {
        const caps_param = (try findPayloadParameter(g.client_spdp, pid_capabilities)).?;
        try testing.expectEqual(endian, caps_param.endian);
        try testing.expectEqualSlices(u8, g.capabilities, caps_param.value);
        var caps: schema.ServiceCapabilities = .{};
        try caps_param.decode(schema.ServiceCapabilities, &caps);
        try validateCapabilities(&caps);
        const broker = findService(&caps, broker_discovery).?;
        try testing.expectEqual(schema.ROLE_CLIENT | schema.ROLE_SERVER, broker.roles);
        try testing.expectEqualSlices(u8, &introduction_writer, &broker.introduction_writer);
        try testing.expectEqualSlices(u8, &introduction_reader, &broker.introduction_reader);
        try testing.expectEqual(null, findService(&caps, 2));

        var request: schema.ServiceRequestContext = .{};
        const request_param = (try findParameter(g.request_inline, endian, pid_request)).?;
        try request_param.decode(schema.ServiceRequestContext, &request);
        try validateRequest(&request);
        var offer: schema.ServiceOfferContext = .{};
        try (try findParameter(g.offer_inline, endian, pid_offer)).?.decode(schema.ServiceOfferContext, &offer);
        try validateOffer(&offer);
        try testing.expect(offerAnswers(&offer, &request, &g.client_digest, &g.server_digest));

        var buf: [256]u8 = undefined;
        const inlines = .{ .{ g.request_inline, request, pid_request }, .{ g.offer_inline, offer, pid_offer } };
        inline for (inlines) |case| {
            const written = try writeParameter(&buf, endian, case[2], case[1]);
            try testing.expectEqualSlices(u8, case[0][0 .. case[0].len - 4], written);
        }
        const caps_written = try writeParameter(&buf, endian, pid_capabilities, caps);
        try testing.expectEqualSlices(u8, g.capabilities, caps_written[4..]);
        try testing.expectError(error.NoSpaceLeft, writeParameter(buf[0..40], endian, pid_offer, offer));
    }
}

test "introduction and registration hashes match independent vectors" {
    inline for (.{ golden_le, golden_be }, [_]std.builtin.Endian{ .little, .big }) |g, endian| {
        try testing.expectEqualSlices(u8, &g.client_digest, &clientSampleDigest(g.client_spdp));
        try testing.expectEqualSlices(u8, &g.server_digest, &serverSampleDigest(g.server_spdp));
        const request = (try findParameter(g.request_inline, endian, pid_request)).?;
        try testing.expectEqualSlices(u8, &g.path_digest, &servicePathDigest(g.client_spdp, request));
        // The representation identifier is part of the hash.
        var flipped = request;
        flipped.endian = if (endian == .little) .big else .little;
        try testing.expect(!std.mem.eql(u8, &g.path_digest, &servicePathDigest(g.client_spdp, flipped)));
    }
    const register_body = hex("4c010000010000c01000000003030303030303030303030303030303020000c01000000001010101010101010101010101010101030000c01000000002020202020202020202020202020202040000c010000000060000007265616c6d00000007000000050000c0100000000707070707070707070707070707070706000090010000000700009001000000080000900000000009000090010000000a000090010000000b0000c004000000000000000c0000c0300000000010000000080000000001000000000000000100000000002000000004000000002000000000000020000000002000000d0000b000e40b54020000000e000090010000000f0000c04c00000048000000020000000100080808080808080808080808080808080909090909090909090909090909090902000a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b");
    const introduction_id: schema.Id128 = @splat(3);
    try testing.expectEqualSlices(u8, &hex("d52e04a0257601da5706a532a938f203a9fbf025dc89d3956b588c0a8d3b1f6c"), &registrationBinding(&introduction_id, &register_body));
    try testing.expectEqualSlices(u8, &hex("7d8d9a6b0aef92200d0ae6316132ce41a69b70450dd6a7235d485099e5268441"), &rejectedRequestDigest(.register, &register_body));
    try testing.expect(!std.mem.eql(u8, &rejectedRequestDigest(.register, &register_body), &rejectedRequestDigest(.accept, &register_body)));
}

test "a ParameterList must be well formed through its sentinel" {
    const g = golden_le;
    // Absent parameter.
    try testing.expectEqual(null, try findParameter(g.request_inline, .little, pid_offer));
    // No sentinel.
    try testing.expectError(error.InvalidParameterList, findParameter(g.request_inline[0 .. g.request_inline.len - 4], .little, pid_request));
    // A length past the list, and one not a multiple of four.
    var bad = g.request_inline[0..g.request_inline.len].*;
    bad[2] = 0x28;
    try testing.expectError(error.InvalidParameterList, findParameter(&bad, .little, pid_request));
    // A two-byte value that would otherwise end neatly at the sentinel.
    try testing.expectError(error.InvalidParameterList, findParameter(&hex("05800200aabb01000000"), .little, pid_request));
    // The same PID twice.
    const twice = g.request_inline[0 .. g.request_inline.len - 4].* ++ g.request_inline[0..g.request_inline.len].*;
    try testing.expectError(error.DuplicateParameter, findParameter(&twice, .little, pid_request));
    // The must-understand bit makes a different PID.
    var mu = g.request_inline[0..g.request_inline.len].*;
    mu[1] |= 0x40;
    try testing.expectEqual(null, try findParameter(&mu, .little, pid_request));
    // Payload encapsulation must be PL_CDR.
    var cdr = g.client_spdp[0..g.client_spdp.len].*;
    cdr[1] = 0x01;
    try testing.expectError(error.InvalidParameterList, findPayloadParameter(&cdr, pid_capabilities));
    try testing.expectError(error.InvalidParameterList, findPayloadParameter(g.client_spdp[0..3], pid_capabilities));
}

test "a service value must fill its parameter and use descriptor version 1" {
    const g = golden_le;
    var request: schema.ServiceRequestContext = .{};
    // Four more bytes than the value needs are not padding.
    const long = hex("05802800") ++ g.request_inline[4 .. g.request_inline.len - 4].* ++ hex("00000000") ++ hex("01000000");
    try testing.expectError(error.TrailingBytes, (try findParameter(&long, .little, pid_request)).?.decode(schema.ServiceRequestContext, &request));
    // A short value.
    const short = hex("05802000") ++ g.request_inline[4..36].* ++ hex("01000000");
    try testing.expectError(error.EndOfStream, (try findParameter(&short, .little, pid_request)).?.decode(schema.ServiceRequestContext, &request));
    // Version 2 is refused before its layout is assumed.
    var v2 = g.request_inline[0..g.request_inline.len].*;
    v2[4] = 2;
    try testing.expectError(error.UnsupportedDescriptorVersion, (try findParameter(&v2, .little, pid_request)).?.decode(schema.ServiceRequestContext, &request));
    // A value slice that is not inside its list.
    const stray: Parameter = .{ .list = g.request_inline, .value = g.offer_inline[4..], .endian = .little };
    try testing.expectError(error.InvalidParameterList, stray.decode(schema.ServiceRequestContext, &request));
}

test "service values are checked semantically" {
    var caps: schema.ServiceCapabilities = .{};
    try (try findPayloadParameter(golden_le.client_spdp, pid_capabilities)).?.decode(schema.ServiceCapabilities, &caps);
    try validateCapabilities(&caps);
    const Edit = *const fn (*schema.ServiceCapabilities) void;
    const edits = [_]Edit{
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.sliceMut()[0].roles = 4;
            }
        }.f,
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.sliceMut()[0].roles = 0;
            }
        }.f,
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.appendAssumeCapacity(c.services.slice()[0]);
            }
        }.f,
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.sliceMut()[0].versions.sliceMut()[0].minimum_minor = 1;
            }
        }.f,
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.sliceMut()[0].encodings.appendAssumeCapacity(1);
            }
        }.f,
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.sliceMut()[0].supported_features.appendAssumeCapacity(9);
            }
        }.f,
        struct {
            fn f(c: *schema.ServiceCapabilities) void {
                c.services.sliceMut()[0].introduction_writer[3] = schema.BROKER_READER_KIND;
            }
        }.f,
    };
    for (edits) |edit| {
        var copy = caps;
        edit(&copy);
        try testing.expectError(error.InvalidServiceValue, validateCapabilities(&copy));
    }

    var request: schema.ServiceRequestContext = .{ .admission_attempt = @splat(1), .client_nonce = @splat(2) };
    try validateRequest(&request);
    request.client_nonce = @splat(0);
    try testing.expectError(error.InvalidServiceValue, validateRequest(&request));
    request.client_nonce = @splat(2);

    var offer: schema.ServiceOfferContext = .{ .admission_attempt = @splat(1), .client_nonce = @splat(2), .introduction_id = @splat(3), .broker_epoch = @splat(4) };
    try validateOffer(&offer);
    const digests = [2]Digest{ @splat(5), @splat(6) };
    offer.client_sample_digest = digests[0];
    offer.server_sample_digest = digests[1];
    try testing.expect(offerAnswers(&offer, &request, &digests[0], &digests[1]));
    try testing.expect(!offerAnswers(&offer, &request, &digests[1], &digests[1]));
    offer.admission_attempt[0] = 9;
    try testing.expect(!offerAnswers(&offer, &request, &digests[0], &digests[1]));
    offer.introduction_id = @splat(0);
    try testing.expectError(error.InvalidServiceValue, validateOffer(&offer));
}

test "entity keys are allocated in pairs around the bootstrap key" {
    const b = schema.BOOTSTRAP_ENTITY_KEY;
    var next: u32 = first_entity_key;
    try testing.expectEqual(@as(?u32, 1), allocateEntityKeys(&next));
    try testing.expectEqual(@as(u32, 3), next);
    for ([_]u32{ b - 1, b }) |start| {
        next = start;
        try testing.expectEqual(@as(?u32, b + 1), allocateEntityKeys(&next));
        try testing.expectEqual(b + 3, next);
    }
    next = b - 2;
    try testing.expectEqual(@as(?u32, b - 2), allocateEntityKeys(&next));
    next = max_entity_key - 1;
    try testing.expectEqual(@as(?u32, max_entity_key - 1), allocateEntityKeys(&next));
    try testing.expectEqual(@as(?u32, null), allocateEntityKeys(&next));
    var guid: [16]u8 = @splat(0);
    guid[12..16].* = introduction_writer;
    try testing.expectEqual(b, entityKey(&guid));
}

test "version selection takes the highest common major, then minor" {
    const R = schema.VersionRange;
    const local = [_]R{ .{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 3 }, .{ .major_version = 2, .minimum_minor = 0, .maximum_minor = 0 } };
    try testing.expectEqual(Version{ .major = 2, .minor = 0 }, selectVersion(&local, &.{ .{ .major_version = 2, .minimum_minor = 0, .maximum_minor = 5 }, .{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 9 } }).?);
    try testing.expectEqual(Version{ .major = 1, .minor = 2 }, selectVersion(&local, &.{ .{ .major_version = 1, .minimum_minor = 1, .maximum_minor = 2 }, .{ .major_version = 2, .minimum_minor = 1, .maximum_minor = 4 } }).?);
    try testing.expectEqual(null, selectVersion(&local, &.{.{ .major_version = 3, .minimum_minor = 0, .maximum_minor = 0 }}));
    try testing.expectEqual(null, selectVersion(&local, &.{.{ .major_version = 1, .minimum_minor = 4, .maximum_minor = 6 }}));
    try validateVersionRanges(&local);
    try testing.expectError(error.InvalidServiceValue, validateVersionRanges(&.{ local[0], local[0] }));
}

test "version ranges may leave gaps within a major" {
    const R = schema.VersionRange;
    const gapped = [_]R{ .{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 1 }, .{ .major_version = 1, .minimum_minor = 3, .maximum_minor = 4 } };
    try validateVersionRanges(&gapped);
    try testing.expectError(error.InvalidServiceValue, validateVersionRanges(&.{ gapped[1], .{ .major_version = 1, .minimum_minor = 4, .maximum_minor = 6 } }));
    try testing.expectError(error.InvalidServiceValue, validateVersionRanges(&.{ gapped[1], .{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 3 } }));
    try testing.expectError(error.InvalidServiceValue, validateVersionRanges(&.{.{ .major_version = 1, .minimum_minor = 2, .maximum_minor = 1 }}));
    const wide = [_]R{.{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 9 }};
    try testing.expectEqual(Version{ .major = 1, .minor = 4 }, selectVersion(&gapped, &wide).?);
    try testing.expectEqual(Version{ .major = 1, .minor = 4 }, selectVersion(&wide, &gapped).?);
    try testing.expectEqual(Version{ .major = 1, .minor = 1 }, selectVersion(&gapped, &.{.{ .major_version = 1, .minimum_minor = 0, .maximum_minor = 2 }}).?);
    try testing.expectEqual(null, selectVersion(&gapped, &.{.{ .major_version = 1, .minimum_minor = 2, .maximum_minor = 2 }}));
}

test "feature selection keeps requirements, offers and dependencies" {
    var out: schema.FeatureIds = .{};
    // Wanted features the peer offers and this build implements; reserved and
    // unknown ones are never selected.
    try selectFeatures(&out, &.{ 1, 2, 3, 4, 5, 6, 7 }, &.{}, &.{ 1, 2, 3, 4, 5, 6, 7 });
    try testing.expectEqualSlices(u32, &.{ 1, 2, 6 }, out.slice());
    try checkSelection(out.slice(), &.{ 1, 2, 3, 6 }, &.{1});
    // An optional feature the peer lacks is dropped; a required one fails.
    try selectFeatures(&out, &.{1}, &.{1}, &.{2});
    try testing.expectEqualSlices(u32, &.{1}, out.slice());
    try testing.expectError(error.RequiredFeatureUnavailable, selectFeatures(&out, &.{2}, &.{1}, &.{}));
    try testing.expectError(error.RequiredFeatureUnavailable, selectFeatures(&out, &.{ 1, 3 }, &.{3}, &.{}));
    // 6 needs 1: dropped when only wanted, fatal when required.
    try selectFeatures(&out, &.{ 2, 6 }, &.{}, &.{ 2, 6 });
    try testing.expectEqualSlices(u32, &.{2}, out.slice());
    try testing.expectError(error.RequiredFeatureUnavailable, selectFeatures(&out, &.{6}, &.{6}, &.{}));
    try testing.expectError(error.InvalidServiceValue, selectFeatures(&out, &.{ 2, 1 }, &.{}, &.{}));

    // A peer's selection.
    try testing.expectError(error.InvalidServiceValue, checkSelection(&.{ 2, 1 }, &.{ 1, 2 }, &.{}));
    try testing.expectError(error.InvalidServiceValue, checkSelection(&.{3}, &.{3}, &.{}));
    try testing.expectError(error.InvalidServiceValue, checkSelection(&.{2}, &.{1}, &.{}));
    try testing.expectError(error.RequiredFeatureUnavailable, checkSelection(&.{2}, &.{ 1, 2 }, &.{1}));
    try testing.expectError(error.InvalidServiceValue, checkSelection(&.{6}, &.{ 1, 6 }, &.{}));
}

test "a participant's advertised lease is read in its byte order, rounded to nearest, infinite as null" {
    // The golden samples advertise none: RTPS's default.
    for ([_]*const Golden{ &golden_le, &golden_be }) |g| {
        const p = try parseParticipant(g.client_spdp, 7, "prod", schema.ROLE_CLIENT);
        try testing.expectEqual(@as(?u64, default_participant_lease_ns), p.lease_ns);
    }
    const Case = struct { le: []const u8, be: []const u8, want: ?u64 };
    const cases = [_]Case{
        // 12.7 s as RTPS encodes it: 0xb3333333 fractions, which truncate to
        // a nanosecond short.
        .{ .le = &hex("020008000c000000333333b3"), .be = &hex("000200080000000cb3333333"), .want = 12_700_000_000 },
        // A fraction that rounds up carries into the seconds.
        .{ .le = &hex("0200080005000000ffffffff"), .be = &hex("0002000800000005ffffffff"), .want = 6_000_000_000 },
        .{ .le = &hex("02000800ffffff7fffffffff"), .be = &hex("000200087fffffffffffffff"), .want = null },
        .{ .le = &hex("02000800ffffffff00000000"), .be = &hex("00020008ffffffff00000000"), .want = 0 },
    };
    for (cases) |c| {
        for ([_]struct { g: *const Golden, param: []const u8 }{ .{ .g = &golden_le, .param = c.le }, .{ .g = &golden_be, .param = c.be } }) |v| {
            var sample: [512]u8 = undefined;
            @memcpy(sample[0..4], v.g.client_spdp[0..4]);
            @memcpy(sample[4..][0..v.param.len], v.param);
            const rest = v.g.client_spdp[4..];
            @memcpy(sample[4 + v.param.len ..][0..rest.len], rest);
            const p = try parseParticipant(sample[0 .. v.g.client_spdp.len + v.param.len], 7, "prod", schema.ROLE_CLIENT);
            try testing.expectEqual(c.want, p.lease_ns);
        }
    }
    // Too short for a Duration_t.
    var short: [512]u8 = undefined;
    @memcpy(short[0..4], golden_le.client_spdp[0..4]);
    @memcpy(short[4..12], &hex("020004000c000000"));
    @memcpy(short[12..][0 .. golden_le.client_spdp.len - 4], golden_le.client_spdp[4..]);
    try testing.expectError(error.Invalid, parseParticipant(short[0 .. golden_le.client_spdp.len + 8], 7, "prod", schema.ROLE_CLIENT));
}
