//! SEDP — Simple Endpoint Discovery Protocol (RTPS 2.5 §8.5.4).
//!
//! SedpEndpoints manages four StatefulWriter/StatefulReader pairs:
//!   publications writer / subscriptions reader → announcer side
//!   publications reader / subscriptions writer → detector side
//!
//! When SPDP discovers a new remote participant, SedpEndpoints.onParticipantDiscovered
//! is called.  It wires up proxies based on the remote's BuiltinEndpointSet and sends
//! our own endpoint announcements.
//!
//! When the SEDP readers receive DiscoveredWriterData or DiscoveredReaderData, QoS
//! matching is performed via dcps/qos_match.zig, and the appropriate discovery callback
//! fires (on_writer_discovered / on_reader_discovered).
//!
//! PL-CDR encode/decode goes through the zidl-generated codec in
//! `idl/rtps_discovery.idl` (imported as `Disc`); QoS is mapped to/from the
//! wire structs by `qos_adapter.zig`.

const std = @import("std");
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const iface = @import("interface.zig");
const origin = @import("origin.zig");
const adapter = @import("qos_adapter.zig");
const wire_codec = @import("wire_codec.zig");
const tr_iface = @import("../transport/interface.zig");
const guid_mod = @import("../rtps/guid.zig");
const pid_mod = @import("../rtps/pid.zig");
const qm_mod = @import("../dcps/qos_match.zig");
const zidl_cdr = @import("zidl_cdr");
const Disc = @import("zzdds_disc_generated");
const writer_sm_mod = @import("../rtps/writer_sm.zig");
const reader_sm_mod = @import("../rtps/reader_sm.zig");
const builtin_endpoint_mod = @import("builtin_endpoint.zig");
const msg_mod = @import("../rtps/message/root.zig");
const parser_mod = @import("../rtps/message/parser.zig");
const history_mod = @import("../rtps/history.zig");
const mutex_mod = @import("../util/mutex.zig");
const time_mod = @import("../util/time.zig");
const build_opts = @import("build_options");
const header_mod = @import("../rtps/message/header.zig");
const bootstrap_rtps = @import("../broker/bootstrap_rtps.zig");
const runtime_mod = @import("../runtime/core.zig");
const QueuedReceive = @import("../transport/queued_receive.zig").QueuedReceive;
const IngressBudget = @import("../transport/ingress_budget.zig").IngressBudget;

const Transport = tr_iface.Transport;
const Locator = tr_iface.Locator;
const LocatorKind = tr_iface.LocatorKind;
const LocatorWire = tr_iface.LocatorWire;
const ReceiveHandler = tr_iface.ReceiveHandler;
const Guid = guid_mod.Guid;
const GuidPrefix = guid_mod.GuidPrefix;
const EntityIds = guid_mod.EntityIds;
const StatefulWriter = writer_sm_mod.StatefulWriter;
const PayloadRef = history_mod.PayloadRef;
const StatefulReader = reader_sm_mod.StatefulReader;
const CacheChange = history_mod.CacheChange;
const ChangeKind = history_mod.ChangeKind;
const RtpsTimestamp = time_mod.RtpsTimestamp;
const Mutex = mutex_mod.Mutex;
const DrainQueue = @import("../util/drain_queue.zig").DrainQueue;
const Callbacks = iface.Callbacks;
const ParticipantAnnouncement = iface.ParticipantAnnouncement;
const ParticipantData = iface.ParticipantData;
const WriterAnnouncement = iface.WriterAnnouncement;
const ReaderAnnouncement = iface.ReaderAnnouncement;
const WriterData = iface.WriterData;
const ReaderData = iface.ReaderData;
const TypeConsistency = iface.TypeConsistency;
const PidTable = pid_mod.PidTable;
const BuiltinEndpointSet = pid_mod.BuiltinEndpointSet;
const BuiltinPair = builtin_endpoint_mod.BuiltinPair;

const PLCDR_LE_ENCAP: [4]u8 = .{ 0x00, 0x03, 0x00, 0x00 };

// ── PL-CDR I/O helpers (decode side; encode goes through the generated codec) ─

fn readU16LE(b: []const u8, le: bool) u16 {
    return std.mem.readInt(u16, b[0..2], if (le) .little else .big);
}
fn readU32LE(b: []const u8, le: bool) u32 {
    return std.mem.readInt(u32, b[0..4], if (le) .little else .big);
}

// GUID <-> wire bytes, PL_CDR framing, and Locator_t sequence conversion are
// shared with spdp.zig — see wire_codec.zig.
const guidBytes = wire_codec.guidBytes;
const guidFromBytes = wire_codec.guidFromBytes;
const emitPlCdr = wire_codec.emitPlCdr;

// ── DiscoveredWriterData encoding ─────────────────────────────────────────────

pub fn encodeWriterData(alloc: std.mem.Allocator, ann: *const WriterAnnouncement) ![]u8 {
    var out = adapter.writerDiscoveredData(ann.qos, ann.presentation);
    out.writerGuid = guidBytes(ann.guid);
    if (ann.group_guid) |gg| out.groupGuid = guidBytes(gg);
    out.topicName = ann.topic_name;
    out.typeName = ann.type_name;
    adapter.setGroupData(&out, ann.group_data);
    adapter.setTopicData(&out, ann.topic_data);

    // PID_PARTITION: NUL-terminate the names for the generated seq<string>.
    var part_ptrs: std.ArrayList([*:0]const u8) = .empty;
    defer {
        for (part_ptrs.items) |p| alloc.free(std.mem.span(p));
        part_ptrs.deinit(alloc);
    }
    if (ann.partition_names.len > 0) {
        for (ann.partition_names) |name| {
            const z = try alloc.dupeSentinel(u8, name, 0);
            part_ptrs.append(alloc, z.ptr) catch |e| {
                alloc.free(z);
                return e;
            };
        }
        out.partition = .{
            ._maximum = @intCast(part_ptrs.items.len),
            ._length = @intCast(part_ptrs.items.len),
            ._buffer = part_ptrs.items.ptr,
            ._release = false,
        };
    }

    // PID_TYPE_INFORMATION: opaque XTypes blob, injected via unknown_params
    // (no declared member — see idl/rtps_discovery.idl). Only when XTypes is
    // built in, which also serves the TypeObjects it names (type_lookup.zig),
    // and the type registered its metadata.
    var uparams: [2]zidl_cdr.RawParam = undefined;
    var un: usize = 0;
    if (build_opts.xtypes and ann.type_info_cdr.len > 0) {
        uparams[un] = .{ .pid = 0x0075, .bytes = @constCast(ann.type_info_cdr) };
        un += 1;
    }
    var version: [origin.value_len]u8 = undefined;
    if (ann.origin) |v| {
        version = v.value(.little);
        uparams[un] = .{ .pid = origin.pid, .bytes = &version };
        un += 1;
    }
    out.unknown_params = uparams[0..un];

    return emitPlCdr(Disc.DiscoveredWriterData, alloc, out);
}

// ── DiscoveredReaderData encoding ─────────────────────────────────────────────

pub fn encodeReaderData(alloc: std.mem.Allocator, ann: *const ReaderAnnouncement) ![]u8 {
    var out = adapter.readerDiscoveredData(ann.qos, ann.presentation);
    out.readerGuid = guidBytes(ann.guid);
    out.topicName = ann.topic_name;
    out.typeName = ann.type_name;
    adapter.setGroupData(&out, ann.group_data);
    adapter.setTopicData(&out, ann.topic_data);
    // Readers have historically never advertised PID_DESTINATION_ORDER; the
    // adapter fills it for local QoS matching only. Keep it off the wire.
    out.destinationOrder = null;

    var part_ptrs: std.ArrayList([*:0]const u8) = .empty;
    defer {
        for (part_ptrs.items) |p| alloc.free(std.mem.span(p));
        part_ptrs.deinit(alloc);
    }
    if (ann.partition_names.len > 0) {
        for (ann.partition_names) |name| {
            const z = try alloc.dupeSentinel(u8, name, 0);
            part_ptrs.append(alloc, z.ptr) catch |e| {
                alloc.free(z);
                return e;
            };
        }
        out.partition = .{
            ._maximum = @intCast(part_ptrs.items.len),
            ._length = @intCast(part_ptrs.items.len),
            ._buffer = part_ptrs.items.ptr,
            ._release = false,
        };
    }

    // PID_TYPE_INFORMATION, as for writers. With XTypes, the reader checks
    // types when matching by its TYPE_CONSISTENCY (PID_TYPE_CONSISTENCY).
    var uparams: [3]zidl_cdr.RawParam = undefined;
    var un: usize = 0;
    if (build_opts.xtypes and ann.type_info_cdr.len > 0) {
        uparams[un] = .{ .pid = 0x0075, .bytes = @constCast(ann.type_info_cdr) };
        un += 1;
    }
    var consistency: [8]u8 = undefined;
    if (build_opts.xtypes) {
        consistency = TypeConsistency.encode(TypeConsistency.ofReaderQos(&ann.qos), true);
        uparams[un] = .{ .pid = TypeConsistency.pid, .bytes = &consistency };
        un += 1;
    }
    var version: [origin.value_len]u8 = undefined;
    if (ann.origin) |v| {
        version = v.value(.little);
        uparams[un] = .{ .pid = origin.pid, .bytes = &version };
        un += 1;
    }
    if (un > 0) out.unknown_params = uparams[0..un];
    return emitPlCdr(Disc.DiscoveredReaderData, alloc, out);
}

// ── Decode ──────────────────────────────────────────────────────────────────

/// Decoded remote endpoint: owns the generated wire struct — whose
/// `unknown_params` retains every unrecognised PID verbatim — plus the
/// transport-typed per-endpoint locator slices converted from its
/// `unicastLocatorList` / `multicastLocatorList` members (rare; zzdds never
/// emits per-endpoint locators, but a remote peer may).
fn DecodedEndpoint(comptime T: type) type {
    return struct {
        const Self2 = @This();
        data: T, // owned via T.deinit
        unicast: []Locator, // owned
        multicast: []Locator, // owned
        /// Byte order of the payload's encapsulation header. Retained-unknown
        /// parameter values (`data.unknown_params[*].bytes`) are stored verbatim,
        /// so any hand-parse of one (e.g. the legacy PID_PARTITION) must read it
        /// with this endianness rather than assuming LE.
        little_endian: bool,
        alloc: std.mem.Allocator,

        fn deinit(self: *Self2) void {
            self.data.deinit(self.alloc);
            self.alloc.free(self.unicast);
            self.alloc.free(self.multicast);
        }
    };
}

const wireLocatorsOwned = wire_codec.wireLocatorsOwned;

/// Whether `payload` is an endpoint announcement SEDP would deliver, its
/// locators aside: it decodes, and names its topic and type. `zzdds` as for
/// `decodeEndpointT`.
pub fn isAnnouncement(alloc: std.mem.Allocator, payload: []const u8, is_writer: bool, zzdds: bool) bool {
    if (is_writer) {
        var ep = decodeEndpointT(Disc.DiscoveredWriterData, alloc, payload, zzdds) catch return false;
        defer ep.deinit();
        return ep.data.topicName.len != 0 and ep.data.typeName.len != 0;
    }
    var ep = decodeEndpointT(Disc.DiscoveredReaderData, alloc, payload, zzdds) catch return false;
    defer ep.deinit();
    return ep.data.topicName.len != 0 and ep.data.typeName.len != 0;
}

/// `zzdds`: the announcing participant is zzdds, so its locators' vendor-
/// specific kinds are zzdds's transports.
fn decodeEndpointT(comptime T: type, alloc: std.mem.Allocator, payload: []const u8, zzdds: bool) !DecodedEndpoint(T) {
    if (payload.len < 4) return error.TooShort;
    var r = try zidl_cdr.CdrReader.init(payload);
    var data: T = .{};
    errdefer data.deinit(alloc);
    // `.lenient`: skip/retain unknowns, tolerate a truncated tail, round a
    // misaligned length — matches the old hand parser's leniency. The native
    // path never uses `.strict` (reserved for a broker's ingress validation).
    try T.deserializeFromPlCdr(&data, &r, alloc, .lenient);
    const uc = try wireLocatorsOwned(alloc, data.unicastLocatorList, zzdds);
    errdefer alloc.free(uc);
    const mc = try wireLocatorsOwned(alloc, data.multicastLocatorList, zzdds);
    return .{
        .data = data,
        .unicast = uc,
        .multicast = mc,
        .little_endian = r.byte_order == .little,
        .alloc = alloc,
    };
}

/// PARTITION names for a decoded endpoint, never truncated: the legacy
/// PID_PARTITION (`0x0035`) sequence when the peer sent that, otherwise the
/// declared `partition` member. The returned slice array is heap-owned by
/// `alloc` (caller frees); the name bytes stay borrowed from the decoded struct
/// / its RawParams and are valid while it lives. `&.{}` when no partition data
/// is present (and never heap-allocated in that case).
fn partitionNamesOwned(
    alloc: std.mem.Allocator,
    unknown: []const zidl_cdr.RawParam,
    declared: anytype,
    little_endian: bool,
) error{OutOfMemory}![]const []const u8 {
    // The generated switch keys on `@id` 0x0029, so a peer that sends partition
    // as the legacy PID lands it in `unknown_params`. It wins when present, even
    // if it decodes to zero names (matches the old `orelse` precedence).
    for (unknown) |rp| {
        if (rp.pid == PidTable.PARTITION_LEGACY)
            return legacyPartitionSeq(alloc, rp.bytes, little_endian);
    }
    const s = declared orelse return &.{};
    const b = s._buffer orelse return &.{};
    const n: usize = s._length;
    if (n == 0) return &.{};
    const out = try alloc.alloc([]const u8, n);
    for (0..n) |i| out[i] = std.mem.span(b[i]);
    return out;
}

/// Parse a retained legacy-PID_PARTITION value as a CDR `sequence<string>` with
/// the payload's byte order (`le`). Retained param bytes are stored verbatim, so
/// a big-endian peer's sequence count and string lengths are big-endian too.
fn legacyPartitionSeq(
    alloc: std.mem.Allocator,
    v: []const u8,
    le: bool,
) error{OutOfMemory}![]const []const u8 {
    if (v.len < 4) return &.{};
    const count = readU32LE(v, le);
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    // Hint capacity by what the buffer can actually hold (>= 4 bytes of length
    // prefix per element) so a bogus count can't drive a huge up-front alloc.
    try list.ensureTotalCapacity(alloc, @min(@as(usize, count), (v.len -| 4) / 4));
    var off: usize = 4;
    var i: usize = 0;
    while (i < count and off + 4 <= v.len) : (i += 1) {
        const slen = readU32LE(v[off..], le);
        off += 4;
        if (slen == 0 or off + slen > v.len) break;
        try list.append(alloc, v[off .. off + slen - 1]); // strip NUL
        off = (off + slen + 3) & ~@as(usize, 3);
    }
    return list.toOwnedSlice(alloc);
}

/// The PID_TYPE_INFORMATION (0x0075) blob out of `unknown_params`, borrowed.
fn typeInfoBlob(unknown: []const zidl_cdr.RawParam) []const u8 {
    for (unknown) |rp| {
        if (rp.pid == 0x0075) return rp.bytes;
    }
    return &.{};
}

/// The PID_TYPE_CONSISTENCY (0x0074) value out of `unknown_params`; null when
/// absent, or without XTypes.
fn typeConsistencyOf(unknown: []const zidl_cdr.RawParam, little_endian: bool) ?TypeConsistency {
    if (!build_opts.xtypes) return null;
    for (unknown) |rp| {
        if (rp.pid == TypeConsistency.pid) return TypeConsistency.decode(rp.bytes, little_endian);
    }
    return null;
}

// ── SedpEndpoints ─────────────────────────────────────────────────────────────

/// Cached default locators for a known remote participant.
/// Used as a fallback when SEDP endpoint data omits explicit locators.
const ParticipantLocators = struct {
    unicast: []Locator, // owned
    multicast: []Locator, // owned
    /// Same locators, filtered for reachability by the local participant's
    /// data transport instead of discovery. Equal in practice to unicast/
    /// multicast above when no data_reachable override is configured (the
    /// common case) — see onParticipantDiscovered.
    unicast_for_data: []Locator, // owned
    multicast_for_data: []Locator, // owned
    /// Announced by zzdds: its endpoints' origin versions are read.
    zzdds: bool = false,
    alloc: std.mem.Allocator,

    fn deinit(self: *ParticipantLocators) void {
        self.alloc.free(self.unicast);
        self.alloc.free(self.multicast);
        self.alloc.free(self.unicast_for_data);
        self.alloc.free(self.multicast_for_data);
    }
};

/// An endpoint's encoded disposal, and the inline QoS it is sent with: its
/// origin version, if it has one, held in the payload's buffer past the
/// payload (RTPS 2.5 §9.6.3: a key-only built-in disposal's payload holds
/// only the endpoint GUID).
const Disposal = struct {
    payload: PayloadRef,
    inline_qos: []const u8 = &.{},
    /// The removal's origin version.
    version: ?origin.Version = null,

    fn encode(alloc: std.mem.Allocator, guid: Guid, version: ?origin.Version) !Disposal {
        const bytes = try encodeEndpointDisposalPayload(alloc, guid);
        const v = version orelse return .{ .payload = try PayloadRef.owned(alloc, bytes) };
        const len = bytes.len;
        const buf = alloc.realloc(bytes, len + origin.param_len) catch |err| {
            alloc.free(bytes);
            return err;
        };
        buf[len..][0..origin.param_len].* = v.encode(.little);
        const payload = PayloadRef.adopt(alloc, buf, .@"1", len) catch |err| {
            alloc.free(buf);
            return err;
        };
        return .{ .payload = payload, .inline_qos = buf[len..], .version = v };
    }
};

pub const Observer = iface.EndpointObserver;

/// The local endpoints one built-in writer announces, each with what its
/// announcement and its disposal need made ahead, so neither can fail for
/// lack of local resources
/// (docs/design/concurrency/architecture.md#local-endpoint-publication-announcement-and-disposal):
/// the encoded announcement, the encoded disposal, and a slot in the
/// writer's history, where the disposal later replaces the announcement.
const Announcements = struct {
    mu: Mutex = .{},
    kind: CommittedEndpoint.Kind,
    /// Guarded by `mu`.
    observer: ?Observer = null,
    /// Taken under `mu`, and held past it while the observer is told, so it
    /// hears the changes in the order they committed.
    observer_mu: Mutex = .{},
    /// Guarded by `mu`. Null until `start` makes it: slots are then
    /// reserved for what was prepared before.
    writer: ?*StatefulWriter = null,
    /// Guarded by `mu`. Keyed by the endpoint's key hash.
    endpoints: std.AutoHashMapUnmanaged([16]u8, Prepared) = .empty,

    const Prepared = struct {
        /// To write on the next announce, until written.
        payload: ?PayloadRef,
        /// The origin version of what the next announce writes.
        version: ?origin.Version = null,
        /// Prepared to replace `payload` and `disposal`, until adopted or
        /// abandoned.
        staged: ?PayloadRef = null,
        staged_version: ?origin.Version = null,
        staged_disposal: ?Disposal = null,
        disposal: Disposal,
        /// What the last announce committed, held for a broker inventory,
        /// until retracted.
        committed: ?Committed = null,
        /// A slot is reserved in `writer`'s history.
        slot: bool,
        announced: bool = false,
    };

    fn deinit(self: *Announcements, alloc: std.mem.Allocator) void {
        var it = self.endpoints.valueIterator();
        while (it.next()) |p| {
            if (p.committed) |c| c.payload.release();
            if (p.payload) |pl| pl.release();
            if (p.staged) |st| st.release();
            if (p.staged_disposal) |sd| sd.payload.release();
            p.disposal.payload.release();
        }
        self.endpoints.deinit(alloc);
        self.mu.deinit();
        self.observer_mu.deinit();
    }

    /// Reserves a slot for each endpoint prepared without one.
    fn attachWriter(self: *Announcements, w: *StatefulWriter) !void {
        self.mu.lock();
        defer self.mu.unlock();
        var n: usize = 0;
        var it = self.endpoints.valueIterator();
        while (it.next()) |p| n += @intFromBool(!p.slot);
        try w.reserveChanges(n);
        it = self.endpoints.valueIterator();
        while (it.next()) |p| p.slot = true;
        self.writer = w;
    }

    /// Lets go of the writer, which stops: nothing more is written to it,
    /// and the next one attached reserves the slots again. An endpoint it
    /// announced is announced afresh there.
    fn detachWriter(self: *Announcements) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.writer = null;
        var it = self.endpoints.valueIterator();
        while (it.next()) |p| {
            p.slot = false;
            p.announced = false;
        }
    }

    /// Takes `payload`, of origin version `version`, and `disposal` on
    /// success; frees nothing on failure. For an endpoint prepared already,
    /// they are staged to replace what it has, until `adopt` or `abandon`:
    /// its disposal carries the version that follows its announcement's.
    fn prepare(self: *Announcements, alloc: std.mem.Allocator, kh: [16]u8, payload: PayloadRef, version: ?origin.Version, disposal: Disposal) !void {
        self.mu.lock();
        defer self.mu.unlock();
        const gop = try self.endpoints.getOrPut(alloc, kh);
        if (gop.found_existing) {
            const p = gop.value_ptr;
            if (p.staged) |old| old.release();
            if (p.staged_disposal) |old| old.payload.release();
            p.staged = payload;
            p.staged_version = version;
            p.staged_disposal = disposal;
            return;
        }
        if (self.writer) |w| w.reserveChanges(1) catch |err| {
            self.endpoints.removeByPtr(gop.key_ptr);
            return err;
        };
        gop.value_ptr.* = .{ .payload = payload, .version = version, .disposal = disposal, .slot = self.writer != null };
    }

    /// The staged replacement becomes what the next announce writes.
    fn adopt(self: *Announcements, kh: [16]u8) void {
        self.mu.lock();
        defer self.mu.unlock();
        const p = self.endpoints.getPtr(kh) orelse return;
        const staged = p.staged orelse return;
        if (p.payload) |old| old.release();
        p.payload = staged;
        p.version = p.staged_version;
        p.staged = null;
        p.disposal.payload.release();
        p.disposal = p.staged_disposal.?;
        p.staged_disposal = null;
    }

    fn abandon(self: *Announcements, kh: [16]u8) void {
        self.mu.lock();
        defer self.mu.unlock();
        const p = self.endpoints.getPtr(kh) orelse return;
        if (p.staged) |st| st.release();
        if (p.staged_disposal) |sd| sd.payload.release();
        p.staged = null;
        p.staged_disposal = null;
    }

    fn announce(self: *Announcements, kh: [16]u8) void {
        var payload: PayloadRef = undefined;
        var first = false;
        var writer: ?*StatefulWriter = null;
        var observer: ?Observer = null;
        var version: ?origin.Version = null;
        {
            self.mu.lock();
            defer self.mu.unlock();
            const p = self.endpoints.getPtr(kh) orelse return;
            payload = p.payload orelse return;
            p.payload = null;
            // Committed now, whether or not discovery has started.
            if (p.committed) |c| c.payload.release();
            p.committed = .{ .payload = payload.retain(), .version = p.version };
            first = !p.announced;
            p.announced = true;
            writer = self.writer;
            observer = self.observer;
            version = p.version;
            if (observer != null) self.observer_mu.lock();
        }
        if (observer) |o| {
            defer self.observer_mu.unlock();
            o.committed(o.ctx, self.kind, kh, version, payload.bytes);
        }
        // Not started: nothing is written, nor disposed later.
        if (writer) |w| {
            _ = w.writeReserved(.alive, RtpsTimestamp.now(), kh, kh, payload, first, &.{});
        } else payload.release();
    }

    fn retract(self: *Announcements, kh: [16]u8) void {
        var writer: ?*StatefulWriter = null;
        var observer: ?Observer = null;
        const kv = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            writer = self.writer;
            const removed = self.endpoints.fetchRemove(kh) orelse return;
            // Only what was committed is withdrawn.
            if (removed.value.committed != null) observer = self.observer;
            if (observer != null) self.observer_mu.lock();
            break :blk removed;
        };
        const p = kv.value;
        if (observer) |o| {
            defer self.observer_mu.unlock();
            o.retracted(o.ctx, self.kind, kh, p.disposal.version);
        }
        if (p.committed) |c| c.payload.release();
        if (p.payload) |pl| pl.release();
        if (p.staged) |st| st.release();
        if (p.staged_disposal) |sd| sd.payload.release();
        const w = writer orelse return p.disposal.payload.release();
        if (p.announced) {
            // Replaces the announcement in its slot.
            _ = w.writeReserved(.not_alive_disposed, RtpsTimestamp.now(), kh, kh, p.disposal.payload, false, p.disposal.inline_qos);
        } else {
            if (p.slot) w.releaseChanges(1);
            p.disposal.payload.release();
        }
    }

    /// Appends what each endpoint last committed to `out`, the payloads
    /// held for the caller.
    fn appendCommitted(self: *Announcements, alloc: std.mem.Allocator, out: *std.ArrayList(CommittedEndpoint), kind: CommittedEndpoint.Kind) error{OutOfMemory}!void {
        self.mu.lock();
        defer self.mu.unlock();
        try out.ensureUnusedCapacity(alloc, self.endpoints.count());
        var it = self.endpoints.iterator();
        while (it.next()) |e| if (e.value_ptr.committed) |c| out.appendAssumeCapacity(.{
            .kind = kind,
            .guid = e.key_ptr.*,
            .version = c.version,
            .payload = c.payload.retain(),
        });
    }
};

/// What an announce committed: the sample written, and its origin version.
const Committed = struct {
    payload: PayloadRef,
    version: ?origin.Version,
};

pub const CommittedEndpoint = iface.CommittedEndpoint;

/// What the publications and subscriptions writers announce. It can outlive
/// the writers (`SedpEndpoints.useAnnouncements`): endpoints are prepared
/// before discovery starts, and a plugin that restarts makes new writers.
pub const LocalAnnouncements = struct {
    publications: Announcements = .{ .kind = .writer },
    subscriptions: Announcements = .{ .kind = .reader },

    /// Tells `observer` of every local endpoint change committed from now
    /// on; null to stop.
    pub fn setObserver(self: *LocalAnnouncements, observer: ?Observer) void {
        inline for (.{ &self.publications, &self.subscriptions }) |set| {
            set.mu.lock();
            defer set.mu.unlock();
            set.observer = observer;
        }
    }

    pub fn deinit(self: *LocalAnnouncements, alloc: std.mem.Allocator) void {
        self.publications.deinit(alloc);
        self.subscriptions.deinit(alloc);
    }

    fn detachWriters(self: *LocalAnnouncements) void {
        self.publications.detachWriter();
        self.subscriptions.detachWriter();
    }

    pub fn prepareWriter(self: *LocalAnnouncements, alloc: std.mem.Allocator, ann: *const WriterAnnouncement) !void {
        const payload = try PayloadRef.owned(alloc, try encodeWriterData(alloc, ann));
        errdefer payload.release();
        const disposal = try Disposal.encode(alloc, ann.guid, ann.removal_origin);
        errdefer disposal.payload.release();
        try self.publications.prepare(alloc, guidToKeyHash(ann.guid), payload, ann.origin, disposal);
    }

    pub fn adoptWriter(self: *LocalAnnouncements, guid: Guid) void {
        self.publications.adopt(guidToKeyHash(guid));
    }

    pub fn abandonWriter(self: *LocalAnnouncements, guid: Guid) void {
        self.publications.abandon(guidToKeyHash(guid));
    }

    pub fn announceWriter(self: *LocalAnnouncements, guid: Guid) void {
        self.publications.announce(guidToKeyHash(guid));
    }

    pub fn retractWriter(self: *LocalAnnouncements, guid: Guid) void {
        self.publications.retract(guidToKeyHash(guid));
    }

    pub fn prepareReader(self: *LocalAnnouncements, alloc: std.mem.Allocator, ann: *const ReaderAnnouncement) !void {
        const payload = try PayloadRef.owned(alloc, try encodeReaderData(alloc, ann));
        errdefer payload.release();
        const disposal = try Disposal.encode(alloc, ann.guid, ann.removal_origin);
        errdefer disposal.payload.release();
        try self.subscriptions.prepare(alloc, guidToKeyHash(ann.guid), payload, ann.origin, disposal);
    }

    pub fn adoptReader(self: *LocalAnnouncements, guid: Guid) void {
        self.subscriptions.adopt(guidToKeyHash(guid));
    }

    pub fn abandonReader(self: *LocalAnnouncements, guid: Guid) void {
        self.subscriptions.abandon(guidToKeyHash(guid));
    }

    pub fn announceReader(self: *LocalAnnouncements, guid: Guid) void {
        self.subscriptions.announce(guidToKeyHash(guid));
    }

    pub fn retractReader(self: *LocalAnnouncements, guid: Guid) void {
        self.subscriptions.retract(guidToKeyHash(guid));
    }

    /// Every local endpoint's last committed announcement, writers then
    /// readers, for a broker inventory cut. The caller deinits each and
    /// frees the slice.
    pub fn committed(self: *LocalAnnouncements, alloc: std.mem.Allocator) error{OutOfMemory}![]CommittedEndpoint {
        var out: std.ArrayList(CommittedEndpoint) = .empty;
        errdefer {
            for (out.items) |c| c.deinit();
            out.deinit(alloc);
        }
        try self.publications.appendCommitted(alloc, &out, .writer);
        try self.subscriptions.appendCommitted(alloc, &out, .reader);
        return out.toOwnedSlice(alloc);
    }
};

/// SEDP built-in endpoints + endpoint announcement/detection.
pub const SedpEndpoints = struct {
    alloc: std.mem.Allocator,
    transport: Transport,

    // Four built-in state machines.
    // pub_writer  → publishes local DataWriter announcements
    // pub_reader  → receives remote DataWriter announcements
    // sub_writer  → publishes local DataReader announcements
    // sub_reader  → receives remote DataReader announcements
    pub_writer: ?*StatefulWriter,
    pub_reader: ?*StatefulReader,
    sub_writer: ?*StatefulWriter,
    sub_reader: ?*StatefulReader,
    /// What `pub_writer` and `sub_writer` announce: `own_announcements`,
    /// unless `useAnnouncements` gave others.
    announcements: *LocalAnnouncements,
    own_announcements: LocalAnnouncements = .{},

    mu: Mutex,
    participant_locs_mu: Mutex,
    callbacks: ?*const Callbacks,
    /// Endpoint announcements handed over by the built-in readers' on_data,
    /// which runs under each reader's lock, waiting for that reader's
    /// on_flush (after the lock is released) to process them: processing
    /// reaches the participant's discovery callbacks and from there
    /// application listeners. See DrainQueue.
    deferred: DrainQueue(DeferredChange) = .{},
    tracer: trace.Tracer,

    // Metatraffic unicast port (where we listen for SEDP data).
    meta_unicast_port: u16,
    local_prefix: GuidPrefix,

    // Optional relay for SPDP packets that arrive on the metatraffic unicast port.
    spdp_relay_ctx: ?*anyopaque,
    spdp_relay_fn: ?*const fn (*anyopaque, GuidPrefix, history_mod.SequenceNumber, []const u8, header_mod.VendorId) void,
    // Optional handler for SPDP BYE (participant dispose/unregister).
    spdp_bye_ctx: ?*anyopaque,
    spdp_bye_fn: ?*const fn (*anyopaque, GuidPrefix) void,
    // Optional callback fired by SEDP reliable writers when a liveness probe resolves.
    // Forwarded to pub_writer and sub_writer during start().
    probe_result_ctx: ?*anyopaque,
    probe_result_fn: ?*const fn (*anyopaque, GuidPrefix, bool) void,
    // Optional callback fired when real SEDP endpoint traffic (a DiscoveredWriterData
    // or DiscoveredReaderData) is received from a peer. Forwarded to SPDP so it can
    // stop retransmitting on that peer's behalf. See spdp.zig's SEDP-traffic-seen heuristic.
    sedp_seen_ctx: ?*anyopaque,
    sedp_seen_fn: ?*const fn (*anyopaque, GuidPrefix) void,
    // Optional WLP dispatch fallback: WLP shares SEDP's metatraffic unicast
    // listener rather than opening a second one on the same port (which the
    // transport does not support) -- see combined.zig's wiring. Tried after
    // SEDP's own pub/sub routing fails to match a submessage.
    wlp_ctx: ?*anyopaque,
    wlp_try_handle_fn: ?*const fn (*anyopaque, msg_mod.SubMessage, GuidPrefix) bool,

    // Cached default locators per participant (RTPS: endpoints inherit these
    // when DiscoveredWriter/ReaderData omits explicit locator PIDs).
    participant_locs: std.AutoHashMap(GuidPrefix, ParticipantLocators),
    unsupported_locator_mu: Mutex,
    unsupported_locator_kinds: std.AutoHashMap(i32, void),

    // Set in start() from ParticipantAnnouncement.data_reachable. Null (the
    // default) means the local participant's data transport is the same as
    // this discovery transport.
    data_reachable: ?iface.DataLocatorReachability,

    /// With a runtime (`attachRuntime`), received datagrams are queued for a
    /// runtime context, and the writers' heartbeats are runtime timers.
    runtime: ?*runtime_mod.Runtime = null,
    rx: QueuedReceive = undefined,

    const Self = @This();

    pub fn init(alloc: std.mem.Allocator, transport: Transport) !*Self {
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .transport = transport,
            .pub_writer = null,
            .pub_reader = null,
            .sub_writer = null,
            .sub_reader = null,
            .mu = .{},
            .participant_locs_mu = .{},
            .callbacks = null,
            .tracer = trace.Tracer.noop(),
            .meta_unicast_port = 0,
            .local_prefix = GuidPrefix.unknown,
            .participant_locs = std.AutoHashMap(GuidPrefix, ParticipantLocators).init(alloc),
            .unsupported_locator_mu = .{},
            .unsupported_locator_kinds = std.AutoHashMap(i32, void).init(alloc),
            .spdp_relay_ctx = null,
            .spdp_relay_fn = null,
            .spdp_bye_ctx = null,
            .spdp_bye_fn = null,
            .probe_result_ctx = null,
            .probe_result_fn = null,
            .sedp_seen_ctx = null,
            .sedp_seen_fn = null,
            .wlp_ctx = null,
            .wlp_try_handle_fn = null,
            .data_reachable = null,
            .announcements = undefined,
        };
        self.announcements = &self.own_announcements;
        return self;
    }

    /// Announces from `a`, which outlives this, instead of its own. Call
    /// before `start` and before anything is prepared here.
    pub fn useAnnouncements(self: *Self, a: *LocalAnnouncements) void {
        self.announcements = a;
    }

    pub fn deinit(self: *Self) void {
        self.announcements.detachWriters();
        if (self.pub_writer) |w| w.deinit();
        if (self.pub_reader) |r| r.deinit();
        if (self.sub_writer) |w| w.deinit();
        if (self.sub_reader) |r| r.deinit();
        self.own_announcements.deinit(self.alloc);
        self.deferred.deinit(self.alloc, self);
        self.participant_locs_mu.lock();
        var it = self.participant_locs.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit();
        self.participant_locs.deinit();
        self.participant_locs_mu.unlock();
        self.unsupported_locator_mu.lock();
        self.unsupported_locator_kinds.deinit();
        self.unsupported_locator_mu.unlock();
        self.alloc.destroy(self);
    }

    /// Runs on `rt`: received datagrams are processed in `ingress`. Call
    /// once, before `start`.
    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime, ingress: *runtime_mod.Context, budget: *IngressBudget) void {
        self.runtime = rt;
        self.rx = QueuedReceive.init(self.alloc, ingress, budget, .{ .ctx = self, .on_receive = onReceive });
    }

    fn receiveHandler(self: *Self) ReceiveHandler {
        if (self.runtime != null) return self.rx.handler();
        return .{ .ctx = self, .on_receive = onReceive };
    }

    /// Override the wire tracer used by all SEDP state machines.
    /// Wire an SPDP relay so that SPDP DATA packets arriving on the metatraffic
    /// unicast port are forwarded to the SPDP handler.  Must be called before `start()`.
    pub fn setSpdpRelay(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, GuidPrefix, history_mod.SequenceNumber, []const u8, header_mod.VendorId) void,
    ) void {
        self.spdp_relay_ctx = ctx;
        self.spdp_relay_fn = fn_ptr;
    }

    /// WLP shares this module's metatraffic unicast listener instead of
    /// opening a second one on the same port. Must be called before start().
    pub fn setWlpDispatch(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, msg_mod.SubMessage, GuidPrefix) bool,
    ) void {
        self.wlp_ctx = ctx;
        self.wlp_try_handle_fn = fn_ptr;
    }

    pub fn setSpdpByeFn(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, GuidPrefix) void,
    ) void {
        self.spdp_bye_ctx = ctx;
        self.spdp_bye_fn = fn_ptr;
    }

    /// Register a callback to receive liveness-probe results from the SEDP reliable
    /// writers.  If the writers are already created (post-start), applies immediately.
    pub fn setProbeResultFn(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, GuidPrefix, bool) void,
    ) void {
        self.probe_result_ctx = ctx;
        self.probe_result_fn = fn_ptr;
        if (self.pub_writer) |pw| pw.setProbeResult(ctx, fn_ptr);
        if (self.sub_writer) |sw| sw.setProbeResult(ctx, fn_ptr);
    }

    /// Register a callback fired when real SEDP endpoint traffic (a
    /// DiscoveredWriterData or DiscoveredReaderData) arrives from a peer.
    pub fn setSedpSeenFn(
        self: *Self,
        ctx: *anyopaque,
        fn_ptr: *const fn (*anyopaque, GuidPrefix) void,
    ) void {
        self.sedp_seen_ctx = ctx;
        self.sedp_seen_fn = fn_ptr;
    }

    /// Initiate a liveness probe for the participant identified by `prefix`.
    /// Sets `probe_deadline_ns` on matching reader proxies in pub_writer and
    /// sub_writer. While the deadline is set, their periodic heartbeats
    /// request an ACKNACK even from caught-up readers.
    /// Called by SPDP when announcement silence exceeds the trigger threshold.
    pub fn beginProbe(ctx: *anyopaque, prefix: GuidPrefix, deadline_ns: i64) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (self.pub_writer) |pw| pw.beginProbe(prefix, deadline_ns);
        if (self.sub_writer) |sw| sw.beginProbe(prefix, deadline_ns);
    }

    /// Must be called before `start()` to take effect.
    pub fn setTracer(self: *Self, t: trace.Tracer) void {
        self.tracer = t;
    }

    pub fn start(
        self: *Self,
        local: *const ParticipantAnnouncement,
        callbacks: *const Callbacks,
    ) !void {
        self.callbacks = callbacks;
        self.local_prefix = local.guid.prefix;
        self.data_reachable = local.data_reachable;

        // Metatraffic unicast port = first unicast locator port.
        if (local.metatraffic_unicast_locators.len > 0) {
            self.meta_unicast_port = switch (local.metatraffic_unicast_locators[0]) {
                .udp_v4 => |u| u.port,
                .udp_v6 => |u| u.port,
                else => 7410,
            };
        }

        // Publications writer/reader
        self.pub_writer = try StatefulWriter.init(
            self.alloc,
            Guid{ .prefix = local.guid.prefix, .entity_id = EntityIds.sedp_builtin_publications_writer },
            self.transport,
            .keep_last,
            1,
            EntityIds.sedp_builtin_publications_reader,
            local.fragment_size,
            true, // SEDP always replays to late-joining participants
        );
        self.pub_writer.?.final_when_idle = true;
        self.pub_writer.?.setTracer(self.tracer);
        if (self.runtime) |rt| self.pub_writer.?.attachRuntime(rt);
        if (self.probe_result_fn) |f| self.pub_writer.?.setProbeResult(self.probe_result_ctx.?, f);
        self.pub_reader = try StatefulReader.init(
            self.alloc,
            Guid{ .prefix = local.guid.prefix, .entity_id = EntityIds.sedp_builtin_publications_reader },
            self.transport,
            true, // SEDP builtin readers are RELIABLE (RTPS §8.5)
        );
        self.pub_reader.?.setTracer(self.tracer);
        self.pub_reader.?.setCallback(.{ .ctx = self, .on_data = onPubData, .on_flush = onFlush });

        // Subscriptions writer/reader
        self.sub_writer = try StatefulWriter.init(
            self.alloc,
            Guid{ .prefix = local.guid.prefix, .entity_id = EntityIds.sedp_builtin_subscriptions_writer },
            self.transport,
            .keep_last,
            1,
            EntityIds.sedp_builtin_subscriptions_reader,
            local.fragment_size,
            true, // SEDP always replays to late-joining participants
        );
        self.sub_writer.?.final_when_idle = true;
        self.sub_writer.?.setTracer(self.tracer);
        if (self.runtime) |rt| self.sub_writer.?.attachRuntime(rt);
        if (self.probe_result_fn) |f| self.sub_writer.?.setProbeResult(self.probe_result_ctx.?, f);
        self.sub_reader = try StatefulReader.init(
            self.alloc,
            Guid{ .prefix = local.guid.prefix, .entity_id = EntityIds.sedp_builtin_subscriptions_reader },
            self.transport,
            true, // SEDP builtin readers are RELIABLE (RTPS §8.5)
        );
        self.sub_reader.?.setTracer(self.tracer);
        self.sub_reader.?.setCallback(.{ .ctx = self, .on_data = onSubData, .on_flush = onFlush });
        try self.announcements.publications.attachWriter(self.pub_writer.?);
        try self.announcements.subscriptions.attachWriter(self.sub_writer.?);

        // Listen on the metatraffic unicast port for SEDP traffic.
        if (self.meta_unicast_port != 0) {
            const loc = Locator.udp4(.{ 0, 0, 0, 0 }, self.meta_unicast_port);
            self.transport.listen(&loc, self.receiveHandler()) catch |err| log.sedp.warn("sedp: listen error: {}", .{err});
        }
    }

    pub fn stop(self: *Self) void {
        // Drain writer-local work. Combined discovery also drains its
        // shared timer before the participant can free probe_result_ctx.
        if (self.pub_writer) |w| w.stopHeartbeat();
        if (self.sub_writer) |w| w.stopHeartbeat();
        // An endpoint deleted after this sends no disposal: the writers go
        // with the participant, whose peers drop what it announced.
        self.announcements.detachWriters();
        if (self.meta_unicast_port != 0) {
            const loc = Locator.udp4(.{ 0, 0, 0, 0 }, self.meta_unicast_port);
            self.transport.unlisten(&loc, self.receiveHandler());
        }
    }

    // ── BuiltinPair views over the pub/sub state machines ──────────────────────
    // Ephemeral wrappers (borrow the existing pointer fields, own no state of
    // their own) used to share matching/dispatch logic with other builtin
    // endpoint pairs (see builtin_endpoint.zig) without disturbing any other
    // call site in this file — pub_writer/pub_reader/sub_writer/sub_reader
    // remain the single source of truth.

    fn pubPair(self: *Self) BuiltinPair {
        return .{
            .writer = self.pub_writer,
            .reader = self.pub_reader,
            .writer_entity_id = EntityIds.sedp_builtin_publications_writer,
            .reader_entity_id = EntityIds.sedp_builtin_publications_reader,
            .remote_writer_bit = BuiltinEndpointSet.DISC_BUILTIN_ENDPOINT_PUBLICATIONS_ANNOUNCER,
            .remote_reader_bit = BuiltinEndpointSet.DISC_BUILTIN_ENDPOINT_PUBLICATIONS_DETECTOR,
            .reliable = true,
        };
    }

    fn subPair(self: *Self) BuiltinPair {
        return .{
            .writer = self.sub_writer,
            .reader = self.sub_reader,
            .writer_entity_id = EntityIds.sedp_builtin_subscriptions_writer,
            .reader_entity_id = EntityIds.sedp_builtin_subscriptions_reader,
            .remote_writer_bit = BuiltinEndpointSet.DISC_BUILTIN_ENDPOINT_SUBSCRIPTIONS_ANNOUNCER,
            .remote_reader_bit = BuiltinEndpointSet.DISC_BUILTIN_ENDPOINT_SUBSCRIPTIONS_DETECTOR,
            .reliable = true,
        };
    }

    // ── Called by SpdpEndpoints when a remote participant is found ────────────

    /// Wire the remote participant's SEDP built-in endpoints into our proxies.
    pub fn onParticipantDiscovered(
        ctx: *anyopaque,
        data: *const ParticipantData,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const uc = self.filterReachableLocators(data.metatraffic_unicast_locators, "metatraffic unicast");
        defer self.alloc.free(uc);
        const mc = self.filterReachableLocators(data.metatraffic_multicast_locators, "metatraffic multicast");
        defer self.alloc.free(mc);
        const data_uc = self.filterReachableLocators(data.default_unicast_locators, "default unicast");
        const data_mc = self.filterReachableLocators(data.default_multicast_locators, "default multicast");
        // SPDP already computed the data-transport-filtered variants (from the
        // raw, pre-discovery-filter locators — see filterKnownParticipantLocators);
        // just dupe them here rather than re-filtering.
        const data_uc_for_data: []Locator = self.alloc.dupe(Locator, data.default_unicast_locators_for_data) catch &.{};
        const data_mc_for_data: []Locator = self.alloc.dupe(Locator, data.default_multicast_locators_for_data) catch &.{};

        // Cache the participant's default data locators so endpoints that omit
        // explicit locators in their SEDP announcement can fall back to them.
        // Lock is released before calling addMatchedWriter/addMatchedReader to
        // avoid a lock-order inversion with sub_reader.mu.
        {
            self.participant_locs_mu.lock();
            const gop = self.participant_locs.getOrPut(data.guid.prefix) catch {
                self.participant_locs_mu.unlock();
                self.alloc.free(data_uc);
                self.alloc.free(data_mc);
                self.alloc.free(data_uc_for_data);
                self.alloc.free(data_mc_for_data);
                return;
            };
            if (gop.found_existing) gop.value_ptr.deinit();
            gop.value_ptr.* = .{
                .alloc = self.alloc,
                .unicast = data_uc,
                .multicast = data_mc,
                .unicast_for_data = data_uc_for_data,
                .multicast_for_data = data_mc_for_data,
                .zzdds = data.vendor_id.eql(header_mod.VENDOR_ID),
            };
            self.participant_locs_mu.unlock();
        }

        // Match the remote's advertised BuiltinEndpointSet bits against our
        // pub/sub pairs — see BuiltinPair.matchRemote for the shared logic
        // (4 near-identical if-blocks previously hand-written here).
        var pub_pair = self.pubPair();
        pub_pair.matchRemote(self.alloc, data, uc, mc);
        var sub_pair = self.subPair();
        sub_pair.matchRemote(self.alloc, data, uc, mc);
    }

    /// Called by SpdpEndpoints when a remote participant is lost (lease
    /// expiry, failed liveness probe, or BYE). The DCPS layer forgets its
    /// endpoints; this drops the built-in proxies that carried them, so a
    /// rediscovery delivers them again (see BuiltinPair.unmatchRemote).
    pub fn onParticipantLost(ctx: *anyopaque, prefix: GuidPrefix) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var pub_pair = self.pubPair();
        pub_pair.unmatchRemote(prefix);
        var sub_pair = self.subPair();
        sub_pair.unmatchRemote(prefix);
        // Its default locators too: a rediscovery records them again.
        self.participant_locs_mu.lock();
        defer self.participant_locs_mu.unlock();
        if (self.participant_locs.fetchRemove(prefix)) |kv| {
            var locs = kv.value;
            locs.deinit();
        }
    }

    // ── Local endpoint announcement ───────────────────────────────────────────

    // Each endpoint is a separate SEDP instance keyed by GUID so KEEP_LAST 1
    // retains all endpoints rather than overwriting with the most recent.

    pub fn prepareWriter(self: *Self, ann: *const WriterAnnouncement) !void {
        return self.announcements.prepareWriter(self.alloc, ann);
    }

    pub fn adoptWriter(self: *Self, guid: Guid) void {
        self.announcements.adoptWriter(guid);
    }

    pub fn abandonWriter(self: *Self, guid: Guid) void {
        self.announcements.abandonWriter(guid);
    }

    pub fn announceWriter(self: *Self, guid: Guid) void {
        self.announcements.announceWriter(guid);
    }

    pub fn retractWriter(self: *Self, guid: Guid) void {
        self.announcements.retractWriter(guid);
    }

    pub fn prepareReader(self: *Self, ann: *const ReaderAnnouncement) !void {
        return self.announcements.prepareReader(self.alloc, ann);
    }

    pub fn adoptReader(self: *Self, guid: Guid) void {
        self.announcements.adoptReader(guid);
    }

    pub fn abandonReader(self: *Self, guid: Guid) void {
        self.announcements.abandonReader(guid);
    }

    pub fn announceReader(self: *Self, guid: Guid) void {
        self.announcements.announceReader(guid);
    }

    pub fn retractReader(self: *Self, guid: Guid) void {
        self.announcements.retractReader(guid);
    }

    // ── Transport receive callback ────────────────────────────────────────────

    fn onReceive(ctx: *anyopaque, data: []const u8, from: Locator, channel: tr_iface.Channel) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.processDatagram(data, from, channel, true);
    }

    /// Entry point for non-SPDP metatraffic datagrams relayed from SPDP's
    /// metatraffic multicast listener (RTPS §9.6.1.1): peers like CycloneDDS
    /// may send SEDP/WLP/TypeLookup traffic to `PID_METATRAFFIC_MULTICAST_LOCATOR`
    /// when multiple remote readers share that multicast address.
    pub fn handleMulticastMetatraffic(ctx: *anyopaque, data: []const u8, from: Locator, channel: tr_iface.Channel) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.processDatagram(data, from, channel, false);
    }

    fn processDatagram(self: *Self, data: []const u8, from: Locator, channel: tr_iface.Channel, relay_spdp: bool) void {
        _ = from;
        _ = channel;
        var pub_pair = self.pubPair();
        var sub_pair = self.subPair();
        var it = parser_mod.MessageIterator.init(data) catch return;
        var param_buf: [32]@import("../rtps/message/submessage.zig").InlineQosParam = undefined;
        // The vendor INFO_SRC names, as the broker exchange reads it.
        var vendor = it.header.vendor_id;
        // RTPS §8.3.7.7: INFO_DST scopes subsequent submessages to a specific
        // participant. Unknown means "all receivers" (multicast/unaddressed).
        var dst_prefix: GuidPrefix = GuidPrefix.unknown;

        while (it.next(&param_buf) catch return) |sm| {
            const src_prefix = it.header.guid_prefix;
            if (sm == .info_src) {
                vendor = .{ .bytes = sm.info_src.vendor_id };
                continue;
            }
            if (sm == .info_dst) {
                dst_prefix = sm.info_dst.guid_prefix;
                continue;
            }
            if (!dst_prefix.eql(GuidPrefix.unknown) and
                !self.local_prefix.eql(GuidPrefix.unknown) and
                !dst_prefix.eql(self.local_prefix)) continue;
            switch (sm) {
                .data => |d| {
                    const wid = d.writer_entity_id;

                    // Detect NOT_ALIVE_DISPOSED / NOT_ALIVE_UNREGISTERED via
                    // PID_STATUS_INFO inline QoS (RTPS §9.6.3.6).
                    if (d.inline_qos) |iqos| {
                        if (iqos.get(.status_info)) |si_bytes| {
                            if (si_bytes.len >= 4) {
                                // StatusInfo_t is {unused,unused,unused,status} (RTPS §9.4.5.11):
                                // an octet array, always big-endian regardless of message endianness.
                                const si = std.mem.readInt(u32, si_bytes[0..4], .big);
                                if (si & 0x00000003 != 0) { // DISPOSED or UNREGISTERED
                                    if (wid.eql(EntityIds.spdp_builtin_participant_writer)) {
                                        // SPDP BYE arriving on the metatraffic unicast port.
                                        if (relay_spdp) {
                                            if (self.spdp_bye_fn) |f| f(self.spdp_bye_ctx.?, src_prefix);
                                        }
                                    } else {
                                        // Extract endpoint GUID: prefer PID_KEY_HASH in inline_qos
                                        // (RTPS §9.6.3.6 MAY), fall back to PID_ENDPOINT_GUID in payload.
                                        const decoded: ?Guid = if (iqos.get(.key_hash)) |kh_bytes|
                                            if (kh_bytes.len >= 16) keyHashToGuid(kh_bytes[0..16].*) else null
                                        else
                                            guidFromDisposalPayload(d.serialized_payload);
                                        // A zzdds participant's disposal with a malformed
                                        // origin version is not applied.
                                        var removal: ?origin.Version = null;
                                        const ep_guid = if (self.originOf(src_prefix, iqos.raw, d.flags & 1 != 0)) |v| blk: {
                                            removal = v;
                                            break :blk decoded;
                                        } else |_| blk: {
                                            log.sedp.warn("sedp: dropped an endpoint disposal with a malformed origin version", .{});
                                            break :blk null;
                                        };
                                        // The reliable builtin reader must also consume the
                                        // disposal's sequence number.  Skipping its state machine
                                        // leaves an artificial gap and blocks later announcements,
                                        // even when the optional endpoint key could not be decoded.
                                        if (wid.eql(EntityIds.sedp_builtin_publications_writer)) {
                                            _ = pub_pair.tryHandle(sm, src_prefix);
                                        } else if (wid.eql(EntityIds.sedp_builtin_subscriptions_writer)) {
                                            _ = sub_pair.tryHandle(sm, src_prefix);
                                        }
                                        // Consuming a previously missing sequence can synchronously
                                        // deliver buffered ALIVE changes.  Apply the loss notification
                                        // afterwards so one of those older changes cannot resurrect
                                        // the endpoint that this disposal removes.
                                        if (ep_guid) |g| if (self.callbacks) |cbs| {
                                            const is_writer = wid.eql(EntityIds.sedp_builtin_publications_writer);
                                            if (is_writer or wid.eql(EntityIds.sedp_builtin_subscriptions_writer)) {
                                                // The origin's removal, at its version.
                                                if (cbs.on_endpoint_removed != null and removal != null)
                                                    cbs.on_endpoint_removed.?(cbs.ctx, g, is_writer, removal.?)
                                                else if (is_writer)
                                                    cbs.on_writer_lost(cbs.ctx, g)
                                                else
                                                    cbs.on_reader_lost(cbs.ctx, g);
                                            }
                                        };
                                    }
                                    continue; // disposal handled; skip alive processing
                                }
                            }
                        }
                    }

                    const payload = d.serialized_payload;
                    if (payload.len == 0) continue;

                    if (wid.eql(EntityIds.spdp_builtin_participant_writer)) {
                        if (!relay_spdp) continue;
                        // The broker exchange owns service introductions.
                        if (bootstrap_rtps.isServiceIntroduction(vendor, d)) continue;
                        if (self.spdp_relay_fn) |relay|
                            relay(self.spdp_relay_ctx.?, src_prefix, d.writer_sn, payload, it.header.vendor_id);
                        continue;
                    }
                    // Generic entity-ID-matched routing (BuiltinPair.tryHandle)
                    // replaces the hand-written pub/sub wid.eql chains that
                    // used to live here. Falls through to WLP (sharing this
                    // module's metatraffic unicast listener, see
                    // setWlpDispatch) if neither pub nor sub matched.
                    if (pub_pair.tryHandle(sm, src_prefix)) {
                        if (self.sedp_seen_fn) |f| f(self.sedp_seen_ctx.?, src_prefix);
                    } else if (sub_pair.tryHandle(sm, src_prefix)) {
                        if (self.sedp_seen_fn) |f| f(self.sedp_seen_ctx.?, src_prefix);
                    } else if (self.wlp_try_handle_fn) |f| {
                        _ = f(self.wlp_ctx.?, sm, src_prefix);
                    }
                },
                .heartbeat, .gap, .acknack, .nack_frag => {
                    if (!pub_pair.tryHandle(sm, src_prefix) and !sub_pair.tryHandle(sm, src_prefix)) {
                        if (self.wlp_try_handle_fn) |f| _ = f(self.wlp_ctx.?, sm, src_prefix);
                    }
                },
                // An announcement past a fragment, its own or a peer's, is
                // reassembled by its reader; what isn't SEDP's goes to the
                // endpoints sharing this listener (TypeLookup replies).
                .data_frag, .heartbeat_frag => {
                    if (pub_pair.tryHandle(sm, src_prefix) or sub_pair.tryHandle(sm, src_prefix)) {
                        if (self.sedp_seen_fn) |f| f(self.sedp_seen_ctx.?, src_prefix);
                    } else if (self.wlp_try_handle_fn) |f| _ = f(self.wlp_ctx.?, sm, src_prefix);
                },
                else => {},
            }
        }
    }

    // ── SEDP reader data callbacks ────────────────────────────────────────────

    const DeferredChange = struct {
        is_writer: bool,
        kind: history_mod.ChangeKind,
        data: []u8,
        /// The announcing participant's built-in writer: says whose locators
        /// these are.
        writer_guid: Guid,
    };

    fn onPubData(ctx: *anyopaque, ch: *const CacheChange) history_mod.Delivery {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deferChange(ch, true);
        return .kept;
    }

    fn onSubData(ctx: *anyopaque, ch: *const CacheChange) history_mod.Delivery {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deferChange(ch, false);
        return .kept;
    }

    /// Under the built-in reader's lock: keep a copy for onFlush.
    fn deferChange(self: *Self, ch: *const CacheChange, is_writer: bool) void {
        if (ch.kind != .alive) return; // handleEndpointChange ignores the rest
        const data = self.alloc.dupe(u8, ch.data) catch {
            log.sedp.warn("sedp: out of memory queueing an endpoint announcement; dropped", .{});
            return;
        };
        self.deferred.push(self.alloc, .{ .is_writer = is_writer, .kind = ch.kind, .data = data, .writer_guid = ch.writer_guid }) catch {
            self.alloc.free(data);
            log.sedp.warn("sedp: out of memory queueing an endpoint announcement; dropped", .{});
        };
    }

    /// A built-in reader's on_flush: processes the queued announcements, in
    /// arrival order, with no reader lock held.
    fn onFlush(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deferred.drain(self.alloc, self);
    }

    /// DrainQueue context: called for each queued announcement.
    pub fn process(self: *Self, d: DeferredChange) void {
        defer self.alloc.free(d.data);
        var ch = std.mem.zeroes(CacheChange);
        ch.kind = d.kind;
        ch.data = d.data;
        ch.writer_guid = d.writer_guid;
        self.handleEndpointChange(&ch, d.is_writer);
    }

    /// DrainQueue context: called at deinit for each announcement still queued.
    pub fn discard(self: *Self, d: DeferredChange) void {
        self.alloc.free(d.data);
    }

    fn handleEndpointChange(self: *Self, ch: *const CacheChange, is_writer: bool) void {
        if (ch.kind != .alive) return;
        const cbs = self.callbacks orelse return;
        _ = self.emitEndpoint(ch.data, is_writer, .direct, self.fromZzdds(ch.writer_guid.prefix), cbs);
    }

    /// Where an endpoint announcement came from, which decides its origin
    /// version and its participant's locators.
    pub const EndpointSource = union(enum) {
        /// SEDP: as the participant made itself known over SPDP.
        direct,
        /// The broker's view.
        broker: BrokerSource,
    };

    /// A broker record's version, and its participant's locators from the
    /// participant's record.
    pub const BrokerSource = struct {
        version: origin.Version,
        unicast_for_data: []const Locator,
        multicast_for_data: []const Locator,
        /// Whether its origin is a zzdds participant.
        zzdds: bool,
    };

    /// A broker record of an endpoint, as SEDP's own announcements are:
    /// decoded and handed to `cbs`, if given. Whether SEDP would deliver it.
    pub fn deliverBrokerEndpoint(self: *Self, payload: []const u8, is_writer: bool, source: BrokerSource, cbs: ?*const Callbacks) bool {
        return self.emitEndpoint(payload, is_writer, .{ .broker = source }, source.zzdds, cbs);
    }

    /// `zzdds`: whether the sample comes from a zzdds participant, whose
    /// own locator kinds it reads.
    fn emitEndpoint(self: *Self, payload: []const u8, is_writer: bool, source: EndpointSource, zzdds: bool, cbs: ?*const Callbacks) bool {
        if (is_writer) {
            var ep = decodeEndpointT(Disc.DiscoveredWriterData, self.alloc, payload, zzdds) catch |err| {
                log.sedp.warn("sedp: failed to decode writer announcement: {s}", .{@errorName(err)});
                return false;
            };
            defer ep.deinit();
            // A writer keeping the DDS default (RELIABLE) MAY omit PID_RELIABILITY
            // (RTPS §8.5.4.2). The generated decoder leaves `reliability.kind` at
            // 0 (an invalid wire value); re-seed the spec default so QoS matching
            // doesn't read it as BEST_EFFORT.
            if (ep.data.reliability.kind == 0) ep.data.reliability.kind = 2;
            // A sample without its topic and type, which have no default,
            // is no announcement: a disposal's key-only payload, say, which
            // the reliable reader takes to consume its sequence number.
            if (ep.data.topicName.len == 0 or ep.data.typeName.len == 0) return false;
            const g = guidFromBytes(&ep.data.writerGuid);
            const version = self.versionOf(g.prefix, source, ep.data.unknown_params, ep.little_endian) catch {
                log.sedp.warn("sedp: dropped a writer announcement with a malformed origin version", .{});
                return false;
            };
            var eff = self.locatorsFor(g.prefix, source, ep.unicast, ep.multicast);
            defer eff.deinit(self.alloc);
            if (!eff.reachable) return false;
            const pnames = partitionNamesOwned(self.alloc, ep.data.unknown_params, ep.data.partition, ep.little_endian) catch |err| {
                log.sedp.warn("sedp: writer partition-name decode failed: {s}", .{@errorName(err)});
                return false;
            };
            defer if (pnames.len > 0) self.alloc.free(pnames);
            const wd = WriterData{
                .guid = g,
                .participant_guid = .{ .prefix = g.prefix, .entity_id = EntityIds.participant },
                .topic_name = ep.data.topicName,
                .type_name = ep.data.typeName,
                .qos = &ep.data,
                .partition_names = pnames,
                .unicast_locators = eff.uc,
                .multicast_locators = eff.mc,
                .type_object = typeInfoBlob(ep.data.unknown_params),
                .origin = version,
                .raw_parameter_list = payload,
            };
            if (cbs) |c| c.on_writer_discovered(c.ctx, &wd);
            return true;
        } else {
            var ep = decodeEndpointT(Disc.DiscoveredReaderData, self.alloc, payload, zzdds) catch |err| {
                log.sedp.warn("sedp: failed to decode reader announcement: {s}", .{@errorName(err)});
                return false;
            };
            defer ep.deinit();
            // Reader default is BEST_EFFORT; a reader that keeps it MAY omit
            // PID_RELIABILITY (RTPS §8.5.4.3). Re-seed so 0 (invalid) isn't
            // read as "weaker than BEST_EFFORT".
            if (ep.data.reliability.kind == 0) ep.data.reliability.kind = 1;
            // A sample without its topic and type, which have no default,
            // is no announcement: a disposal's key-only payload, say, which
            // the reliable reader takes to consume its sequence number.
            if (ep.data.topicName.len == 0 or ep.data.typeName.len == 0) return false;
            const g = guidFromBytes(&ep.data.readerGuid);
            const version = self.versionOf(g.prefix, source, ep.data.unknown_params, ep.little_endian) catch {
                log.sedp.warn("sedp: dropped a reader announcement with a malformed origin version", .{});
                return false;
            };
            var eff = self.locatorsFor(g.prefix, source, ep.unicast, ep.multicast);
            defer eff.deinit(self.alloc);
            if (!eff.reachable) return false;
            const pnames = partitionNamesOwned(self.alloc, ep.data.unknown_params, ep.data.partition, ep.little_endian) catch |err| {
                log.sedp.warn("sedp: reader partition-name decode failed: {s}", .{@errorName(err)});
                return false;
            };
            defer if (pnames.len > 0) self.alloc.free(pnames);
            const rd = ReaderData{
                .guid = g,
                .participant_guid = .{ .prefix = g.prefix, .entity_id = EntityIds.participant },
                .topic_name = ep.data.topicName,
                .type_name = ep.data.typeName,
                .qos = &ep.data,
                .partition_names = pnames,
                .unicast_locators = eff.uc,
                .multicast_locators = eff.mc,
                .type_object = typeInfoBlob(ep.data.unknown_params),
                .type_consistency = typeConsistencyOf(ep.data.unknown_params, ep.little_endian),
                .origin = version,
                .raw_parameter_list = payload,
            };
            if (cbs) |c| c.on_reader_discovered(c.ctx, &rd);
            return true;
        }
    }

    fn versionOf(self: *Self, prefix: GuidPrefix, source: EndpointSource, params: anytype, little_endian: bool) error{InvalidOriginVersion}!?origin.Version {
        return switch (source) {
            .direct => self.originOf(prefix, params, little_endian),
            .broker => |b| b.version,
        };
    }

    fn locatorsFor(self: *Self, prefix: GuidPrefix, source: EndpointSource, ep_uc: []const Locator, ep_mc: []const Locator) EffectiveLocators {
        return switch (source) {
            .direct => self.resolveEffectiveLocators(prefix, ep_uc, ep_mc),
            .broker => |b| self.effectiveLocators(ep_uc, ep_mc, b.unicast_for_data, b.multicast_for_data),
        };
    }

    const EffectiveLocators = struct {
        uc: []Locator, // owned
        mc: []Locator, // owned
        reachable: bool,

        fn deinit(self: *EffectiveLocators, alloc: std.mem.Allocator) void {
            alloc.free(self.uc);
            alloc.free(self.mc);
        }
    };

    /// The origin version of an endpoint announced or disposed by the
    /// participant with `prefix`, from its retained PL_CDR parameters or its
    /// whole inline QoS ParameterList: read only from a zzdds participant.
    /// Whether the participant `prefix` names announced itself through SPDP
    /// as zzdds.
    fn fromZzdds(self: *Self, prefix: GuidPrefix) bool {
        self.participant_locs_mu.lock();
        defer self.participant_locs_mu.unlock();
        return if (self.participant_locs.get(prefix)) |pl| pl.zzdds else false;
    }

    fn originOf(self: *Self, prefix: GuidPrefix, params: anytype, little_endian: bool) error{InvalidOriginVersion}!?origin.Version {
        if (!self.fromZzdds(prefix)) return null;
        const endian: std.builtin.Endian = if (little_endian) .little else .big;
        return if (@TypeOf(params) == []const u8) origin.findInList(params, endian) else origin.find(params, endian);
    }

    /// RTPS spec: when endpoint data omits explicit locators, fall back to the
    /// discovering participant's default unicast/multicast locators (from SPDP).
    /// `ep_uc` / `ep_mc` are the endpoint's own PID_*_LOCATOR values (rare —
    /// zzdds never emits per-endpoint locators locally). Returns owned slices;
    /// `reachable` is false only when a data-transport override is configured
    /// and nothing reachable was found (treat as a QoS-incompatible non-match).
    fn resolveEffectiveLocators(
        self: *Self,
        prefix: GuidPrefix,
        ep_uc_raw: []const Locator,
        ep_mc_raw: []const Locator,
    ) EffectiveLocators {
        // Snapshot the participant's default locators under the lock so the SPDP
        // thread can mutate the map concurrently. Read the *_for_data variants
        // (== the plain fields unless a data_reachable override is configured).
        var pl_uc: ?[]Locator = null;
        var pl_mc: ?[]Locator = null;
        self.participant_locs_mu.lock();
        if (self.participant_locs.get(prefix)) |pl| {
            pl_uc = self.alloc.dupe(Locator, pl.unicast_for_data) catch null;
            pl_mc = self.alloc.dupe(Locator, pl.multicast_for_data) catch null;
        }
        self.participant_locs_mu.unlock();
        defer if (pl_uc) |s| self.alloc.free(s);
        defer if (pl_mc) |s| self.alloc.free(s);
        return self.effectiveLocators(ep_uc_raw, ep_mc_raw, pl_uc, pl_mc);
    }

    /// An endpoint's own reachable locators, or failing those, its
    /// participant's.
    fn effectiveLocators(
        self: *Self,
        ep_uc_raw: []const Locator,
        ep_mc_raw: []const Locator,
        pl_uc: ?[]const Locator,
        pl_mc: ?[]const Locator,
    ) EffectiveLocators {
        var uc = if (self.data_reachable) |dr| blk: {
            var allow_loopback = true;
            for (ep_uc_raw) |loc| {
                if (iface.isIpLoopback(loc)) {
                    var local_locs: std.ArrayListUnmanaged(Locator) = .empty;
                    defer local_locs.deinit(self.alloc);
                    if (self.transport.unicastLocators(&local_locs, self.alloc)) |_| {
                        allow_loopback = iface.allowsPeerLoopback(ep_uc_raw, local_locs.items);
                    } else |_| {}
                    break;
                }
            }
            break :blk iface.filterReachableLocatorsForDataWithLoopback(self.alloc, ep_uc_raw, dr, allow_loopback);
        } else self.filterReachableLocators(ep_uc_raw, "endpoint unicast");
        var mc = if (self.data_reachable) |dr|
            iface.filterReachableLocatorsForData(self.alloc, ep_mc_raw, dr)
        else
            self.filterReachableLocators(ep_mc_raw, "endpoint multicast");

        if (uc.len == 0) {
            if (pl_uc) |s| {
                self.alloc.free(uc);
                uc = self.alloc.dupe(Locator, s) catch &.{};
            }
        }
        if (mc.len == 0) {
            if (pl_mc) |s| {
                self.alloc.free(mc);
                mc = self.alloc.dupe(Locator, s) catch &.{};
            }
        }

        const reachable = !(self.data_reachable != null and uc.len == 0 and mc.len == 0);
        return .{ .uc = uc, .mc = mc, .reachable = reachable };
    }

    fn filterReachableLocators(self: *Self, locators: []const Locator, context: []const u8) []Locator {
        return iface.filterReachableLocators(self.alloc, locators, self.transport, context, self);
    }

    pub fn warnUnsupportedLocatorOnce(self: *Self, loc: Locator, context: []const u8) void {
        const kind = loc.wireKind();
        self.unsupported_locator_mu.lock();
        defer self.unsupported_locator_mu.unlock();
        const gop = self.unsupported_locator_kinds.getOrPut(kind) catch return;
        if (!gop.found_existing) {
            log.sedp.warn("sedp: ignoring unsupported {s} locator kind={d}/0x{x}", .{
                context,
                kind,
                @as(u32, @bitCast(kind)),
            });
        }
    }
};

// ── Utility ───────────────────────────────────────────────────────────────────

/// Pack a GUID into a 16-byte key hash (prefix[12] ++ entity_id[4]).
fn guidToKeyHash(guid: Guid) [16]u8 {
    var kh: [16]u8 = undefined;
    @memcpy(kh[0..12], &guid.prefix.bytes);
    kh[12] = guid.entity_id.entity_key[0];
    kh[13] = guid.entity_id.entity_key[1];
    kh[14] = guid.entity_id.entity_key[2];
    kh[15] = guid.entity_id.entity_kind;
    return kh;
}

/// Scan a PL-CDR disposal payload for PID_ENDPOINT_GUID and return the GUID.
/// Called when PID_KEY_HASH is absent from inline_qos (RTPS §9.6.3.6: MAY).
fn guidFromDisposalPayload(payload: []const u8) ?Guid {
    if (payload.len < 4) return null;
    const le = (payload[1] & 0x01) != 0;
    var pos: usize = 4;
    while (pos + 4 <= payload.len) {
        const pid = readU16LE(payload[pos..], le);
        const len = readU16LE(payload[pos + 2 ..], le);
        pos += 4;
        if (pid == PidTable.SENTINEL) break;
        if (pos + len > payload.len) break;
        const v = payload[pos .. pos + len];
        pos += len;
        if (pid == PidTable.ENDPOINT_GUID and v.len >= 16) {
            return .{
                .prefix = .{ .bytes = v[0..12].* },
                .entity_id = .{ .entity_key = v[12..15].*, .entity_kind = v[15] },
            };
        }
    }
    return null;
}

/// Unpack a 16-byte key hash back into a GUID.
fn keyHashToGuid(kh: [16]u8) Guid {
    return .{
        .prefix = .{ .bytes = kh[0..12].* },
        .entity_id = .{ .entity_key = kh[12..15].*, .entity_kind = kh[15] },
    };
}

/// Encode a minimal PL-CDR disposal payload: PLCDR_LE_ENCAP + PID_ENDPOINT_GUID + PID_SENTINEL.
/// Used as the serialized_payload of NOT_ALIVE_DISPOSED DATA messages.
pub fn encodeEndpointDisposalPayload(alloc: std.mem.Allocator, guid: Guid) ![]u8 {
    return emitPlCdr(Disc.EndpointDisposal, alloc, .{ .endpointGuid = guidBytes(guid) });
}

// ── Tests: legacy PID_PARTITION (0x0035) hand-parse ──────────────────────────

const testing = std.testing;
const mock_tr = @import("../transport/mock.zig");

/// Emit a CDR `sequence<string>` value (no encap header — this is a retained
/// parameter's *value* bytes) with the given byte order. String lengths include
/// the NUL, elements padded to 4 — matches what a real peer's PL_CDR carries.
fn emitStringSeqValue(alloc: std.mem.Allocator, names: []const []const u8, le: bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var lp: [4]u8 = undefined;
    std.mem.writeInt(u32, &lp, @intCast(names.len), if (le) .little else .big);
    try buf.appendSlice(alloc, &lp);
    for (names) |nm| {
        std.mem.writeInt(u32, &lp, @intCast(nm.len + 1), if (le) .little else .big);
        try buf.appendSlice(alloc, &lp);
        try buf.appendSlice(alloc, nm);
        try buf.append(alloc, 0);
        while (buf.items.len % 4 != 0) try buf.append(alloc, 0);
    }
    return buf.toOwnedSlice(alloc);
}

test "a broker service introduction on the unicast port is not relayed to SPDP" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const intro = @import("../broker/introduction.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try SedpEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const Relayed = struct {
        n: u32 = 0,
        fn relay(ctx: *anyopaque, _: GuidPrefix, _: history_mod.SequenceNumber, _: []const u8, _: header_mod.VendorId) void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            r.n += 1;
        }
    };
    var relayed: Relayed = .{};
    self.setSpdpRelay(&relayed, Relayed.relay);

    const peer: GuidPrefix = .{ .bytes = @splat(0x42) };
    const payload = [_]u8{ 0x00, 0x03, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00 };
    const context: @import("../broker/wire.zig").schema.ServiceRequestContext = .{
        .descriptor_version = intro.descriptor_version,
        .service_kind = intro.broker_discovery,
        .admission_attempt = @splat(1),
        .client_nonce = @splat(2),
    };
    var param_buf: [64]u8 = undefined;
    const request = try intro.writeParameter(&param_buf, .little, intro.pid_request, context);
    var buf: [256]u8 = undefined;
    SedpEndpoints.onReceive(self, try bootstrap_rtps.writeDirectedSpdp(&buf, peer, GuidPrefix.unknown, 1, request, &payload), .invalid, .none);
    try std.testing.expectEqual(@as(u32, 0), relayed.n);
    var with_src: [300]u8 = undefined;
    SedpEndpoints.onReceive(self, try bootstrap_rtps.testWithInfoSrc(&with_src, try bootstrap_rtps.writeDirectedSpdp(&buf, peer, GuidPrefix.unknown, 2, request, &payload), peer), .invalid, .none);
    try std.testing.expectEqual(@as(u32, 0), relayed.n);
    SedpEndpoints.onReceive(self, try bootstrap_rtps.writeDirectedSpdp(&buf, peer, GuidPrefix.unknown, 3, &.{}, &payload), .invalid, .none);
    try std.testing.expectEqual(@as(u32, 1), relayed.n);
}

test "legacyPartitionSeq: round-trips >32 names, both endiannesses, no truncation" {
    const a = testing.allocator;
    var names: [40][]const u8 = undefined;
    var storage: [40][12]u8 = undefined;
    for (0..40) |i| {
        names[i] = std.fmt.bufPrint(&storage[i], "part-{d}", .{i}) catch unreachable;
    }
    for ([_]bool{ true, false }) |le| {
        const v = try emitStringSeqValue(a, &names, le);
        defer a.free(v);
        const got = try legacyPartitionSeq(a, v, le);
        defer a.free(got);
        try testing.expectEqual(@as(usize, 40), got.len);
        for (0..40) |i| try testing.expectEqualStrings(names[i], got[i]);
    }
}

test "legacyPartitionSeq: wrong endianness / truncated tail degrade safely" {
    const a = testing.allocator;
    const names = [_][]const u8{ "alpha", "beta" };
    const v_le = try emitStringSeqValue(a, &names, true);
    defer a.free(v_le);

    // Read LE bytes as BE: the count becomes huge; the loop is bounded by the
    // buffer and the allocation is capped, so it just yields nothing (or stops).
    const misread = try legacyPartitionSeq(a, v_le, false);
    defer a.free(misread);
    try testing.expect(misread.len < names.len);

    // Truncated mid-string: parse what's whole ("alpha"), stop cleanly before
    // the second element's bytes run out.
    const cut = try legacyPartitionSeq(a, v_le[0 .. v_le.len - 8], true);
    defer a.free(cut);
    try testing.expectEqual(@as(usize, 1), cut.len);
    try testing.expectEqualStrings("alpha", cut[0]);

    // Empty / too-short value.
    const none = try legacyPartitionSeq(a, &.{}, true);
    defer a.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "partitionNamesOwned: legacy 0x0035 wins over declared member and is not truncated" {
    const a = testing.allocator;
    var names: [40][]const u8 = undefined;
    var storage: [40][12]u8 = undefined;
    for (0..40) |i| names[i] = std.fmt.bufPrint(&storage[i], "p{d}", .{i}) catch unreachable;

    const v = try emitStringSeqValue(a, &names, true);
    defer a.free(v);
    const unknown = [_]zidl_cdr.RawParam{.{ .pid = PidTable.PARTITION_LEGACY, .bytes = v }};

    // declared member absent → legacy path (and legacy wins even when present).
    const NoDeclared = @as(@FieldType(Disc.DiscoveredWriterData, "partition"), null);
    const got = try partitionNamesOwned(a, &unknown, NoDeclared, true);
    defer a.free(got);
    try testing.expectEqual(@as(usize, 40), got.len);
    try testing.expectEqualStrings("p39", got[39]);
}

test "decodeEndpointT: RTI Connext's vendor PID 0x8021 does not alias PID_PRESENTATION" {
    // Regression test for the live-interop failure this PR's zidl v0.3.15 pin
    // fixes (Greptile, PR review): a real Connext writer announcement carries
    // vendor PID 0x8021 (bit 0x8000 set, a compressed TypeObject blob) whose
    // low 15 bits — 0x0021 — collide with PID_PRESENTATION. zidl < v0.3.15's
    // generated switch masked with `& 0x3FFF` before checking the vendor bit,
    // so this payload decoded the blob as `{u32; bool; bool}` and failed with
    // `error.InvalidBool`, dropping every Connext (and TOC CoreDX) endpoint.
    // This exercises the real generated codec through zzdds's own decode path
    // — if a future zidl (or IDL) change reopens the aliasing, this fails.
    const a = testing.allocator;
    var storage: [512]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(PidTable.ENDPOINT_GUID);
        for (0..16) |_| try w.writeU8(0x11);
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(0x0005); // PID_TOPIC_NAME
        try w.writeString("Square");
        try w.patchPlParam(h);
    }
    {
        const h = try w.reservePlParam(0x0007); // PID_TYPE_NAME
        try w.writeString("ShapeType");
        try w.patchPlParam(h);
    }
    // Bytes chosen so a `{u32 access_scope; bool; bool}` misparse would hit
    // `error.InvalidBool` (0x03 is not 0/1) exactly as the real capture did.
    try w.writeRawParam(0x8021, &.{ 0x01, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00 });
    try w.writePlSentinel();

    var ep = try decodeEndpointT(Disc.DiscoveredWriterData, a, w.bytes(), true);
    defer ep.deinit();
    try testing.expectEqualStrings("Square", ep.data.topicName);
    try testing.expectEqualStrings("ShapeType", ep.data.typeName);
    try testing.expect(ep.data.presentation == null); // vendor blob dropped, not misparsed
    try testing.expectEqual(@as(usize, 1), ep.data.unknown_params.len);
    try testing.expectEqual(@as(u16, 0x8021), ep.data.unknown_params[0].pid);
}

/// Raw wire bytes for a `Locator_t {i32 kind; u32 port; u8 address[16]}` (LE,
/// no CDR length prefix — @pl_repeated occurrences carry the fixed-size value
/// directly).
fn locatorBytes(kind: i32, port: u32, ipv4: [4]u8) [24]u8 {
    var b: [24]u8 = std.mem.zeroes([24]u8);
    std.mem.writeInt(i32, b[0..4], kind, .little);
    std.mem.writeInt(u32, b[4..8], port, .little);
    @memcpy(b[20..24], &ipv4);
    return b;
}

test "decodeEndpointT: a peer's PID_UNICAST_LOCATOR/PID_MULTICAST_LOCATOR entries decode to real transport Locators" {
    // zzdds's own encoder never emits per-endpoint locators (SEDP relies on
    // the SPDP participant defaults instead — see resolveEffectiveLocators),
    // so this is the only path that exercises the wire Locator_t → transport
    // Locator conversion (wireLocatorsOwned) against real interop traffic.
    const a = testing.allocator;
    var storage: [512]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(PidTable.ENDPOINT_GUID);
        for (0..16) |_| try w.writeU8(0x22);
        try w.patchPlParam(h);
    }
    const uc1 = locatorBytes(tr_iface.LocatorKind.udp_v4, 7412, .{ 192, 168, 1, 10 });
    const uc2 = locatorBytes(tr_iface.LocatorKind.udp_v4, 7413, .{ 192, 168, 1, 11 });
    const mc1 = locatorBytes(tr_iface.LocatorKind.udp_v4, 7400, .{ 239, 255, 0, 1 });
    try w.writeRawParam(PidTable.UNICAST_LOCATOR, &uc1);
    try w.writeRawParam(PidTable.UNICAST_LOCATOR, &uc2); // @pl_repeated: 2nd occurrence appends
    try w.writeRawParam(PidTable.MULTICAST_LOCATOR, &mc1);
    try w.writePlSentinel();

    var ep = try decodeEndpointT(Disc.DiscoveredWriterData, a, w.bytes(), true);
    defer ep.deinit();
    try testing.expectEqual(@as(usize, 2), ep.unicast.len);
    try testing.expectEqual(Locator{ .udp_v4 = .{ .addr = .{ 192, 168, 1, 10 }, .port = 7412 } }, ep.unicast[0]);
    try testing.expectEqual(Locator{ .udp_v4 = .{ .addr = .{ 192, 168, 1, 11 }, .port = 7413 } }, ep.unicast[1]);
    try testing.expectEqual(@as(usize, 1), ep.multicast.len);
    try testing.expectEqual(Locator{ .udp_v4 = .{ .addr = .{ 239, 255, 0, 1 }, .port = 7400 } }, ep.multicast[0]);
}

test "decodeEndpointT / typeInfoBlob: a decoded PID_TYPE_INFORMATION blob round-trips" {
    // Encode-side injection (encodeWriterData) is covered elsewhere; nothing
    // exercised decoding one back out via typeInfoBlob until now.
    const a = testing.allocator;
    var storage: [512]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&storage, .xcdr1, .little);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(PidTable.ENDPOINT_GUID);
        for (0..16) |_| try w.writeU8(0x33);
        try w.patchPlParam(h);
    }
    const blob = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try w.writeRawParam(0x0075, &blob); // PID_TYPE_INFORMATION
    try w.writePlSentinel();

    var ep = try decodeEndpointT(Disc.DiscoveredWriterData, a, w.bytes(), true);
    defer ep.deinit();
    try testing.expectEqualSlices(u8, &blob, typeInfoBlob(ep.data.unknown_params));
}

test "an endpoint announces its LATENCY_BUDGET, RELIABILITY max_blocking_time, DURABILITY_SERVICE and TIME_BASED_FILTER, and omits them unset" {
    const a = testing.allocator;
    const prefix: GuidPrefix = .{ .bytes = @splat(0x46) };
    const Ds = iface.DDS.DurabilityServiceQosPolicy;
    const spec_default: Ds = .{ .history_depth = 1, .max_samples = -1, .max_instances = -1, .max_samples_per_instance = -1 };
    for ([_]bool{ true, false }) |set| {
        var wq: iface.DDS.DataWriterQos = .{};
        var rq: iface.DDS.DataReaderQos = .{};
        if (set) {
            wq.latency_budget.duration = .{ .sec = 1, .nanosec = 0 };
            wq.reliability.max_blocking_time = .{ .sec = 0, .nanosec = 500_000_000 };
            wq.durability_service = .{ .service_cleanup_delay = .{ .sec = 2, .nanosec = 0 }, .history_kind = .KEEP_ALL_HISTORY_QOS, .history_depth = 3, .max_samples = 30, .max_instances = 4, .max_samples_per_instance = 10 };
            rq.latency_budget.duration = .{ .sec = 3, .nanosec = 0 };
            rq.time_based_filter.minimum_separation = .{ .sec = 0, .nanosec = 250_000_000 };
        } else {
            // DDS 1.4's default DURABILITY_SERVICE is omitted as an unset one.
            wq.durability_service = spec_default;
        }
        const w = try encodeWriterData(a, &.{
            .guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
            .participant_guid = .{ .prefix = prefix, .entity_id = EntityIds.participant },
            .topic_name = "T",
            .type_name = "Ty",
            .qos = wq,
            .type_object = &.{},
            .type_info_cdr = &.{},
        });
        defer a.free(w);
        var wd = try decodeEndpointT(Disc.DiscoveredWriterData, a, w, true);
        defer wd.deinit();
        const r = try encodeReaderData(a, &.{
            .guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x07 } },
            .participant_guid = .{ .prefix = prefix, .entity_id = EntityIds.participant },
            .topic_name = "T",
            .type_name = "Ty",
            .qos = rq,
            .type_info_cdr = &.{},
        });
        defer a.free(r);
        var rd = try decodeEndpointT(Disc.DiscoveredReaderData, a, r, true);
        defer rd.deinit();
        if (!set) {
            try testing.expectEqual(@as(?Disc.Duration_t, null), wd.data.latencyBudget);
            try testing.expectEqual(@as(?Disc.DurabilityServiceWire, null), wd.data.durabilityService);
            try testing.expectEqual(Disc.Duration_t{ .seconds = 0, .fraction = 0 }, wd.data.reliability.max_blocking_time);
            try testing.expectEqual(@as(?Disc.Duration_t, null), rd.data.latencyBudget);
            try testing.expectEqual(@as(?Disc.Duration_t, null), rd.data.timeBasedFilter);
            continue;
        }
        try testing.expectEqual(@as(?Disc.Duration_t, .{ .seconds = 1, .fraction = 0 }), wd.data.latencyBudget);
        try testing.expectEqual(Disc.Duration_t{ .seconds = 0, .fraction = 0x8000_0000 }, wd.data.reliability.max_blocking_time);
        try testing.expectEqual(@as(?Disc.DurabilityServiceWire, .{
            .service_cleanup_delay = .{ .seconds = 2, .fraction = 0 },
            .history_kind = 1,
            .history_depth = 3,
            .max_samples = 30,
            .max_instances = 4,
            .max_samples_per_instance = 10,
        }), wd.data.durabilityService);
        try testing.expectEqual(@as(?Disc.Duration_t, .{ .seconds = 3, .fraction = 0 }), rd.data.latencyBudget);
        try testing.expectEqual(@as(?Disc.Duration_t, .{ .seconds = 0, .fraction = 0x4000_0000 }), rd.data.timeBasedFilter);
    }
}

test "a reader announces its TYPE_CONSISTENCY as PID_TYPE_CONSISTENCY" {
    if (comptime !@hasField(iface.DDS.DataReaderQos, "type_consistency")) return error.SkipZigTest;
    const a = testing.allocator;
    const Policy = @FieldType(iface.DDS.DataReaderQos, "type_consistency");
    const Case = struct { set: Policy, read: TypeConsistency };
    const cases = [_]Case{
        .{
            .set = .{ .ignore_sequence_bounds = false, .ignore_member_names = true, .prevent_type_widening = true, .force_type_validation = true },
            .read = .{ .ignore_sequence_bounds = false, .ignore_member_names = true, .prevent_type_widening = true, .force_type_validation = true },
        },
        // DISALLOW is read with its own options (`decode`), and the
        // reader's force_type_validation.
        .{
            .set = .{ .kind = .DISALLOW_TYPE_COERCION, .force_type_validation = true },
            .read = .{ .allow_type_coercion = false, .ignore_sequence_bounds = false, .ignore_string_bounds = false, .prevent_type_widening = true, .force_type_validation = true },
        },
    };
    for (cases) |c| {
        var qos: iface.DDS.DataReaderQos = .{};
        qos.type_consistency = c.set;
        const r = try encodeReaderData(a, &.{
            .guid = .{ .prefix = .{ .bytes = @splat(0x45) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 } },
            .participant_guid = .{ .prefix = .{ .bytes = @splat(0x45) }, .entity_id = EntityIds.participant },
            .topic_name = "T",
            .type_name = "Ty",
            .qos = qos,
            .type_info_cdr = &.{},
        });
        defer a.free(r);
        var ep = try decodeEndpointT(Disc.DiscoveredReaderData, a, r, true);
        defer ep.deinit();
        try testing.expectEqual(@as(?TypeConsistency, c.read), typeConsistencyOf(ep.data.unknown_params, ep.little_endian));
    }
}

test "a reader announces PID_TYPE_CONSISTENCY at the 1.3 defaults, and a received one is read in its byte order" {
    if (!build_opts.xtypes) return error.SkipZigTest;
    const a = testing.allocator;
    const r = try encodeReaderData(a, &.{
        .guid = .{ .prefix = .{ .bytes = @splat(0x44) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 } },
        .participant_guid = .{ .prefix = .{ .bytes = @splat(0x44) }, .entity_id = EntityIds.participant },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_info_cdr = &.{},
    });
    defer a.free(r);
    var ep = try decodeEndpointT(Disc.DiscoveredReaderData, a, r, true);
    defer ep.deinit();
    try testing.expectEqual(@as(?TypeConsistency, .{}), typeConsistencyOf(ep.data.unknown_params, ep.little_endian));

    // Big-endian, DISALLOW; absent, none.
    var storage: [128]u8 = undefined;
    var w = zidl_cdr.RuntimeWriter.initFixed(&storage, .xcdr1, .big);
    try w.writePlEncapHeader();
    {
        const h = try w.reservePlParam(PidTable.ENDPOINT_GUID);
        for (0..16) |_| try w.writeU8(0x33);
        try w.patchPlParam(h);
    }
    try w.writeRawParam(TypeConsistency.pid, &TypeConsistency.encode(TypeConsistency.ofAbsent(false), false));
    try w.writePlSentinel();
    var be = try decodeEndpointT(Disc.DiscoveredReaderData, a, w.bytes(), true);
    defer be.deinit();
    try testing.expect(!be.little_endian);
    try testing.expectEqual(@as(?TypeConsistency, TypeConsistency.ofAbsent(false)), typeConsistencyOf(be.data.unknown_params, be.little_endian));
    try testing.expectEqual(@as(?TypeConsistency, null), typeConsistencyOf(&.{}, true));
}

test "handleEndpointChange: a too-short payload is dropped, not delivered to the callback" {
    // Covers the `catch |err| { log.sedp.warn(...); return; }` branches for
    // both the writer and reader decode paths — nothing previously drove a
    // malformed payload through the real SedpEndpoints callback wiring (only
    // decodeEndpointT itself, directly, in the tests above).
    const a = testing.allocator;
    const net = try mock_tr.MockNetwork.init(a);
    defer net.deinit();
    const t = try mock_tr.MockTransport.init(a, net, &.{});
    defer t.deinit();

    const sedp = try SedpEndpoints.init(a, t.transport());
    defer sedp.deinit();

    const Ctx = struct {
        fired: bool = false,
        fn onParticipant(_: *anyopaque, _: *const ParticipantData) void {}
        fn onParticipantLost(_: *anyopaque, _: Guid) void {}
        fn onWriter(ctx: *anyopaque, _: *const WriterData) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired = true;
        }
        fn onWriterLost(_: *anyopaque, _: Guid) void {}
        fn onReader(ctx: *anyopaque, _: *const ReaderData) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired = true;
        }
        fn onReaderLost(_: *anyopaque, _: Guid) void {}
        fn onWlpAlive(_: *anyopaque, _: GuidPrefix, _: u8) void {}
    };
    var ctx = Ctx{};
    const cbs = Callbacks{
        .ctx = &ctx,
        .on_participant_discovered = Ctx.onParticipant,
        .on_participant_lost = Ctx.onParticipantLost,
        .on_writer_discovered = Ctx.onWriter,
        .on_writer_lost = Ctx.onWriterLost,
        .on_reader_discovered = Ctx.onReader,
        .on_reader_lost = Ctx.onReaderLost,
        .on_wlp_alive = Ctx.onWlpAlive,
    };
    const ann = ParticipantAnnouncement{
        .guid = .{ .prefix = GuidPrefix.unknown, .entity_id = EntityIds.participant },
        .domain_id = 0,
        .name = "",
        .metatraffic_unicast_locators = &.{},
        .metatraffic_multicast_locators = &.{},
        .default_unicast_locators = &.{},
        .default_multicast_locators = &.{},
        .lease_duration_ms = 30_000,
        .builtin_endpoint_set = 0,
    };
    try sedp.start(&ann, &cbs);

    const bad = CacheChange{
        .kind = .alive,
        .writer_guid = .{ .prefix = GuidPrefix.unknown, .entity_id = EntityIds.participant },
        .sequence_number = 1,
        .source_timestamp = RtpsTimestamp.now(),
        .instance_handle = std.mem.zeroes(history_mod.InstanceHandle),
        .key_hash = std.mem.zeroes([16]u8),
        .data = &[_]u8{ 0x00, 0x03 }, // shorter than the 4-byte encap header
    };
    sedp.handleEndpointChange(&bad, true);
    try testing.expect(!ctx.fired);
    sedp.handleEndpointChange(&bad, false);
    try testing.expect(!ctx.fired);

    // A disposal's key-only payload, taken as a change to consume its
    // sequence number, announces nothing.
    const key_only = try encodeEndpointDisposalPayload(a, .{ .prefix = .{ .bytes = @splat(4) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 2 } });
    defer a.free(key_only);
    var disposal = bad;
    disposal.data = key_only;
    sedp.handleEndpointChange(&disposal, true);
    sedp.handleEndpointChange(&disposal, false);
    try testing.expect(!ctx.fired);
}

test "an endpoint announcement carries its origin version, read only from a zzdds participant" {
    const alloc = std.testing.allocator;
    const version: origin.Version = .{ .incarnation = @splat(0x5a), .revision = 42 };
    const wprefix: GuidPrefix = .{ .bytes = @splat(0x61) };
    const w = try encodeWriterData(alloc, &.{
        .guid = .{ .prefix = wprefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
        .participant_guid = .{ .prefix = wprefix, .entity_id = EntityIds.participant },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
        .origin = version,
    });
    defer alloc.free(w);
    const r = try encodeReaderData(alloc, &.{
        .guid = .{ .prefix = wprefix, .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x07 } },
        .participant_guid = .{ .prefix = wprefix, .entity_id = EntityIds.participant },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_info_cdr = &.{},
        .origin = version,
    });
    defer alloc.free(r);
    // Without one, the parameter is absent.
    const plain = try encodeWriterData(alloc, &.{
        .guid = .{ .prefix = wprefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
        .participant_guid = .{ .prefix = wprefix, .entity_id = EntityIds.participant },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    defer alloc.free(plain);
    try std.testing.expectEqual(w.len - origin.param_len, plain.len);

    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try SedpEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const other: GuidPrefix = .{ .bytes = @splat(0x62) };
    inline for (.{ .{ wprefix, true }, .{ other, false } }) |p| {
        try self.participant_locs.put(p[0], .{ .alloc = alloc, .unicast = &.{}, .multicast = &.{}, .unicast_for_data = &.{}, .multicast_for_data = &.{}, .zzdds = p[1] });
    }

    var we = try decodeEndpointT(Disc.DiscoveredWriterData, alloc, w, true);
    defer we.deinit();
    try std.testing.expectEqual(@as(?origin.Version, version), try self.originOf(wprefix, we.data.unknown_params, we.little_endian));
    // Another vendor's 0x8003 is not ours to read.
    try std.testing.expectEqual(@as(?origin.Version, null), try self.originOf(other, we.data.unknown_params, we.little_endian));
    var re = try decodeEndpointT(Disc.DiscoveredReaderData, alloc, r, true);
    defer re.deinit();
    try std.testing.expectEqual(@as(?origin.Version, version), try self.originOf(wprefix, re.data.unknown_params, re.little_endian));

    // A zzdds participant's repeated version breaks the extension.
    const twice = try std.mem.concat(alloc, u8, &.{ w[0 .. w.len - 4], &version.encode(.little), w[w.len - 4 ..] });
    defer alloc.free(twice);
    var te = try decodeEndpointT(Disc.DiscoveredWriterData, alloc, twice, true);
    defer te.deinit();
    try std.testing.expectError(error.InvalidOriginVersion, self.originOf(wprefix, te.data.unknown_params, te.little_endian));
}

test "a zzdds participant's endpoint disposal is applied only with a well-formed origin version" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const builder_mod = @import("../rtps/message/builder.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try SedpEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const Lost = struct {
        n: u32 = 0,
        fn participant(_: *anyopaque, _: *const ParticipantData) void {}
        fn lost(ctx: *anyopaque, _: Guid) void {
            const l: *@This() = @ptrCast(@alignCast(ctx));
            l.n += 1;
        }
        fn writer(_: *anyopaque, _: *const WriterData) void {}
        fn reader(_: *anyopaque, _: *const ReaderData) void {}
        fn wlp(_: *anyopaque, _: GuidPrefix, _: u8) void {}
    };
    var lost: Lost = .{};
    const cbs: Callbacks = .{
        .ctx = &lost,
        .on_participant_discovered = Lost.participant,
        .on_participant_lost = Lost.lost,
        .on_writer_discovered = Lost.writer,
        .on_writer_lost = Lost.lost,
        .on_reader_discovered = Lost.reader,
        .on_reader_lost = Lost.lost,
        .on_wlp_alive = Lost.wlp,
    };
    self.callbacks = &cbs;
    const peer: GuidPrefix = .{ .bytes = @splat(0x63) };
    try self.participant_locs.put(peer, .{ .alloc = alloc, .unicast = &.{}, .multicast = &.{}, .unicast_for_data = &.{}, .multicast_for_data = &.{}, .zzdds = true });

    const version: origin.Version = .{ .incarnation = @splat(0x5b), .revision = 9 };
    const once = version.encode(.little);
    const twice = once ++ once;
    var zero = once;
    @memset(zero[20..28], 0);
    const g: Guid = .{ .prefix = peer, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    const payload = try encodeEndpointDisposalPayload(alloc, g);
    defer alloc.free(payload);
    // More parameters than the parsed inline QoS view holds: the version is
    // read from the whole list.
    const filler: [160]u8 = blk: {
        var f: [160]u8 = undefined;
        for (0..40) |i| f[4 * i ..][0..4].* = .{ 0x10, 0x80, 0, 0 };
        break :blk f;
    };
    const once_then_late = once ++ filler ++ once;
    const late_zero = filler ++ zero;
    const late_once = filler ++ once;
    const cases = [_]struct { params: []const u8, applied: bool }{
        .{ .params = &twice, .applied = false },
        .{ .params = &zero, .applied = false },
        .{ .params = &once_then_late, .applied = false },
        .{ .params = &late_zero, .applied = false },
        .{ .params = &late_once, .applied = true },
        .{ .params = &once, .applied = true },
        .{ .params = &.{}, .applied = true },
    };
    for (cases, 1..) |c, sn| {
        var scratch: [builder_mod.SCRATCH_SIZE]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&scratch, peer);
        b.addData(.{
            .reader_entity_id = EntityIds.sedp_builtin_publications_reader,
            .writer_entity_id = EntityIds.sedp_builtin_publications_writer,
            .writer_sn = @intCast(sn),
            .key_hash = guidToKeyHash(g),
            .is_key = true,
            .status_info = 1,
            .inline_qos_params = c.params,
        }, payload);
        var buf: [512]u8 = undefined;
        var off: usize = 0;
        for (b.iovecs()) |iov| {
            @memcpy(buf[off..][0..iov.len], iov.base[0..iov.len]);
            off += iov.len;
        }
        const before = lost.n;
        SedpEndpoints.onReceive(self, buf[0..off], .invalid, .none);
        try std.testing.expectEqual(c.applied, lost.n == before + 1);
    }
}

test "local announcements hold what each announce committed, with its version, until retracted" {
    const alloc = std.testing.allocator;
    const prefix: GuidPrefix = .{ .bytes = @splat(0x66) };
    const pg: Guid = .{ .prefix = prefix, .entity_id = EntityIds.participant };
    const wg: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    const rg: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x07 } };
    const v = struct {
        fn of(revision: u64) origin.Version {
            return .{ .incarnation = @splat(0x6d), .revision = revision };
        }
    };
    var w_ann: WriterAnnouncement = .{ .guid = wg, .participant_guid = pg, .topic_name = "T", .type_name = "Ty", .qos = .{}, .type_object = &.{}, .type_info_cdr = &.{}, .origin = v.of(1), .removal_origin = v.of(2) };
    const r_ann: ReaderAnnouncement = .{ .guid = rg, .participant_guid = pg, .topic_name = "T", .type_name = "Ty", .qos = .{}, .type_info_cdr = &.{}, .origin = v.of(3), .removal_origin = v.of(4) };
    var la: LocalAnnouncements = .{};
    defer la.deinit(alloc);
    const Check = struct {
        fn committed(set: *LocalAnnouncements, want: []const struct { CommittedEndpoint.Kind, Guid, u64, []const u8 }) !void {
            const got = try set.committed(std.testing.allocator);
            defer {
                for (got) |c| c.deinit();
                std.testing.allocator.free(got);
            }
            try std.testing.expectEqual(want.len, got.len);
            for (got, want) |g, w| {
                try std.testing.expectEqual(w[0], g.kind);
                try std.testing.expectEqual(guidToKeyHash(w[1]), g.guid);
                try std.testing.expectEqual(w[2], g.version.?.revision);
                try std.testing.expectEqualSlices(u8, w[3], g.payload.bytes);
            }
        }
    };
    const w1 = try encodeWriterData(alloc, &w_ann);
    defer alloc.free(w1);
    // Prepared is not committed; announced is, even before discovery starts.
    try la.prepareWriter(alloc, &w_ann);
    try Check.committed(&la, &.{});
    la.announceWriter(wg);
    try Check.committed(&la, &.{.{ .writer, wg, 1, w1 }});
    // A replacement commits when announced, not when staged or adopted.
    w_ann.origin = v.of(5);
    w_ann.removal_origin = v.of(6);
    const w5 = try encodeWriterData(alloc, &w_ann);
    defer alloc.free(w5);
    try la.prepareWriter(alloc, &w_ann);
    try Check.committed(&la, &.{.{ .writer, wg, 1, w1 }});
    la.adoptWriter(wg);
    try Check.committed(&la, &.{.{ .writer, wg, 1, w1 }});
    la.announceWriter(wg);
    try Check.committed(&la, &.{.{ .writer, wg, 5, w5 }});
    // An abandoned replacement commits nothing.
    w_ann.origin = v.of(7);
    try la.prepareWriter(alloc, &w_ann);
    la.abandonWriter(wg);
    la.announceWriter(wg);
    try Check.committed(&la, &.{.{ .writer, wg, 5, w5 }});
    const r3 = try encodeReaderData(alloc, &r_ann);
    defer alloc.free(r3);
    try la.prepareReader(alloc, &r_ann);
    la.announceReader(rg);
    try Check.committed(&la, &.{ .{ .writer, wg, 5, w5 }, .{ .reader, rg, 3, r3 } });
    // Retracted, it is gone.
    la.retractWriter(wg);
    try Check.committed(&la, &.{.{ .reader, rg, 3, r3 }});
    // Out of memory, nothing is held.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, la.committed(failing.allocator()));
}

test "the observer hears each committed announcement and each retraction of a committed endpoint, with their versions" {
    const alloc = std.testing.allocator;
    const prefix: GuidPrefix = .{ .bytes = @splat(0x67) };
    const pg: Guid = .{ .prefix = prefix, .entity_id = EntityIds.participant };
    const wg: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    const rg: Guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x07 } };
    const v = struct {
        fn of(revision: u64) origin.Version {
            return .{ .incarnation = @splat(0x6e), .revision = revision };
        }
    };
    const Heard = struct {
        log: [8]struct { CommittedEndpoint.Kind, [16]u8, u64, bool } = undefined,
        n: usize = 0,
        sample_len: usize = 0,
        fn committed(ctx: *anyopaque, kind: CommittedEndpoint.Kind, guid: [16]u8, version: ?origin.Version, sample: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.log[self.n] = .{ kind, guid, version.?.revision, true };
            self.n += 1;
            self.sample_len = sample.len;
        }
        fn retracted(ctx: *anyopaque, kind: CommittedEndpoint.Kind, guid: [16]u8, removal: ?origin.Version) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.log[self.n] = .{ kind, guid, removal.?.revision, false };
            self.n += 1;
        }
    };
    var heard: Heard = .{};
    var la: LocalAnnouncements = .{};
    defer la.deinit(alloc);
    la.setObserver(.{ .ctx = &heard, .committed = Heard.committed, .retracted = Heard.retracted });
    const w_ann: WriterAnnouncement = .{ .guid = wg, .participant_guid = pg, .topic_name = "T", .type_name = "Ty", .qos = .{}, .type_object = &.{}, .type_info_cdr = &.{}, .origin = v.of(1), .removal_origin = v.of(2) };
    const r_ann: ReaderAnnouncement = .{ .guid = rg, .participant_guid = pg, .topic_name = "T", .type_name = "Ty", .qos = .{}, .type_info_cdr = &.{}, .origin = v.of(3), .removal_origin = v.of(4) };
    try la.prepareWriter(alloc, &w_ann);
    try std.testing.expectEqual(@as(usize, 0), heard.n);
    la.announceWriter(wg);
    try la.prepareReader(alloc, &r_ann);
    // Retracted before it committed: nothing was advertised, nothing heard.
    la.retractReader(rg);
    la.retractWriter(wg);
    try std.testing.expectEqual(@as(usize, 2), heard.n);
    try std.testing.expectEqual(.{ CommittedEndpoint.Kind.writer, guidToKeyHash(wg), @as(u64, 1), true }, heard.log[0]);
    try std.testing.expectEqual(.{ CommittedEndpoint.Kind.writer, guidToKeyHash(wg), @as(u64, 2), false }, heard.log[1]);
    try std.testing.expect(heard.sample_len > 0);
    // Stopped, nothing more is heard.
    la.setObserver(null);
    try la.prepareReader(alloc, &r_ann);
    la.announceReader(rg);
    try std.testing.expectEqual(@as(usize, 2), heard.n);
}

test "an endpoint's disposal carries the removal version of what it last adopted" {
    const alloc = std.testing.allocator;
    const v = struct {
        fn of(revision: u64) origin.Version {
            return .{ .incarnation = @splat(0x6c), .revision = revision };
        }
    };
    const g: Guid = .{ .prefix = .{ .bytes = @splat(0x64) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    var set: Announcements = .{ .kind = .writer };
    defer set.deinit(alloc);
    const kh = guidToKeyHash(g);
    try set.prepare(alloc, kh, .empty, null, try Disposal.encode(alloc, g, v.of(2)));
    // A replacement abandoned keeps the disposal; one adopted replaces it.
    try set.prepare(alloc, kh, .empty, null, try Disposal.encode(alloc, g, v.of(4)));
    set.abandon(kh);
    try std.testing.expectEqualSlices(u8, &v.of(2).encode(.little), set.endpoints.get(kh).?.disposal.inline_qos);
    try set.prepare(alloc, kh, .empty, null, try Disposal.encode(alloc, g, v.of(6)));
    set.adopt(kh);
    const d = set.endpoints.get(kh).?.disposal;
    try std.testing.expectEqualSlices(u8, &v.of(6).encode(.little), d.inline_qos);
    // The payload stays the standard key-only one.
    const plain = try encodeEndpointDisposalPayload(alloc, g);
    defer alloc.free(plain);
    try std.testing.expectEqualSlices(u8, plain, d.payload.bytes);
    // Without a version, it is sent with none.
    const none = try Disposal.encode(alloc, g, null);
    defer none.payload.release();
    try std.testing.expectEqual(@as(usize, 0), none.inline_qos.len);
}

/// A writer announcement from `prefix` with one PID_UNICAST_LOCATOR of zzdds's
/// TCP kind, as another vendor's might carry: zzdds announces no endpoint
/// locators.
fn writerWithTcpLocator(alloc: std.mem.Allocator, prefix: GuidPrefix) ![]u8 {
    const plain = try encodeWriterData(alloc, &.{
        .guid = .{ .prefix = prefix, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } },
        .participant_guid = .{ .prefix = prefix, .entity_id = EntityIds.participant },
        .topic_name = "T",
        .type_name = "Ty",
        .qos = .{},
        .type_object = &.{},
        .type_info_cdr = &.{},
    });
    defer alloc.free(plain);
    const wire = Locator.tcp4(.{ 10, 0, 0, 1 }, 7410).toRtpsWire();
    var param: [28]u8 = undefined;
    std.mem.writeInt(u16, param[0..2], 0x002f, .little);
    std.mem.writeInt(u16, param[2..4], 24, .little);
    std.mem.writeInt(i32, param[4..8], wire.kind, .little);
    std.mem.writeInt(u32, param[8..12], wire.port, .little);
    param[12..28].* = wire.address;
    return std.mem.concat(alloc, u8, &.{ plain[0 .. plain.len - 4], &param, plain[plain.len - 4 ..] });
}

test "an endpoint's locators of zzdds's vendor-specific kinds are its transports only from zzdds" {
    const alloc = std.testing.allocator;
    const w = try writerWithTcpLocator(alloc, .{ .bytes = @splat(0x63) });
    defer alloc.free(w);
    const wire = Locator.tcp4(.{ 10, 0, 0, 1 }, 7410).toRtpsWire();

    var ours = try decodeEndpointT(Disc.DiscoveredWriterData, alloc, w, true);
    defer ours.deinit();
    try std.testing.expect(ours.unicast[0] == .tcp_v4);
    var foreign = try decodeEndpointT(Disc.DiscoveredWriterData, alloc, w, false);
    defer foreign.deinit();
    try std.testing.expect(foreign.unicast[0] == .custom);
    try std.testing.expectEqual(wire, foreign.unicast[0].toRtpsWire());
}

test "a queued endpoint announcement is read as its announcing participant's" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();
    const self = try SedpEndpoints.init(alloc, mt.transport());
    defer self.deinit();
    const Count = struct {
        writers: u32 = 0,
        fn participant(_: *anyopaque, _: *const ParticipantData) void {}
        fn lost(_: *anyopaque, _: Guid) void {}
        fn writer(ctx: *anyopaque, _: *const WriterData) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.writers += 1;
        }
        fn reader(_: *anyopaque, _: *const ReaderData) void {}
        fn wlp(_: *anyopaque, _: GuidPrefix, _: u8) void {}
    };
    var count: Count = .{};
    const cbs: Callbacks = .{
        .ctx = &count,
        .on_participant_discovered = Count.participant,
        .on_participant_lost = Count.lost,
        .on_writer_discovered = Count.writer,
        .on_writer_lost = Count.lost,
        .on_reader_discovered = Count.reader,
        .on_reader_lost = Count.lost,
        .on_wlp_alive = Count.wlp,
    };
    self.callbacks = &cbs;
    const zz: GuidPrefix = .{ .bytes = @splat(0x64) };
    const other: GuidPrefix = .{ .bytes = @splat(0x65) };
    inline for (.{ .{ zz, true }, .{ other, false } }) |p| {
        try self.participant_locs.put(p[0], .{ .alloc = alloc, .unicast = &.{}, .multicast = &.{}, .unicast_for_data = &.{}, .multicast_for_data = &.{}, .zzdds = p[1] });
    }

    // This transport reaches no TCP: a locator read as zzdds's TCP is
    // reported unsupported, one read as another vendor's is ignored.
    for ([_]GuidPrefix{ other, zz }, [_]bool{ false, true }) |prefix, tcp| {
        const w = try writerWithTcpLocator(alloc, prefix);
        defer alloc.free(w);
        var ch = std.mem.zeroes(CacheChange);
        ch.kind = .alive;
        ch.data = w;
        ch.writer_guid = .{ .prefix = prefix, .entity_id = EntityIds.sedp_builtin_publications_writer };
        self.deferChange(&ch, true);
        SedpEndpoints.onFlush(self);
        try std.testing.expectEqual(tcp, self.unsupported_locator_kinds.contains(LocatorKind.tcp_v4));
    }
    try std.testing.expectEqual(@as(u32, 2), count.writers);
}

test "effectiveLocators strips foreign TCP loopback from explicit endpoint locators via data_reachable" {
    const ReachTcp = struct {
        fn canReach(_: *anyopaque, loc: *const Locator) bool {
            return loc.* == .tcp_v4;
        }
    };

    const alloc = std.testing.allocator;
    const local_lan = Locator.udp4(.{ 192, 168, 8, 181 }, 53410);
    const lo_udp = Locator.udp4(.{ 127, 0, 0, 1 }, 53410);
    const remote_tcp = Locator.tcp4(.{ 192, 168, 8, 101 }, 40000);
    const local_tcp = Locator.tcp4(.{ 192, 168, 8, 181 }, 40000);
    const lo_tcp = Locator.tcp4(.{ 127, 0, 0, 1 }, 40000);

    var stub: iface.TestUnicastTransport = .{ .local_locs = &.{ local_lan, lo_udp }, .allow_v6 = false };
    var dummy: u8 = 0;
    const self = try SedpEndpoints.init(alloc, stub.asTransport());
    defer self.deinit();
    self.data_reachable = .{ .ctx = &dummy, .can_reach = ReachTcp.canReach };

    // Remote endpoint advertising TCP LAN + TCP loopback -> foreign loopback stripped.
    const remote_eff = self.effectiveLocators(&.{ remote_tcp, lo_tcp }, &.{}, null, null);
    defer alloc.free(remote_eff.uc);
    defer alloc.free(remote_eff.mc);
    try std.testing.expect(remote_eff.reachable);
    try std.testing.expectEqualSlices(Locator, &.{remote_tcp}, remote_eff.uc);

    // Same-host endpoint advertising matching TCP LAN + TCP loopback -> loopback retained.
    const local_eff = self.effectiveLocators(&.{ local_tcp, lo_tcp }, &.{}, null, null);
    defer alloc.free(local_eff.uc);
    defer alloc.free(local_eff.mc);
    try std.testing.expect(local_eff.reachable);
    try std.testing.expectEqualSlices(Locator, &.{ local_tcp, lo_tcp }, local_eff.uc);
}

test "SEDP handleMulticastMetatraffic filters INFO_DST for other participants" {
    const alloc = std.testing.allocator;
    const mock = @import("../transport/mock.zig");
    const builder_mod = @import("../rtps/message/builder.zig");
    const net = try mock.MockNetwork.init(alloc);
    defer net.deinit();
    const mt = try mock.MockTransport.init(alloc, net, &.{});
    defer mt.deinit();

    const sedp = try SedpEndpoints.init(alloc, mt.transport());
    defer sedp.deinit();

    const local_prefix = GuidPrefix{ .bytes = .{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 } };
    const other_prefix = GuidPrefix{ .bytes = .{ 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 } };
    const peer_prefix = GuidPrefix{ .bytes = .{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 } };
    sedp.local_prefix = local_prefix;

    const Ctx = struct {
        wlp_hits: usize = 0,
        fn onWlp(ctx: *anyopaque, _: msg_mod.SubMessage, _: GuidPrefix) bool {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.wlp_hits += 1;
            return true;
        }
    };
    var wlp_ctx = Ctx{};
    sedp.setWlpDispatch(&wlp_ctx, Ctx.onWlp);

    const dummy_loc = Locator.udp4(.{ 127, 0, 0, 1 }, 7400);
    const dummy_ch = tr_iface.Channel{ .token = 0, .generation = 0 };
    const flatten = struct {
        fn f(b: *const builder_mod.MessageBuilder, out: []u8) []const u8 {
            var pos: usize = 0;
            for (b.iovecs()) |v| {
                @memcpy(out[pos..][0..v.len], v.base[0..v.len]);
                pos += v.len;
            }
            return out[0..pos];
        }
    }.f;

    // 1. Submessage preceded by INFO_DST for another participant must be ignored.
    {
        var buf: [256]u8 = undefined;
        var flat: [256]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&buf, peer_prefix);
        b.addInfoDst(other_prefix);
        b.addHeartbeat(EntityIds.p2p_builtin_participant_message_reader, EntityIds.p2p_builtin_participant_message_writer, 1, 1, 1, false, false);
        SedpEndpoints.handleMulticastMetatraffic(sedp, flatten(&b, &flat), dummy_loc, dummy_ch);
        try std.testing.expectEqual(@as(usize, 0), wlp_ctx.wlp_hits);
    }

    // 2. Submessage preceded by INFO_DST matching local_prefix must be processed.
    {
        var buf: [256]u8 = undefined;
        var flat: [256]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&buf, peer_prefix);
        b.addInfoDst(local_prefix);
        b.addHeartbeat(EntityIds.p2p_builtin_participant_message_reader, EntityIds.p2p_builtin_participant_message_writer, 1, 1, 2, false, false);
        SedpEndpoints.handleMulticastMetatraffic(sedp, flatten(&b, &flat), dummy_loc, dummy_ch);
        try std.testing.expectEqual(@as(usize, 1), wlp_ctx.wlp_hits);
    }

    // 3. Unaddressed multicast submessage (no INFO_DST) must be processed.
    {
        var buf: [256]u8 = undefined;
        var flat: [256]u8 = undefined;
        var b = builder_mod.MessageBuilder.init(&buf, peer_prefix);
        b.addHeartbeat(EntityIds.p2p_builtin_participant_message_reader, EntityIds.p2p_builtin_participant_message_writer, 1, 1, 3, false, false);
        SedpEndpoints.handleMulticastMetatraffic(sedp, flatten(&b, &flat), dummy_loc, dummy_ch);
        try std.testing.expectEqual(@as(usize, 2), wlp_ctx.wlp_hits);
    }
}
