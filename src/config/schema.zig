//! Zenzen DDS configuration schema.
//!
//! This is the internal runtime shape used by the factory/participant impls.
//! It is not resolved directly — see `resolve.zig` (resolveParticipantConfig
//! et al.), which operates on the IDL-generated `zzdds::DomainParticipantConfig`
//! and converts to this shape via `generated.zig`'s `toRuntimeConfig`.
//!
//! All durations are in milliseconds unless noted.

/// Top-level configuration passed to DomainParticipantFactory.
pub const Config = struct {
    domain: DomainConfig = .{},
    participant: ParticipantConfig = .{},
    transport: TransportConfig = .{},
    rtps: RtpsConfig = .{},
    discovery: DiscoveryConfig = .{},
    qos: QosDefaults = .{},
    trace: TraceConfig = .{},
    xtypes: XTypesConfig = .{},

    /// The discovery preset with its overrides applied and checked
    /// (DiscoveryConfig). What a participant can run is its own check.
    pub fn resolveDiscovery(self: *const Config) error{InvalidValue}!ResolvedDiscovery {
        const d = &self.discovery;
        const seeded = d.initial_peers.len != 0 or self.transport.udp.initial_peers.len != 0;
        _ = try d.broker.bootstrap.resolve();
        if (d.broker.addresses.len > BrokerConfig.max_addresses) return error.InvalidValue;
        const preset: ResolvedDiscovery = switch (d.kind) {
            .spdp => .{ .peer_discovery = true, .multicast = true, .broker = false },
            .broker => .{ .peer_discovery = false, .multicast = false, .broker = true },
            // Coexistence with a static source is not defined yet.
            .static => {
                if (d.peer_discovery_enabled != null or d.multicast_enabled != null or d.broker.enabled != null or seeded)
                    return error.InvalidValue;
                return .{ .peer_discovery = false, .multicast = false, .broker = false, .static = true };
            },
        };
        const r: ResolvedDiscovery = .{
            .peer_discovery = d.peer_discovery_enabled orelse preset.peer_discovery,
            .multicast = d.multicast_enabled orelse preset.multicast,
            .broker = d.broker.enabled orelse preset.broker,
        };
        if (r.multicast and !r.peer_discovery) return error.InvalidValue;
        // Seeds are not contacted silently with peer discovery off.
        if (!r.peer_discovery and seeded) return error.InvalidValue;
        if (r.broker and d.broker.addresses.len == 0) return error.InvalidValue;
        return r;
    }

    /// Bounded byte and entity-count defaults suitable for constrained MCU
    /// targets (docs/design/platform-abstraction.md#byte-and-entity-limits).
    pub fn constrainedDefaults() Config {
        return .{
            .rtps = .{
                .fragment_size = 1280,
                .reassembly_max_samples = 2,
                .reassembly_max_bytes = 8192,
                .unmatched_max_bytes = 8192,
                .unmatched_max_writers = 4,
                .unmatched_max_samples_per_writer = 4,
                .unmatched_max_partials_per_writer = 2,
                .max_matched_readers = 8,
                .max_matched_writers = 8,
            },
            .transport = .{
                .ingress_pending_limit = 32,
                .ingress_byte_limit = 12 * 1024,
            },
            .discovery = .{
                .ingress_pending_limit = 32,
                .max_remote_participants = 16,
                .max_remote_endpoints = 32,
            },
        };
    }
};

/// What discovery a participant runs.
pub const ResolvedDiscovery = struct {
    /// Ordinary SPDP/SEDP with peers: unicast seeds and introductions.
    peer_discovery: bool,
    /// Multicast SPDP, which needs peer discovery.
    multicast: bool,
    /// The configured broker service.
    broker: bool,
    /// The STATIC preset, which takes no overrides.
    static: bool = false,
};

pub const DomainConfig = struct {
    /// DDS domain identifier (0–232 per spec).
    id: u32 = 0,
    /// RTPS domain tag (PID_DOMAIN_TAG): exact, case-sensitive, at most 256
    /// bytes. Peers associate only when domain ID and tag both match. Empty
    /// (the default) is untagged.
    tag: []const u8 = "",

    /// PID_DOMAIN_TAG is a `string<256>` (RTPS 2.5 Table 9.18).
    pub const max_tag_len = 256;
};

pub const GuidStrategy = enum {
    /// VendorId[2] + random[10] (default). Spec-compliant per RTPS §9.3.1.5: first two
    /// bytes identify the vendor; remaining 10 bytes are OS entropy. Wireshark and DDS
    /// analyzers can identify the implementation from any GUID in a capture.
    spec_random,
    /// StartTime[4] + PID[4] + counter[2] with VendorId[2] prefix. Deterministic and
    /// Wireshark-friendly; useful for debugging. Reveals host information (start time, PID).
    host_based,
    /// 12 cryptographically-random bytes. No vendor stamp; maximises privacy at the cost
    /// of spec non-compliance. Use when exposing the vendor identity is undesirable.
    fully_random,
};

pub const ParticipantConfig = struct {
    /// Human-readable participant name. Empty = auto-generated.
    name: []const u8 = "",
    /// Lease duration in ms. Remote peers remove this participant
    /// if no announcement arrives within this window.
    lease_duration_ms: u32 = 10_000,
    /// How often to re-announce this participant to peers (ms).
    /// Should be << lease_duration_ms.
    announcement_period_ms: u32 = 3_000,
    /// Number of extra rapid SPDP startup announcements sent after the initial
    /// announcement (resending the same SN with jitter to avoid N-way bursts
    /// and EMA distortion on peers). 0 disables the startup burst.
    initial_burst_extra_count: u32 = 2,
    /// Base interval (ms) between extra startup SPDP announcements (±25% jitter).
    initial_burst_period_ms: u32 = 100,
    /// When true (default), an incumbent participant whose startup burst has
    /// finished sends an immediate targeted unicast SPDP reply to newly
    /// discovered peers before triggering SEDP. Set false to rely solely on
    /// periodic/fast-announce multicast SPDP (e.g. when initial_burst_extra_count
    /// is 0 and simultaneous cold-start unicast traffic is undesirable).
    unicast_reply_on_discovery: bool = true,
    /// Strategy for generating the 12-byte GUID prefix.
    guid_strategy: GuidStrategy = .spec_random,
};

pub const RtpsConfig = struct {
    /// DATA_FRAG fragment size in bytes.  Payloads larger than this are split
    /// into multiple DATA_FRAG submessages; each fragment is sent as a separate
    /// UDP datagram.  Defaults to 1280 bytes so each DATA_FRAG plus IP/UDP/RTPS
    /// headers fits within a standard 1500-byte Ethernet MTU without IP-level
    /// fragmentation; set larger on jumbo-frame or dedicated uncongested LANs.
    /// Valid range: 1..65535 (fragment_size field is u16 in the spec).
    /// Builtin endpoints (SEDP, WLP, TypeLookup) fragment at it too. A path
    /// whose transport sends smaller messages gets fragments that fit.
    fragment_size: u16 = 1280,
    /// Per matched writer, at each reader: the fragmented samples it
    /// reassembles at once, and the bytes they declare together (see
    /// rtps/reassembly.zig's Limits). 0 is no bound.
    reassembly_max_samples: u32 = 16,
    reassembly_max_bytes: u32 = 256 * 1024 * 1024,
    /// Bounds on pre-match data held per participant (see rtps/unmatched_cache.zig).
    unmatched_max_bytes: usize = 16 * 1024 * 1024,
    unmatched_max_writers: usize = 256,
    unmatched_max_samples_per_writer: usize = 64,
    unmatched_max_partials_per_writer: usize = 8,
    /// Optional per-endpoint proxy caps (0 = unlimited).
    max_matched_readers: u32 = 0,
    max_matched_writers: u32 = 0,
};

pub const TransportConfig = struct {
    udp: UdpConfig = .{},
    tcp: TcpConfig = .{},
    shmem: ShmemConfig = .{},
    /// Max datagrams queued on the participant ingress context.
    ingress_pending_limit: u32 = 256,
    /// Max aggregate bytes queued on the participant ingress context
    /// (counted separately from any MCU adapter RX ring).
    ingress_byte_limit: usize = 4 * 1024 * 1024,
};

/// User data to participants on the same host through shared memory
/// (docs/design/shmem-inbox-transport.md), beside UDP or TCP. Discovery
/// stays on UDP. A participant that can't create its inbox runs without it.
pub const ShmemConfig = struct {
    /// Opt-in: docs/design/shmem-inbox-transport.md, decision 3.
    enabled: bool = false,
    /// The most same-host participants sending to this one at once
    /// (1 to 1024). Past that, the others use the network transport.
    lanes: u32 = 32,
    /// Each lane's ring, in bytes: a power of two from 256 KiB to 64 MiB.
    lane_bytes: u32 = 256 * 1024,
    /// The per-user directory, an absolute path. "" = the platform default.
    directory: []const u8 = "",
    /// How often to sweep up after crashed participants. 0 = only when the
    /// participant is created.
    sweep_interval_ms: u32 = 10_000,
    /// Large payloads to same-host readers by reference into this
    /// participant's segment (docs/design/shmem-payload-segments.md). A
    /// participant whose segment can't be created sends them inline.
    payloads: bool = true,
    /// Smaller payloads always go inline, and are never segment chunks.
    inline_below: u32 = 4096,
    /// Each regular extent of the segment: a multiple of 1 MiB.
    segment_extent_bytes: u32 = 8 * 1024 * 1024,
    /// The cap on all the segment's extents, below 4 GiB.
    segment_max_bytes: u32 = 256 * 1024 * 1024,
    /// The most bytes lent to one reader participant at once.
    reader_quota_bytes: u32 = 64 * 1024 * 1024,
    /// The most same-host reader participants lent payloads at once (1 to
    /// 1024).
    readers: u32 = 64,
};

pub const TcpConfig = struct {
    /// When true, this participant's user-data (DataWriter/DataReader) traffic
    /// uses a dedicated TCP transport instead of the shared UDP transport.
    /// SPDP/SEDP discovery traffic is unaffected and always uses UDP; the
    /// resulting TCP locator is carried in the normal SPDP announcement so
    /// peers can match against it. Requires bind_address to be set to a
    /// concrete, reachable address (TCP cannot advertise a wildcard address).
    enabled: bool = false,

    /// Concrete IPv4 or unbracketed IPv6 address to bind and advertise when enabled.
    bind_address: []const u8 = "",

    /// When true, attempt to reuse an existing connection to a remote host even if
    /// the locator port differs from the currently connected port. This is unsafe
    /// when multiple participants share one host, so it is opt-in.
    reuse_connection_by_host: bool = false,

    /// TCP_NODELAY on every connection, so the OS sends each frame at once
    /// rather than holding a short one back while earlier bytes are
    /// unacknowledged (Nagle's algorithm). Each RTPS message is whole when
    /// sent, so holding it back can only delay it.
    no_delay: bool = true,

    /// Socket buffer sizes to request (bytes), for every connection. 0 = OS
    /// default, which most OSes grow with the connection's needs; a set
    /// size turns that off on Linux. macOS still resizes a connected
    /// socket's buffers, in whole segments.
    recv_buffer_size: u32 = 0,
    send_buffer_size: u32 = 0,
};

pub const UdpConfig = struct {
    enabled: bool = true,

    // ── Address family enables ────────────────────────────────────────────────
    // Families are also auto-detected per interface from assigned addresses.
    // These are hard overrides: false = never use that family even if detected.

    /// Enable IPv4 sockets and multicast.
    ipv4_enabled: bool = true,
    /// Enable IPv6 sockets and multicast.
    ipv6_enabled: bool = true,

    // ── RTPS port formula (§9.6.1.1) ─────────────────────────────────────────
    //   metatraffic_multicast_port = PB + DG * domain_id + D0
    //   metatraffic_unicast_port   = PB + DG * domain_id + PG * participant_id + D1
    //   default_multicast_port     = PB + DG * domain_id + D2
    //   default_unicast_port       = PB + DG * domain_id + PG * participant_id + D3

    /// Port Base (PB). Default per RTPS spec.
    port_base: u16 = 7400,
    /// Domain gain (DG). Default per RTPS spec.
    domain_gain: u16 = 250,
    /// Participant gain (PG). Default per RTPS spec.
    participant_gain: u16 = 2,
    /// Metatraffic multicast offset (D0). Default per RTPS spec.
    meta_multicast_offset: u16 = 0,
    /// Metatraffic unicast offset (D1). Default per RTPS spec.
    meta_unicast_offset: u16 = 10,
    /// Default multicast offset (D2). Default per RTPS spec.
    data_multicast_offset: u16 = 1,
    /// Default unicast offset (D3). Default per RTPS spec.
    data_unicast_offset: u16 = 11,

    // ── Participant ID ────────────────────────────────────────────────────────

    /// Participant ID used in the unicast port formula.
    /// null = auto-assign: derive valid range [min, max] from the formula coefficients
    /// (ensuring no port < 1024 and no port overflows u16), then try IDs sequentially
    /// until a bind succeeds. Returns error if the entire range is exhausted.
    participant_id: ?u32 = null,

    // ── Interface selection ───────────────────────────────────────────────────

    /// List of interface names ("eth0") or specific IP addresses ("192.168.1.5").
    /// Each entry creates sockets for all matching addresses on that interface/IP.
    /// For IPv6, both link-local and global unicast addresses on an interface are used.
    /// Empty = all interfaces that have at least one assigned address.
    interfaces: []const []const u8 = &.{},

    // ── Multicast ─────────────────────────────────────────────────────────────

    /// IPv4 SPDP multicast group. "" disables IPv4 multicast.
    multicast_group_v4: []const u8 = "239.255.0.1",
    /// IPv6 SPDP multicast group. "" disables IPv6 multicast.
    /// ff02::1 = link-local all-nodes (Cyclone DDS default).
    multicast_group_v6: []const u8 = "ff02::1",
    /// IP TTL / IPv6 hop limit for multicast packets.
    multicast_ttl: u8 = 1,

    // ── Port overrides ────────────────────────────────────────────────────────

    /// Override the metatraffic unicast port. null = use RTPS §9.6.1.1 formula.
    /// When set, participant ID auto-assign still runs (needed for `data_unicast_port`
    /// unless also overridden), but the formula result for the meta port is ignored.
    meta_unicast_port: ?u16 = null,
    /// Override the default unicast (user data) port. null = use RTPS formula.
    data_unicast_port: ?u16 = null,
    /// Override the metatraffic multicast port. null = use RTPS formula.
    meta_multicast_port: ?u16 = null,
    /// Override the default multicast (user data) port. null = use RTPS formula.
    data_multicast_port: ?u16 = null,

    // ── Socket binding ────────────────────────────────────────────────────────

    /// false (default) = bind each unicast socket to its interface's IP address.
    ///   Cyclone-style: one socket per interface address; locator list accurately
    ///   reflects each reachable address. Required for correct locator announcements
    ///   on multi-homed hosts.
    /// true = bind unicast sockets to 0.0.0.0 / :: (wildcard).
    ///   Simpler; all interfaces share one socket per port; locator list less precise.
    bind_wildcard: bool = false,

    // ── Initial peers ─────────────────────────────────────────────────────────

    /// List of "ip:port" strings for unicast peers that should be contacted at
    /// startup regardless of multicast discovery.  Useful when multicast is
    /// disabled or unreliable.  Each entry is parsed and added as a reader
    /// locator on the SPDP StatelessWriter during participant.start().
    initial_peers: []const []const u8 = &.{},

    // ── Misc ──────────────────────────────────────────────────────────────────

    /// Socket buffer sizes to request (bytes), for every socket the
    /// transport opens. 0 = OS default; a default receive buffer smaller than
    /// 1 MiB is grown toward it (avoiding UDP fragment drops on tiny OS
    /// defaults), and a default send buffer smaller than 64 KiB is grown to it
    /// (since on macOS and the BSDs a datagram can't exceed the send buffer).
    /// An OS that refuses a size is asked for less; one that grants less logs
    /// it, at debug. On those OSes, a send buffer set smaller bounds the
    /// datagrams sent, and writers fragment to fit.
    recv_buffer_size: u32 = 0,
    send_buffer_size: u32 = 0,

    /// How often the polling InterfaceMonitor re-enumerates interfaces (ms).
    /// 0 disables periodic re-polling entirely (interfaces are still
    /// enumerated once at startup to bind sockets, but no background thread
    /// is spawned and no further getifaddrs()-driven allocation happens) --
    /// appropriate for a static-topology embedded deployment that never
    /// expects interface changes. Ignored (forced to 0) when the
    /// interface-monitor build option is false, which selects the same
    /// startup-only behavior at compile time instead.
    interface_poll_interval_ms: u32 = 5_000,
};

pub const DiscoveryKind = enum {
    /// RTPS SPDP + SEDP built-in endpoints (default, interoperable).
    spdp,
    /// Read endpoints from a static config file; no network discovery traffic.
    static,
    /// The configured broker service only.
    broker,
};

/// `kind` is a preset; a set override wins over it (Config.resolveDiscovery).
pub const DiscoveryConfig = struct {
    kind: DiscoveryKind = .spdp,

    /// Ordinary peer seeds, with UdpConfig.initial_peers: unicast SPDP
    /// destinations, "a.b.c.d:port", e.g. "192.168.1.100:7400". Never
    /// broker addresses.
    initial_peers: []const []const u8 = &.{},

    /// Path to static peer config file. Only used when kind = .static.
    static_config_file: []const u8 = "",

    /// Ordinary SPDP/SEDP with peers. Null: the preset's.
    peer_discovery_enabled: ?bool = null,
    /// Multicast discovery traffic, not multicast user data; needs peer
    /// discovery. Null: the preset's.
    multicast_enabled: ?bool = null,

    /// Max datagrams queued on the discovery ingress context.
    ingress_pending_limit: u32 = 256,
    /// Optional cap on distinct remote participants tracked by discovery (0 = unlimited).
    max_remote_participants: u32 = 0,
    /// Optional cap on total remote discovered endpoints tracked by the participant (0 = unlimited).
    max_remote_endpoints: u32 = 0,

    broker: BrokerConfig = .{},
};

pub const BrokerTransport = enum { udp, tcp };

/// A broker service address: "udp://ADDRESS:PORT" or "tcp://ADDRESS:PORT",
/// an IPv6 address in brackets. The address and port must be concrete.
pub const BrokerAddress = struct {
    transport: BrokerTransport,
    ip: std.Io.net.IpAddress,

    pub fn parse(text: []const u8) error{InvalidValue}!BrokerAddress {
        if (text.len > BrokerConfig.max_address_len) return error.InvalidValue;
        const transport: BrokerTransport = if (std.mem.startsWith(u8, text, "udp://"))
            .udp
        else if (std.mem.startsWith(u8, text, "tcp://"))
            .tcp
        else
            return error.InvalidValue;
        const ip = std.Io.net.IpAddress.parseLiteral(text["udp://".len..]) catch return error.InvalidValue;
        if (ip.getPort() == 0) return error.InvalidValue;
        const unspecified = switch (ip) {
            .ip4 => |a| std.mem.allEqual(u8, &a.bytes, 0),
            .ip6 => |a| std.mem.allEqual(u8, &a.bytes, 0),
        };
        if (unspecified) return error.InvalidValue;
        return .{ .transport = transport, .ip = ip };
    }
};

pub const BrokerViewPolicy = enum { all, topic_candidates, topic_partition_candidates };

pub const BrokerStartupPolicy = enum { allow_degraded, require_ready };

/// Unset fields take the defaults below; zero is never valid.
pub const BrokerBootstrapConfig = struct {
    udp_payload_limit_bytes: ?u32 = null,
    tcp_sample_limit_bytes: ?u32 = null,
    attempt_timeout_ms: ?u32 = null,
    startup_timeout_ms: ?u32 = null,
    retry_min_delay_ms: ?u32 = null,
    retry_max_delay_ms: ?u32 = null,

    /// Whole bootstrap messages are unfragmented. The UDP default fits the
    /// IPv6 minimum MTU (1280) less IPv6 and UDP headers; a TCP bootstrap
    /// message is one DATA.
    pub const min_message_bytes = 512;
    pub const default_udp_payload_limit_bytes = 1232;
    pub const max_udp_payload_limit_bytes = 65507;
    pub const default_tcp_sample_limit_bytes = 65535;
    pub const max_tcp_sample_limit_bytes = 65535;
    pub const default_attempt_timeout_ms = 2_000;
    pub const default_startup_timeout_ms = 10_000;
    pub const default_retry_min_delay_ms = 250;
    pub const default_retry_max_delay_ms = 30_000;

    pub const Resolved = struct {
        udp_payload_limit_bytes: u32,
        tcp_sample_limit_bytes: u32,
        attempt_timeout_ms: u32,
        startup_timeout_ms: u32,
        retry_min_delay_ms: u32,
        retry_max_delay_ms: u32,
    };

    pub fn resolve(self: *const BrokerBootstrapConfig) error{InvalidValue}!Resolved {
        const r: Resolved = .{
            .udp_payload_limit_bytes = self.udp_payload_limit_bytes orelse default_udp_payload_limit_bytes,
            .tcp_sample_limit_bytes = self.tcp_sample_limit_bytes orelse default_tcp_sample_limit_bytes,
            .attempt_timeout_ms = self.attempt_timeout_ms orelse default_attempt_timeout_ms,
            .startup_timeout_ms = self.startup_timeout_ms orelse default_startup_timeout_ms,
            .retry_min_delay_ms = self.retry_min_delay_ms orelse default_retry_min_delay_ms,
            .retry_max_delay_ms = self.retry_max_delay_ms orelse default_retry_max_delay_ms,
        };
        if (r.udp_payload_limit_bytes < min_message_bytes or r.udp_payload_limit_bytes > max_udp_payload_limit_bytes or
            r.tcp_sample_limit_bytes < min_message_bytes or r.tcp_sample_limit_bytes > max_tcp_sample_limit_bytes or
            r.attempt_timeout_ms == 0 or r.startup_timeout_ms == 0 or r.retry_min_delay_ms == 0 or
            r.retry_min_delay_ms > r.retry_max_delay_ms) return error.InvalidValue;
        return r;
    }
};

/// One broker authority, at one or more alternative addresses.
pub const BrokerConfig = struct {
    /// Null: the preset's. Addresses alone do not enable the broker.
    enabled: ?bool = null,
    /// In order of preference.
    addresses: []const BrokerAddress = &.{},
    view: BrokerViewPolicy = .all,
    startup: BrokerStartupPolicy = .allow_degraded,
    bootstrap: BrokerBootstrapConfig = .{},

    pub const max_addresses = 16;
    pub const max_address_len = 1024;
};

/// Default QoS values for newly-created entities.
/// Individual entities can override these via the QoS APIs.
pub const QosDefaults = struct {
    reliability_kind: ReliabilityKind = .best_effort,
    durability_kind: DurabilityKind = .volatile_,
    history_kind: HistoryKind = .keep_last,
    history_depth: i32 = 1,
};

/// DDS-XTypes features a participant runs (the IDL's XTypesConfig).
pub const XTypesConfig = struct {
    /// Null runs the TypeLookup service if the library includes it
    /// (-Dtype-lookup).
    type_lookup_enabled: ?bool = null,
    /// Null reads filtered fields through the type model if the library
    /// includes it (-Ddynamic-types).
    dynamic_data_filtering: ?bool = null,

    /// Whether the participant runs the TypeLookup service, or
    /// error.Unsupported if it asks for one the library doesn't include.
    pub fn typeLookup(self: *const XTypesConfig) error{Unsupported}!bool {
        const built = @import("build_options").type_lookup;
        const want = self.type_lookup_enabled orelse return built;
        if (want and !built) return error.Unsupported;
        return want;
    }

    /// Whether filters read fields through the type model, or
    /// error.Unsupported if it is asked for in a library without it.
    pub fn dynamicData(self: *const XTypesConfig) error{Unsupported}!bool {
        const built = @import("build_options").dynamic_types;
        const want = self.dynamic_data_filtering orelse return built;
        if (want and !built) return error.Unsupported;
        return want;
    }
};

test "XTypesConfig: dynamic data filtering follows the build unless turned off, and can't be turned on without it" {
    const built = @import("build_options").dynamic_types;
    try std.testing.expectEqual(built, try (XTypesConfig{}).dynamicData());
    try std.testing.expectEqual(false, try (XTypesConfig{ .dynamic_data_filtering = false }).dynamicData());
    if (built)
        try std.testing.expectEqual(true, try (XTypesConfig{ .dynamic_data_filtering = true }).dynamicData())
    else
        try std.testing.expectError(error.Unsupported, (XTypesConfig{ .dynamic_data_filtering = true }).dynamicData());
}

test "XTypesConfig: the TypeLookup service follows the build unless turned off, and can't be turned on without it" {
    const built = @import("build_options").type_lookup;
    try std.testing.expectEqual(built, try (XTypesConfig{}).typeLookup());
    try std.testing.expectEqual(false, try (XTypesConfig{ .type_lookup_enabled = false }).typeLookup());
    if (built)
        try std.testing.expectEqual(true, try (XTypesConfig{ .type_lookup_enabled = true }).typeLookup())
    else
        try std.testing.expectError(error.Unsupported, (XTypesConfig{ .type_lookup_enabled = true }).typeLookup());
}

/// The RTPS wire trace (`src/trace.zig`). Used only in a `-Dwire-trace`
/// build; otherwise validated and ignored.
pub const TraceConfig = struct {
    /// Where events go: nowhere, stderr, stdout or a file.
    sink: TraceSink = .none,
    scope: TraceScope = .all,
    format: TraceFormat = .text,
    filter_mode: TraceFilterMode = .exclude,
    /// The GUID prefixes `filter_mode` applies to.
    filter_participants: []const [12]u8 = &.{},
};

pub const TraceSink = union(enum) {
    none,
    stderr,
    stdout,
    /// A file path, owned by the config.
    file: []const u8,
};

pub const TraceScope = enum { all, discovery, user };
pub const TraceFormat = enum { text, ndjson };
pub const TraceFilterMode = enum { exclude, include };

// ── Minimal QoS kind enums (full types will live in qos/policy.zig) ──────────

pub const ReliabilityKind = enum(u8) {
    best_effort = 1,
    reliable = 2,
};

pub const DurabilityKind = enum(u8) {
    volatile_ = 0,
    transient_local = 1,
    transient = 2,
    persistent = 3,
};

pub const HistoryKind = enum(u8) {
    keep_last = 0,
    keep_all = 1,
};

// ── Port formula helpers ──────────────────────────────────────────────────────

/// Compute a UDP port using the RTPS §9.6.1.1 formula.
pub fn rtpsPort(udp: *const UdpConfig, domain_id: u32, participant_id: u32, offset: u16) u16 {
    return udp.port_base +
        udp.domain_gain * @as(u16, @intCast(domain_id)) +
        udp.participant_gain * @as(u16, @intCast(participant_id)) +
        offset;
}

pub fn metatrafficMulticastPort(udp: *const UdpConfig, domain_id: u32) u16 {
    return udp.meta_multicast_port orelse
        rtpsPort(udp, domain_id, 0, udp.meta_multicast_offset);
}

pub fn metatrafficUnicastPort(udp: *const UdpConfig, domain_id: u32, participant_id: u32) u16 {
    return udp.meta_unicast_port orelse
        rtpsPort(udp, domain_id, participant_id, udp.meta_unicast_offset);
}

pub fn defaultMulticastPort(udp: *const UdpConfig, domain_id: u32) u16 {
    return udp.data_multicast_port orelse
        rtpsPort(udp, domain_id, 0, udp.data_multicast_offset);
}

pub fn defaultUnicastPort(udp: *const UdpConfig, domain_id: u32, participant_id: u32) u16 {
    return udp.data_unicast_port orelse
        rtpsPort(udp, domain_id, participant_id, udp.data_unicast_offset);
}

// ── Tests ─────────────────────────────────────────────────────────────────────

const std = @import("std");

test "RTPS port formula defaults match spec §9.6.1.1 examples" {
    const udp = UdpConfig{};
    // Domain 0, participant 0: metatraffic multicast = 7400+250*0+0 = 7400
    try std.testing.expectEqual(@as(u16, 7400), metatrafficMulticastPort(&udp, 0));
    // Domain 0, participant 0: metatraffic unicast = 7400+250*0+2*0+10 = 7410
    try std.testing.expectEqual(@as(u16, 7410), metatrafficUnicastPort(&udp, 0, 0));
    // Domain 0, participant 1: metatraffic unicast = 7400+0+2+10 = 7412
    try std.testing.expectEqual(@as(u16, 7412), metatrafficUnicastPort(&udp, 0, 1));
    // Domain 1: metatraffic multicast = 7400+250 = 7650
    try std.testing.expectEqual(@as(u16, 7650), metatrafficMulticastPort(&udp, 1));
}

test "port overrides take precedence over formula" {
    var udp = UdpConfig{};
    udp.meta_multicast_port = 9000;
    udp.meta_unicast_port = 9001;
    udp.data_multicast_port = 9002;
    udp.data_unicast_port = 9003;
    try std.testing.expectEqual(@as(u16, 9000), metatrafficMulticastPort(&udp, 0));
    try std.testing.expectEqual(@as(u16, 9001), metatrafficUnicastPort(&udp, 0, 0));
    try std.testing.expectEqual(@as(u16, 9002), defaultMulticastPort(&udp, 0));
    try std.testing.expectEqual(@as(u16, 9003), defaultUnicastPort(&udp, 0, 0));
    // Overrides are domain/participant-agnostic.
    try std.testing.expectEqual(@as(u16, 9000), metatrafficMulticastPort(&udp, 5));
    try std.testing.expectEqual(@as(u16, 9001), metatrafficUnicastPort(&udp, 5, 3));
}

test "single-port collapse: all four overrides equal" {
    var udp = UdpConfig{};
    udp.meta_multicast_port = 7400;
    udp.meta_unicast_port = 7400;
    udp.data_multicast_port = 7400;
    udp.data_unicast_port = 7400;
    try std.testing.expectEqual(@as(u16, 7400), metatrafficMulticastPort(&udp, 0));
    try std.testing.expectEqual(@as(u16, 7400), metatrafficUnicastPort(&udp, 0, 0));
    try std.testing.expectEqual(@as(u16, 7400), defaultMulticastPort(&udp, 0));
    try std.testing.expectEqual(@as(u16, 7400), defaultUnicastPort(&udp, 0, 0));
}

test "discovery presets resolve, and an override wins over its preset" {
    var cfg = Config{};
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = true, .multicast = true, .broker = false }, try cfg.resolveDiscovery());

    cfg.discovery.multicast_enabled = false;
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = true, .multicast = false, .broker = false }, try cfg.resolveDiscovery());

    const addresses = [_]BrokerAddress{try BrokerAddress.parse("udp://192.0.2.1:7400")};
    cfg = .{};
    cfg.discovery.kind = .broker;
    cfg.discovery.broker.addresses = &addresses;
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = false, .multicast = false, .broker = true }, try cfg.resolveDiscovery());
    // Coexistence: the BROKER preset with peer discovery, or SPDP with the broker.
    cfg.discovery.peer_discovery_enabled = true;
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = true, .multicast = false, .broker = true }, try cfg.resolveDiscovery());
    cfg.discovery.kind = .spdp;
    cfg.discovery.peer_discovery_enabled = null;
    try std.testing.expect(!(try cfg.resolveDiscovery()).broker);
    cfg.discovery.broker.enabled = true;
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = true, .multicast = true, .broker = true }, try cfg.resolveDiscovery());

    // All remote discovery off is valid.
    cfg = .{};
    cfg.discovery.peer_discovery_enabled = false;
    cfg.discovery.multicast_enabled = false;
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = false, .multicast = false, .broker = false }, try cfg.resolveDiscovery());

    cfg = .{};
    cfg.discovery.kind = .static;
    try std.testing.expectEqual(ResolvedDiscovery{ .peer_discovery = false, .multicast = false, .broker = false, .static = true }, try cfg.resolveDiscovery());
}

test "discovery combinations that cannot be honored are invalid" {
    const addresses = [_]BrokerAddress{try BrokerAddress.parse("tcp://192.0.2.1:7400")};
    const seeds = [_][]const u8{"192.0.2.2:7410"};
    const Case = struct { cfg: Config };
    var cases: [9]Case = @splat(.{ .cfg = .{} });
    // Multicast without peer discovery.
    cases[0].cfg.discovery.peer_discovery_enabled = false;
    // The BROKER preset without an address.
    cases[1].cfg.discovery.kind = .broker;
    // The broker enabled without an address.
    cases[2].cfg.discovery.broker.enabled = true;
    // Seeds with peer discovery off, from either list.
    cases[3].cfg.discovery.kind = .broker;
    cases[3].cfg.discovery.broker.addresses = &addresses;
    cases[3].cfg.discovery.initial_peers = &seeds;
    cases[4].cfg.discovery.kind = .broker;
    cases[4].cfg.discovery.broker.addresses = &addresses;
    cases[4].cfg.transport.udp.initial_peers = &seeds;
    // STATIC with any dynamic control.
    cases[5].cfg.discovery.kind = .static;
    cases[5].cfg.discovery.broker.enabled = false;
    // A bootstrap value out of range.
    cases[6].cfg.discovery.broker.bootstrap.attempt_timeout_ms = 0;
    // STATIC runs no peer discovery either: seeds from either list.
    cases[7].cfg.discovery.kind = .static;
    cases[7].cfg.discovery.initial_peers = &seeds;
    cases[8].cfg.discovery.kind = .static;
    cases[8].cfg.transport.udp.initial_peers = &seeds;
    for (&cases, 0..) |*c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try std.testing.expectError(error.InvalidValue, c.cfg.resolveDiscovery());
    }

    var too_many: [BrokerConfig.max_addresses + 1]BrokerAddress = @splat(addresses[0]);
    var cfg = Config{};
    cfg.discovery.broker.addresses = &too_many;
    try std.testing.expectError(error.InvalidValue, cfg.resolveDiscovery());
    cfg.discovery.broker.addresses = too_many[0..BrokerConfig.max_addresses];
    _ = try cfg.resolveDiscovery();
    cfg.discovery.kind = .static;
    cfg.discovery.broker.bootstrap.retry_min_delay_ms = 0;
    try std.testing.expectError(error.InvalidValue, cfg.resolveDiscovery());
}

test "a broker address names its transport and a concrete address and port" {
    const v4 = try BrokerAddress.parse("udp://192.0.2.1:7400");
    try std.testing.expectEqual(BrokerTransport.udp, v4.transport);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 1 }, &v4.ip.ip4.bytes);
    try std.testing.expectEqual(@as(u16, 7400), v4.ip.getPort());
    const v6 = try BrokerAddress.parse("tcp://[2001:db8::1]:7500");
    try std.testing.expectEqual(BrokerTransport.tcp, v6.transport);
    try std.testing.expectEqual(@as(u8, 0x20), v6.ip.ip6.bytes[0]);
    try std.testing.expectEqual(@as(u16, 7500), v6.ip.getPort());

    for ([_][]const u8{
        "192.0.2.1:7400", // no transport
        "shm://192.0.2.1:7400",
        "udp://192.0.2.1", // no port
        "udp://192.0.2.1:0",
        "udp://192.0.2.1:70000",
        "udp://0.0.0.0:7400", // unspecified
        "tcp://[::]:7400",
        "tcp://2001:db8::1:7400", // IPv6 without brackets
        "udp://broker.example:7400", // names are not resolved
        "udp://",
    }) |text| {
        errdefer std.debug.print("accepted {s}\n", .{text});
        try std.testing.expectError(error.InvalidValue, BrokerAddress.parse(text));
    }
    var long: [BrokerConfig.max_address_len + 1]u8 = @splat('1');
    @memcpy(long[0.."udp://".len], "udp://");
    try std.testing.expectError(error.InvalidValue, BrokerAddress.parse(&long));
}

test "broker bootstrap values default, and refuse zero, out-of-range limits and inverted retry delays" {
    const defaults = try (BrokerBootstrapConfig{}).resolve();
    try std.testing.expectEqual(@as(u32, 1232), defaults.udp_payload_limit_bytes);
    try std.testing.expectEqual(@as(u32, 65535), defaults.tcp_sample_limit_bytes);
    try std.testing.expectEqual(@as(u32, 2000), defaults.attempt_timeout_ms);
    try std.testing.expectEqual(@as(u32, 10000), defaults.startup_timeout_ms);
    try std.testing.expectEqual(@as(u32, 250), defaults.retry_min_delay_ms);
    try std.testing.expectEqual(@as(u32, 30000), defaults.retry_max_delay_ms);

    const set = try (BrokerBootstrapConfig{ .udp_payload_limit_bytes = 512, .tcp_sample_limit_bytes = 65535, .retry_min_delay_ms = 5, .retry_max_delay_ms = 5 }).resolve();
    try std.testing.expectEqual(@as(u32, 512), set.udp_payload_limit_bytes);
    try std.testing.expectEqual(@as(u32, 5), set.retry_max_delay_ms);

    for ([_]BrokerBootstrapConfig{
        .{ .udp_payload_limit_bytes = 0 },
        .{ .udp_payload_limit_bytes = 511 },
        .{ .udp_payload_limit_bytes = 65508 },
        .{ .tcp_sample_limit_bytes = 511 },
        .{ .tcp_sample_limit_bytes = 65536 },
        .{ .attempt_timeout_ms = 0 },
        .{ .startup_timeout_ms = 0 },
        .{ .retry_min_delay_ms = 0 },
        .{ .retry_max_delay_ms = 0 },
        .{ .retry_min_delay_ms = 31_000 },
    }, 0..) |b, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try std.testing.expectError(error.InvalidValue, b.resolve());
    }
}
