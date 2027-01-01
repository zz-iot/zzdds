//! Adapter between generated zzdds extension IDL config types and the internal
//! runtime configuration schema.

const std = @import("std");
const DDS = @import("zzdds_generated").DDS;
const ext = @import("zzdds_ext_generated").zzdds;
const schema = @import("schema.zig");

pub const DomainParticipantConfig = ext.DomainParticipantConfig;

pub fn toRuntimeConfig(allocator: std.mem.Allocator, cfg: *const ext.DomainParticipantConfig) !schema.Config {
    var runtime = schema.Config{};
    // Zero non-empty string defaults BEFORE errdefer so deinitRuntimeConfig
    // won't call free() on read-only literals if we fail early.
    runtime.transport.udp.multicast_group_v4 = "";
    runtime.transport.udp.multicast_group_v6 = "";
    errdefer deinitRuntimeConfig(allocator, &runtime);

    runtime.domain.id = cfg.domain.id;
    // Assign sequentially so that errdefer sees each duped string as it lands.
    if (cfg.domain.tag.len > schema.DomainConfig.max_tag_len) return error.InvalidValue;
    runtime.domain.tag = try dupeString(allocator, cfg.domain.tag);
    runtime.participant.name = try dupeString(allocator, cfg.participant.name);
    runtime.participant.lease_duration_ms = cfg.participant.lease_duration_ms;
    runtime.participant.announcement_period_ms = cfg.participant.announcement_period_ms;
    runtime.participant.initial_burst_extra_count = cfg.participant.initial_burst_extra_count;
    runtime.participant.initial_burst_period_ms = cfg.participant.initial_burst_period_ms;
    runtime.participant.unicast_reply_on_discovery = cfg.participant.unicast_reply_on_discovery;
    runtime.participant.guid_strategy = toGuidStrategy(cfg.participant.guid_strategy);
    runtime.transport.udp = try toUdpConfig(allocator, &cfg.transport.udp);
    runtime.transport.tcp.enabled = cfg.transport.tcp.enabled;
    runtime.transport.tcp.bind_address = try dupeString(allocator, cfg.transport.tcp.bind_address);
    runtime.transport.tcp.reuse_connection_by_host = cfg.transport.tcp.reuse_connection_by_host;
    runtime.transport.tcp.no_delay = cfg.transport.tcp.no_delay;
    runtime.transport.tcp.recv_buffer_size = cfg.transport.tcp.recv_buffer_size;
    runtime.transport.tcp.send_buffer_size = cfg.transport.tcp.send_buffer_size;
    runtime.transport.shmem.enabled = cfg.transport.shmem.enabled;
    runtime.transport.shmem.lanes = cfg.transport.shmem.lanes;
    runtime.transport.shmem.lane_bytes = cfg.transport.shmem.lane_bytes;
    runtime.transport.shmem.directory = try dupeString(allocator, cfg.transport.shmem.directory);
    runtime.transport.shmem.sweep_interval_ms = cfg.transport.shmem.sweep_interval_ms;
    runtime.transport.shmem.payloads = cfg.transport.shmem.payloads;
    runtime.transport.shmem.inline_below = cfg.transport.shmem.inline_below;
    runtime.transport.shmem.segment_extent_bytes = cfg.transport.shmem.segment_extent_bytes;
    runtime.transport.shmem.segment_max_bytes = cfg.transport.shmem.segment_max_bytes;
    runtime.transport.shmem.reader_quota_bytes = cfg.transport.shmem.reader_quota_bytes;
    runtime.transport.shmem.readers = cfg.transport.shmem.readers;
    runtime.rtps.fragment_size = cfg.rtps.fragment_size;
    runtime.rtps.reassembly_max_samples = cfg.rtps.reassembly_max_samples;
    runtime.rtps.reassembly_max_bytes = cfg.rtps.reassembly_max_bytes;
    runtime.discovery.kind = toDiscoveryKind(cfg.discovery.kind);
    runtime.discovery.initial_peers = try stringSeqSlice(allocator, &cfg.discovery.initial_peers);
    runtime.discovery.static_config_file = try dupeString(allocator, cfg.discovery.static_config_file);
    runtime.discovery.peer_discovery_enabled = cfg.discovery.peer_discovery_enabled;
    runtime.discovery.multicast_enabled = cfg.discovery.multicast_enabled;
    runtime.discovery.broker = try toBrokerConfig(allocator, &cfg.discovery.broker);
    // Writer/reader creation (participant.zig's HistoryCache sizing) reads
    // this back as `@bitCast(qos.history.depth)` into a u32 -- a non-positive
    // signed depth reinterprets as a huge unsigned limit, silently disabling
    // KEEP_LAST eviction instead of erroring, so reject it here at the config
    // boundary rather than let a bad TOML value reach a live entity.
    if (cfg.qos.history_depth <= 0) return error.InvalidValue;
    runtime.qos = .{
        .reliability_kind = toReliabilityKind(cfg.qos.reliability_kind),
        .durability_kind = toDurabilityKind(cfg.qos.durability_kind),
        .history_kind = toHistoryKind(cfg.qos.history_kind),
        .history_depth = cfg.qos.history_depth,
    };
    runtime.trace = try toTraceConfig(allocator, &cfg.trace);
    runtime.xtypes.type_lookup_enabled = cfg.xtypes.type_lookup_enabled;
    runtime.xtypes.dynamic_data_filtering = cfg.xtypes.dynamic_data_filtering;
    _ = runtime.resolveDiscovery() catch return error.InvalidValue;
    return runtime;
}

pub fn deinitRuntimeConfig(allocator: std.mem.Allocator, cfg: *schema.Config) void {
    if (cfg.domain.tag.len != 0) allocator.free(cfg.domain.tag);
    if (cfg.participant.name.len != 0) allocator.free(cfg.participant.name);
    if (cfg.transport.tcp.bind_address.len != 0) allocator.free(cfg.transport.tcp.bind_address);
    if (cfg.transport.shmem.directory.len != 0) allocator.free(cfg.transport.shmem.directory);
    if (cfg.transport.udp.multicast_group_v4.len != 0) allocator.free(cfg.transport.udp.multicast_group_v4);
    if (cfg.transport.udp.multicast_group_v6.len != 0) allocator.free(cfg.transport.udp.multicast_group_v6);
    if (cfg.transport.udp.interfaces.len != 0) freeStringSlice(allocator, cfg.transport.udp.interfaces);
    if (cfg.transport.udp.initial_peers.len != 0) freeStringSlice(allocator, cfg.transport.udp.initial_peers);
    if (cfg.discovery.initial_peers.len != 0) freeStringSlice(allocator, cfg.discovery.initial_peers);
    if (cfg.discovery.static_config_file.len != 0) allocator.free(cfg.discovery.static_config_file);
    if (cfg.discovery.broker.addresses.len != 0) allocator.free(cfg.discovery.broker.addresses);
    deinitTraceConfig(allocator, &cfg.trace);
    // Zero only the heap-owning fields so a second deinit call is safe (len == 0
    // means the guards above skip the free).  Cannot use std.mem.zeroes(schema.Config)
    // because ReliabilityKind has no tag with value 0.
    cfg.domain.tag = "";
    cfg.participant.name = "";
    cfg.transport.tcp.bind_address = "";
    cfg.transport.shmem.directory = "";
    cfg.transport.udp.multicast_group_v4 = "";
    cfg.transport.udp.multicast_group_v6 = "";
    cfg.transport.udp.interfaces = &.{};
    cfg.transport.udp.initial_peers = &.{};
    cfg.discovery.initial_peers = &.{};
    cfg.discovery.static_config_file = "";
    cfg.discovery.broker.addresses = &.{};
}

/// Addresses are parsed here, so a malformed one fails the config.
fn toBrokerConfig(allocator: std.mem.Allocator, broker: *const ext.BrokerDiscoveryConfig) !schema.BrokerConfig {
    var result: schema.BrokerConfig = .{
        .enabled = broker.enabled,
        .view = switch (broker.view) {
            .BROKER_VIEW_ALL => .all,
            .BROKER_VIEW_TOPIC_CANDIDATES => .topic_candidates,
            .BROKER_VIEW_TOPIC_PARTITION_CANDIDATES => .topic_partition_candidates,
            _ => return error.InvalidValue,
        },
        .startup = switch (broker.startup) {
            .BROKER_ALLOW_DEGRADED => .allow_degraded,
            .BROKER_REQUIRE_READY => .require_ready,
            _ => return error.InvalidValue,
        },
        .bootstrap = .{
            .udp_payload_limit_bytes = broker.bootstrap.udp_payload_limit_bytes,
            .tcp_sample_limit_bytes = broker.bootstrap.tcp_sample_limit_bytes,
            .attempt_timeout_ms = broker.bootstrap.attempt_timeout_ms,
            .startup_timeout_ms = broker.bootstrap.startup_timeout_ms,
            .retry_min_delay_ms = broker.bootstrap.retry_min_delay_ms,
            .retry_max_delay_ms = broker.bootstrap.retry_max_delay_ms,
        },
    };
    const n = broker.addresses._length;
    if (n == 0) return result;
    if (n > schema.BrokerConfig.max_addresses) return error.InvalidValue;
    const buf = broker.addresses._buffer orelse return error.NullBuffer;
    const addresses = try allocator.alloc(schema.BrokerAddress, n);
    errdefer allocator.free(addresses);
    for (buf[0..n], addresses) |item, *slot| {
        if (@intFromPtr(item) == 0) return error.NullBuffer;
        slot.* = try schema.BrokerAddress.parse(std.mem.span(item));
    }
    result.addresses = addresses;
    return result;
}

/// Validated whether or not the library traces (see the IDL's TraceConfig),
/// so a config that works in one build works in the other.
fn toTraceConfig(allocator: std.mem.Allocator, trace: *const ext.TraceConfig) !schema.TraceConfig {
    var result = schema.TraceConfig{
        .scope = switch (trace.scope) {
            .TRACE_ALL => .all,
            .TRACE_DISCOVERY => .discovery,
            .TRACE_USER => .user,
            _ => return error.InvalidValue,
        },
        .format = switch (trace.format) {
            .TRACE_TEXT => .text,
            .TRACE_NDJSON => .ndjson,
            _ => return error.InvalidValue,
        },
        .filter_mode = switch (trace.filter_mode) {
            .TRACE_EXCLUDE => .exclude,
            .TRACE_INCLUDE => .include,
            _ => return error.InvalidValue,
        },
    };
    errdefer deinitTraceConfig(allocator, &result);
    result.filter_participants = try parseGuidPrefixes(allocator, &trace.filter_participants);
    const sink = trace.sink;
    result.sink = if (sink.len == 0 or std.mem.eql(u8, sink, "none"))
        .none
    else if (std.mem.eql(u8, sink, "stderr"))
        .stderr
    else if (std.mem.eql(u8, sink, "stdout"))
        .stdout
    else
        .{ .file = try allocator.dupe(u8, sink) };
    return result;
}

fn deinitTraceConfig(allocator: std.mem.Allocator, trace: *schema.TraceConfig) void {
    switch (trace.sink) {
        .file => |path| allocator.free(path),
        else => {},
    }
    if (trace.filter_participants.len != 0) allocator.free(trace.filter_participants);
    trace.sink = .none;
    trace.filter_participants = &.{};
}

/// Each entry is a GUID prefix as 24 hex digits.
fn parseGuidPrefixes(allocator: std.mem.Allocator, seq: *const ext.StringSeq) ![]const [12]u8 {
    if (seq._length == 0) return &.{};
    const buf = seq._buffer orelse return error.NullBuffer;
    const out = try allocator.alloc([12]u8, seq._length);
    errdefer allocator.free(out);
    for (buf[0..seq._length], out) |item, *slot| {
        if (@intFromPtr(item) == 0) return error.NullBuffer;
        const hex = std.mem.span(item);
        if (hex.len != 24) return error.InvalidValue;
        _ = std.fmt.hexToBytes(slot, hex) catch return error.InvalidValue;
    }
    return out;
}

fn freeStringSlice(allocator: std.mem.Allocator, slice: []const []const u8) void {
    for (slice) |s| allocator.free(s);
    allocator.free(slice);
}

fn toUdpConfig(allocator: std.mem.Allocator, udp: *const ext.UdpConfig) !schema.UdpConfig {
    // Non-allocating fields in a struct literal; allocating fields start empty
    // so the errdefer below won't free literals on early failure.
    var result = schema.UdpConfig{
        .enabled = udp.enabled,
        .ipv4_enabled = udp.ipv4_enabled,
        .ipv6_enabled = udp.ipv6_enabled,
        .port_base = udp.port_base,
        .domain_gain = udp.domain_gain,
        .participant_gain = udp.participant_gain,
        .meta_multicast_offset = udp.meta_multicast_offset,
        .meta_unicast_offset = udp.meta_unicast_offset,
        .data_multicast_offset = udp.data_multicast_offset,
        .data_unicast_offset = udp.data_unicast_offset,
        .participant_id = udp.participant_id,
        .multicast_ttl = udp.multicast_ttl,
        .meta_unicast_port = udp.meta_unicast_port,
        .data_unicast_port = udp.data_unicast_port,
        .meta_multicast_port = udp.meta_multicast_port,
        .data_multicast_port = udp.data_multicast_port,
        .bind_wildcard = udp.bind_wildcard,
        .recv_buffer_size = udp.recv_buffer_size,
        .send_buffer_size = udp.send_buffer_size,
        .interface_poll_interval_ms = udp.interface_poll_interval_ms,
        .interfaces = &.{},
        .multicast_group_v4 = "",
        .multicast_group_v6 = "",
        .initial_peers = &.{},
    };
    errdefer {
        if (result.interfaces.len != 0) freeStringSlice(allocator, result.interfaces);
        if (result.multicast_group_v4.len != 0) allocator.free(result.multicast_group_v4);
        if (result.multicast_group_v6.len != 0) allocator.free(result.multicast_group_v6);
        if (result.initial_peers.len != 0) freeStringSlice(allocator, result.initial_peers);
    }
    result.interfaces = try stringSeqSlice(allocator, &udp.interfaces);
    result.multicast_group_v4 = try dupeString(allocator, udp.multicast_group_v4);
    result.multicast_group_v6 = try dupeString(allocator, udp.multicast_group_v6);
    result.initial_peers = try stringSeqSlice(allocator, &udp.initial_peers);
    return result;
}

fn dupeString(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0) return "";
    return allocator.dupe(u8, s);
}

fn stringSeqSlice(allocator: std.mem.Allocator, seq: *const ext.StringSeq) ![]const []const u8 {
    if (seq._length == 0) return &.{};
    const buf = seq._buffer orelse return error.NullBuffer;
    const out = try allocator.alloc([]const u8, seq._length);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (buf[0..seq._length], out) |item, *slot| {
        if (@intFromPtr(item) == 0) return error.NullBuffer;
        slot.* = try allocator.dupe(u8, std.mem.span(item));
        n += 1;
    }
    return out;
}

fn toGuidStrategy(kind: ext.GuidStrategy) schema.GuidStrategy {
    return switch (kind) {
        .GUID_SPEC_RANDOM => .spec_random,
        .GUID_HOST_BASED => .host_based,
        .GUID_FULLY_RANDOM => .fully_random,
        _ => .spec_random,
    };
}

fn toDiscoveryKind(kind: ext.DiscoveryKind) schema.DiscoveryKind {
    return switch (kind) {
        .DISCOVERY_SPDP => .spdp,
        .DISCOVERY_STATIC => .static,
        .DISCOVERY_BROKER => .broker,
        _ => .spdp,
    };
}

fn toReliabilityKind(kind: DDS.ReliabilityQosPolicyKind) schema.ReliabilityKind {
    return switch (kind) {
        .BEST_EFFORT_RELIABILITY_QOS => .best_effort,
        .RELIABLE_RELIABILITY_QOS => .reliable,
        _ => .best_effort,
    };
}

fn toDurabilityKind(kind: DDS.DurabilityQosPolicyKind) schema.DurabilityKind {
    return switch (kind) {
        .VOLATILE_DURABILITY_QOS => .volatile_,
        .TRANSIENT_LOCAL_DURABILITY_QOS => .transient_local,
        .TRANSIENT_DURABILITY_QOS => .transient,
        .PERSISTENT_DURABILITY_QOS => .persistent,
        _ => .volatile_,
    };
}

fn toHistoryKind(kind: DDS.HistoryQosPolicyKind) schema.HistoryKind {
    return switch (kind) {
        .KEEP_LAST_HISTORY_QOS => .keep_last,
        .KEEP_ALL_HISTORY_QOS => .keep_all,
        _ => .keep_last,
    };
}

// ── Reverse mapping: schema.QosDefaults -> real DDS QoS policy fields ────────
//
// Used at Topic/Publisher/Subscriber construction time to seed
// default_topic_qos/default_dw_qos/default_dr_qos from the participant's
// resolved config.qos. This is the only place a config-file QosDefaults value
// can reach a real entity: create_topic/create_datawriter/create_datareader
// always take a caller-supplied literal QoS value in this implementation
// (there is no DATAWRITER_QOS_DEFAULT-style sentinel the create call
// special-cases), so get_default_{topic,datawriter,datareader}_qos() -- which
// an application calls to fetch "the default" before overriding just the
// fields it cares about -- is what actually needs to reflect the config file.

pub fn fromReliabilityKind(kind: schema.ReliabilityKind) DDS.ReliabilityQosPolicyKind {
    return switch (kind) {
        .best_effort => .BEST_EFFORT_RELIABILITY_QOS,
        .reliable => .RELIABLE_RELIABILITY_QOS,
    };
}

pub fn fromDurabilityKind(kind: schema.DurabilityKind) DDS.DurabilityQosPolicyKind {
    return switch (kind) {
        .volatile_ => .VOLATILE_DURABILITY_QOS,
        .transient_local => .TRANSIENT_LOCAL_DURABILITY_QOS,
        .transient => .TRANSIENT_DURABILITY_QOS,
        .persistent => .PERSISTENT_DURABILITY_QOS,
    };
}

pub fn fromHistoryKind(kind: schema.HistoryKind) DDS.HistoryQosPolicyKind {
    return switch (kind) {
        .keep_last => .KEEP_LAST_HISTORY_QOS,
        .keep_all => .KEEP_ALL_HISTORY_QOS,
    };
}

/// Applies to any QoS struct with `.durability.kind`, `.reliability.kind`, and
/// `.history.{kind,depth}` fields -- DDS.TopicQos, DDS.DataWriterQos, and
/// DDS.DataReaderQos all qualify (see idl/dcps.idl); resolved via Zig's
/// comptime duck typing rather than one copy per concrete type.
pub fn applyQosDefaults(qos: anytype, defaults: *const schema.QosDefaults) void {
    qos.durability.kind = fromDurabilityKind(defaults.durability_kind);
    qos.reliability.kind = fromReliabilityKind(defaults.reliability_kind);
    qos.history.kind = fromHistoryKind(defaults.history_kind);
    qos.history.depth = defaults.history_depth;
}

test "generated DomainParticipantConfig defaults convert to runtime defaults" {
    const generated = ext.DomainParticipantConfig.default();
    var runtime = try toRuntimeConfig(std.testing.allocator, &generated);
    defer deinitRuntimeConfig(std.testing.allocator, &runtime);
    try std.testing.expectEqualDeep(schema.Config{}, runtime);
}

test "generated DomainParticipantConfig adapter maps overrides" {
    var generated = ext.DomainParticipantConfig.default();
    generated.domain.id = 42;
    generated.domain.tag = "production";
    generated.participant.guid_strategy = .GUID_HOST_BASED;
    generated.participant.initial_burst_extra_count = 0;
    generated.participant.initial_burst_period_ms = 50;
    generated.participant.unicast_reply_on_discovery = false;
    generated.discovery.kind = .DISCOVERY_STATIC;
    generated.qos.reliability_kind = .RELIABLE_RELIABILITY_QOS;
    generated.qos.history_depth = 8;

    var runtime = try toRuntimeConfig(std.testing.allocator, &generated);
    defer deinitRuntimeConfig(std.testing.allocator, &runtime);
    try std.testing.expectEqual(@as(u32, 42), runtime.domain.id);
    try std.testing.expectEqualStrings("production", runtime.domain.tag);
    try std.testing.expectEqual(schema.GuidStrategy.host_based, runtime.participant.guid_strategy);
    try std.testing.expectEqual(@as(u32, 0), runtime.participant.initial_burst_extra_count);
    try std.testing.expectEqual(@as(u32, 50), runtime.participant.initial_burst_period_ms);
    try std.testing.expectEqual(false, runtime.participant.unicast_reply_on_discovery);
    try std.testing.expectEqual(schema.DiscoveryKind.static, runtime.discovery.kind);
    try std.testing.expectEqual(schema.ReliabilityKind.reliable, runtime.qos.reliability_kind);
    try std.testing.expectEqual(@as(i32, 8), runtime.qos.history_depth);
}

test "generated DomainParticipantConfig adapter maps the shared-memory config" {
    var generated = ext.DomainParticipantConfig.default();
    try std.testing.expect(!generated.transport.shmem.enabled);
    generated.transport.shmem.enabled = true;
    generated.transport.shmem.lanes = 4;
    generated.transport.shmem.lane_bytes = 1 << 20;
    generated.transport.shmem.directory = "/run/user/1000/zzdds";
    generated.transport.shmem.sweep_interval_ms = 0;
    generated.transport.shmem.payloads = false;
    generated.transport.shmem.inline_below = 8192;
    generated.transport.shmem.segment_extent_bytes = 2 << 20;
    generated.transport.shmem.segment_max_bytes = 64 << 20;
    generated.transport.shmem.reader_quota_bytes = 16 << 20;
    generated.transport.shmem.readers = 8;

    var runtime = try toRuntimeConfig(std.testing.allocator, &generated);
    defer deinitRuntimeConfig(std.testing.allocator, &runtime);
    const shmem = runtime.transport.shmem;
    try std.testing.expect(shmem.enabled);
    try std.testing.expectEqual(@as(u32, 4), shmem.lanes);
    try std.testing.expectEqual(@as(u32, 1 << 20), shmem.lane_bytes);
    try std.testing.expectEqualStrings("/run/user/1000/zzdds", shmem.directory);
    try std.testing.expectEqual(@as(u32, 0), shmem.sweep_interval_ms);
    try std.testing.expect(!shmem.payloads);
    try std.testing.expectEqual(@as(u32, 8192), shmem.inline_below);
    try std.testing.expectEqual(@as(u32, 2 << 20), shmem.segment_extent_bytes);
    try std.testing.expectEqual(@as(u32, 64 << 20), shmem.segment_max_bytes);
    try std.testing.expectEqual(@as(u32, 16 << 20), shmem.reader_quota_bytes);
    try std.testing.expectEqual(@as(u32, 8), shmem.readers);
    // Its own copy, freed with the rest.
    try std.testing.expect(shmem.directory.ptr != generated.transport.shmem.directory.ptr);
}

test "generated DomainParticipantConfig adapter maps the trace config" {
    var generated = ext.DomainParticipantConfig.default();
    generated.trace.scope = .TRACE_DISCOVERY;
    generated.trace.format = .TRACE_NDJSON;
    generated.trace.filter_mode = .TRACE_INCLUDE;
    var prefixes = [_][*:0]const u8{ "0102030405060708090a0b0c", "AABBCCDDEEFF001122334455" };
    const borrowed = ext.StringSeq{ ._maximum = 2, ._length = 2, ._buffer = @ptrCast(&prefixes), ._release = false };
    const saved_filter = generated.trace.filter_participants;
    generated.trace.filter_participants = borrowed;
    defer generated.trace.filter_participants = saved_filter;
    const saved_sink = generated.trace.sink;
    defer generated.trace.sink = saved_sink;

    for ([_]struct { []const u8, schema.TraceSink }{
        .{ "none", .none },
        .{ "", .none },
        .{ "stderr", .stderr },
        .{ "stdout", .stdout },
        .{ "logs/trace.txt", .{ .file = "logs/trace.txt" } },
    }) |case| {
        generated.trace.sink = case[0];
        var runtime = try toRuntimeConfig(std.testing.allocator, &generated);
        defer deinitRuntimeConfig(std.testing.allocator, &runtime);
        try std.testing.expectEqualDeep(case[1], runtime.trace.sink);
        try std.testing.expectEqual(schema.TraceScope.discovery, runtime.trace.scope);
        try std.testing.expectEqual(schema.TraceFormat.ndjson, runtime.trace.format);
        try std.testing.expectEqual(schema.TraceFilterMode.include, runtime.trace.filter_mode);
        try std.testing.expectEqual(@as(usize, 2), runtime.trace.filter_participants.len);
        try std.testing.expectEqual([12]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, runtime.trace.filter_participants[0]);
        try std.testing.expectEqual(@as(u8, 0xAA), runtime.trace.filter_participants[1][0]);
    }
}

test "generated DomainParticipantConfig adapter rejects a malformed trace filter prefix" {
    var generated = ext.DomainParticipantConfig.default();
    const saved = generated.trace.filter_participants;
    defer generated.trace.filter_participants = saved;
    for ([_][*:0]const u8{ "0102", "0102030405060708090a0b0g", "0102030405060708090a0b0c0d" }) |bad| {
        var one = [_][*:0]const u8{bad};
        generated.trace.filter_participants = .{ ._maximum = 1, ._length = 1, ._buffer = @ptrCast(&one), ._release = false };
        try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));
    }
}

test "generated DomainParticipantConfig adapter rejects a domain tag over 256 bytes" {
    var generated = ext.DomainParticipantConfig.default();
    const longest: [256]u8 = @splat('t');
    generated.domain.tag = &longest;
    var runtime = try toRuntimeConfig(std.testing.allocator, &generated);
    defer deinitRuntimeConfig(std.testing.allocator, &runtime);
    try std.testing.expectEqual(@as(usize, 256), runtime.domain.tag.len);

    const too_long: [257]u8 = @splat('t');
    generated.domain.tag = &too_long;
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));
}

test "generated DomainParticipantConfig adapter rejects non-positive history_depth" {
    // A negative depth fits fine in the schema's i32 field (unlike e.g. an
    // out-of-range port_base, which a natural integer-width overflow already
    // rejects at the TOML-decode layer), so this needs its own explicit
    // check here -- before it reaches a downstream @bitCast to u32 in
    // participant.zig/reader.zig, which would turn -1 into a ~4-billion
    // history limit and silently disable KEEP_LAST eviction.
    var generated = ext.DomainParticipantConfig.default();
    generated.qos.history_depth = -1;
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));

    generated.qos.history_depth = 0;
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));
}

test "generated DomainParticipantConfig adapter maps the discovery overrides and broker config" {
    var generated = ext.DomainParticipantConfig.default();
    var addresses = [_][*:0]const u8{ "tcp://192.0.2.1:7400", "udp://[2001:db8::1]:7401" };
    const saved = generated.discovery.broker.addresses;
    defer generated.discovery.broker.addresses = saved;
    generated.discovery.broker.addresses = .{ ._maximum = 2, ._length = 2, ._buffer = @ptrCast(&addresses), ._release = false };
    generated.discovery.kind = .DISCOVERY_BROKER;
    generated.discovery.peer_discovery_enabled = true;
    generated.discovery.multicast_enabled = false;
    generated.discovery.broker.view = .BROKER_VIEW_TOPIC_PARTITION_CANDIDATES;
    generated.discovery.broker.startup = .BROKER_REQUIRE_READY;
    generated.discovery.broker.bootstrap.attempt_timeout_ms = 500;
    generated.xtypes.type_lookup_enabled = false;
    generated.xtypes.dynamic_data_filtering = false;
    var runtime = try toRuntimeConfig(std.testing.allocator, &generated);
    defer deinitRuntimeConfig(std.testing.allocator, &runtime);
    const d = &runtime.discovery;
    try std.testing.expectEqual(schema.DiscoveryKind.broker, d.kind);
    try std.testing.expectEqual(@as(?bool, true), d.peer_discovery_enabled);
    try std.testing.expectEqual(@as(?bool, false), d.multicast_enabled);
    try std.testing.expectEqual(@as(?bool, null), d.broker.enabled);
    try std.testing.expectEqual(@as(?bool, false), runtime.xtypes.type_lookup_enabled);
    try std.testing.expectEqual(@as(?bool, false), runtime.xtypes.dynamic_data_filtering);
    try std.testing.expectEqual(@as(usize, 2), d.broker.addresses.len);
    try std.testing.expectEqual(schema.BrokerTransport.tcp, d.broker.addresses[0].transport);
    try std.testing.expectEqual(schema.BrokerTransport.udp, d.broker.addresses[1].transport);
    try std.testing.expectEqual(@as(u16, 7401), d.broker.addresses[1].ip.getPort());
    try std.testing.expectEqual(schema.BrokerViewPolicy.topic_partition_candidates, d.broker.view);
    try std.testing.expectEqual(schema.BrokerStartupPolicy.require_ready, d.broker.startup);
    try std.testing.expectEqual(@as(?u32, 500), d.broker.bootstrap.attempt_timeout_ms);
    try std.testing.expectEqual(@as(?u32, null), d.broker.bootstrap.retry_min_delay_ms);
    try std.testing.expectEqual(schema.ResolvedDiscovery{ .peer_discovery = true, .multicast = false, .broker = true }, try runtime.resolveDiscovery());
}

test "generated DomainParticipantConfig adapter rejects a malformed broker address, too many, and discovery it cannot resolve" {
    var generated = ext.DomainParticipantConfig.default();
    const saved = generated.discovery.broker.addresses;
    defer generated.discovery.broker.addresses = saved;
    var bad = [_][*:0]const u8{ "udp://192.0.2.1:7400", "udp://192.0.2.1" };
    generated.discovery.broker.addresses = .{ ._maximum = 2, ._length = 2, ._buffer = @ptrCast(&bad), ._release = false };
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));

    var many: [schema.BrokerConfig.max_addresses + 1][*:0]const u8 = @splat("udp://192.0.2.1:7400");
    generated.discovery.broker.addresses = .{ ._maximum = many.len, ._length = many.len, ._buffer = @ptrCast(&many), ._release = false };
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));

    // The BROKER preset needs an address.
    generated.discovery.broker.addresses = saved;
    generated.discovery.kind = .DISCOVERY_BROKER;
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));

    generated.discovery.kind = .DISCOVERY_SPDP;
    generated.discovery.broker.view = @fromBackingInt(@intCast(7));
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));
    generated.discovery.broker.view = .BROKER_VIEW_ALL;
    generated.discovery.broker.startup = @fromBackingInt(@intCast(7));
    try std.testing.expectError(error.InvalidValue, toRuntimeConfig(std.testing.allocator, &generated));
}
