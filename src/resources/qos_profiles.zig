//! Shared OMG-aligned endpoint QoS policy model, single-base profile
//! inheritance, validation, provenance tracking, and DDS QoS conversion.
//!
//! Independent of any authoring syntax (TOML, XML, JSON) or experiment
//! orchestration so `zzdds.resources.authoring`, `zzest`, and future
//! DDS-XML/JSON importers share one source of truth for QoS semantics.
const std = @import("std");
const DDS = @import("zzdds_generated").DDS;

/// Encoding selected for one endpoint; this does not transcode serialized samples.
pub const DataRepresentation = enum {
    XCDR1,
    XCDR2,

    pub fn capability(self: DataRepresentation) u32 {
        return switch (self) {
            .XCDR1 => 1,
            .XCDR2 => 2,
        };
    }

    pub fn ddsValue(self: DataRepresentation) i16 {
        return switch (self) {
            .XCDR1 => 0,
            .XCDR2 => 2,
        };
    }
};

/// Finite, pointer-free endpoint QoS model aligned with OMG DDS policy/enum
/// meanings (defaulting to BEST_EFFORT, VOLATILE, KEEP_LAST depth 1, XCDR1).
pub const EndpointQos = struct {
    reliability: DDS.ReliabilityQosPolicyKind = .BEST_EFFORT_RELIABILITY_QOS,
    durability: DDS.DurabilityQosPolicyKind = .VOLATILE_DURABILITY_QOS,
    history_kind: DDS.HistoryQosPolicyKind = .KEEP_LAST_HISTORY_QOS,
    data_representation: DataRepresentation = .XCDR1,
    history_depth: i32 = 1,
    max_samples: i32 = 32,
    max_instances: i32 = 1,
    max_samples_per_instance: i32 = 32,

    pub fn invalidFieldEnum(q: EndpointQos) ?Field {
        switch (q.reliability) {
            .BEST_EFFORT_RELIABILITY_QOS, .RELIABLE_RELIABILITY_QOS => {},
            else => return .reliability,
        }
        switch (q.durability) {
            .VOLATILE_DURABILITY_QOS, .TRANSIENT_LOCAL_DURABILITY_QOS => {},
            else => return .durability,
        }
        switch (q.history_kind) {
            .KEEP_LAST_HISTORY_QOS, .KEEP_ALL_HISTORY_QOS => {},
            else => return .history_kind,
        }
        if (q.history_depth <= 0) return .history_depth;
        if (q.max_samples <= 0) return .max_samples;
        if (q.max_instances <= 0) return .max_instances;
        if (q.max_samples_per_instance <= 0) return .max_samples_per_instance;
        if (q.history_kind == .KEEP_LAST_HISTORY_QOS and q.history_depth > q.max_samples_per_instance)
            return .history_depth;
        if (q.max_samples_per_instance > q.max_samples) return .max_samples_per_instance;
        if (q.max_instances > q.max_samples) return .max_instances;
        return null;
    }

    pub fn invalidField(q: EndpointQos) ?[]const u8 {
        return if (q.invalidFieldEnum()) |f| f.name() else null;
    }

    pub fn validate(q: EndpointQos) error{InvalidQos}!void {
        if (q.invalidFieldEnum() != null) return error.InvalidQos;
    }

    /// Applies validated scalar policies to a `DDS.DataWriterQos` or
    /// `DDS.DataReaderQos`. Callers must validate `q` beforehand (e.g. via
    /// `validate()` or `Library.resolveEndpoint`). Unmodeled QoS fields on
    /// `out` (such as `reliability.max_blocking_time`) are left untouched;
    /// start from `defaultDataWriterQos()` (or `DDS.DataReaderQos{}`) to seed
    /// DDS defaults such as the 100 ms writer blocking timeout.
    pub fn apply(q: EndpointQos, out: anytype) void {
        std.debug.assert(q.invalidFieldEnum() == null);
        out.reliability.kind = q.reliability;
        out.durability.kind = q.durability;
        out.history = .{ .kind = q.history_kind, .depth = q.history_depth };
        out.resource_limits = .{
            .max_samples = q.max_samples,
            .max_instances = q.max_instances,
            .max_samples_per_instance = q.max_samples_per_instance,
        };
    }

    /// Populates `out.data_representation` using caller-owned `rep_buf`.
    /// `rep_buf` must outlive use of `out`, and `out.data_representation.value`
    /// must not hold an unfreed owned buffer (`_release == true`).
    /// When built without XTypes (`data_representation` absent from `out`),
    /// `XCDR1` succeeds as a no-op and `XCDR2` returns `UnsupportedRepresentation`.
    pub fn applyRepresentation(q: EndpointQos, out: anytype, rep_buf: *[1]i16) error{UnsupportedRepresentation}!void {
        if (comptime @hasField(@TypeOf(out.*), "data_representation")) {
            std.debug.assert(!out.data_representation.value._release or out.data_representation.value._buffer == null);
            rep_buf[0] = q.data_representation.ddsValue();
            out.data_representation.value = .{
                ._maximum = 1,
                ._length = 1,
                ._buffer = rep_buf,
                ._release = false,
            };
        } else {
            if (q.data_representation != .XCDR1) return error.UnsupportedRepresentation;
        }
    }
};

/// Returns a `DDS.DataWriterQos` seeded with the DDS 1.4 §2.2.3.12 default
/// 100 ms `reliability.max_blocking_time` so `RELIABLE` + `KEEP_ALL` writers
/// wait for reader ACKs when history limits fill.
pub fn defaultDataWriterQos() DDS.DataWriterQos {
    return .{
        .reliability = .{ .max_blocking_time = .{ .sec = 0, .nanosec = 100 * std.time.ns_per_ms } },
    };
}

/// Canonical field order preserved for stable provenance reporting.
pub const Field = enum {
    reliability,
    history_depth,
    max_samples,
    max_instances,
    max_samples_per_instance,
    data_representation,
    durability,
    history_kind,

    pub fn name(self: Field) []const u8 {
        return @tagName(self);
    }
};

pub const fields = std.enums.values(Field);

/// Presence-aware endpoint QoS overlay: `null` means omitted (inherit from
/// base/default), while a non-null value is explicitly authored.
pub const EndpointQosOverlay = struct {
    reliability: ?DDS.ReliabilityQosPolicyKind = null,
    history_depth: ?i32 = null,
    max_samples: ?i32 = null,
    max_instances: ?i32 = null,
    max_samples_per_instance: ?i32 = null,
    data_representation: ?DataRepresentation = null,
    durability: ?DDS.DurabilityQosPolicyKind = null,
    history_kind: ?DDS.HistoryQosPolicyKind = null,
};

pub const Profile = struct {
    name: []const u8,
    base: ?[]const u8 = null,
    writer_qos: EndpointQosOverlay = .{},
    reader_qos: EndpointQosOverlay = .{},
};

pub const Role = enum { writer, reader };

pub const Limits = struct {
    max_profiles: usize = 1024,
    max_name_bytes: usize = 128,
    /// Total profiles allowed in an inheritance chain (1 = standalone profile
    /// with no `base`, 0 = no profiles permitted).
    max_chain_depth: usize = 64,
};

pub const Winner = struct {
    source: Source = .default,

    pub const Source = union(enum) {
        default,
        /// Index into `Library.profiles`.
        profile: usize,
        endpoint,
        override,
    };
};

pub const ResolvedEndpoint = struct {
    qos: EndpointQos,
    winners: [fields.len]Winner,

    pub fn winner(self: *const ResolvedEndpoint, field: Field) Winner {
        return self.winners[@backingInt(field)];
    }
};

pub const ErrorDetail = struct {
    /// Index into `Library.profiles` when validation fails on a profile.
    profile_index: ?usize = null,
    /// Failing QoS field when `error.InvalidQos` is returned.
    field: ?Field = null,
    /// Winning source of `field` when `error.InvalidQos` is returned.
    winner: Winner.Source = .default,
};

pub const InitError = std.mem.Allocator.Error || error{
    ResourceLimit,
    InvalidName,
    DuplicateName,
    UnknownProfile,
    ProfileCycle,
};

pub const ResolveError = error{
    UnknownProfile,
    InvalidQos,
};

/// Validated, immutable single-base QoS profile library. Borrows `profiles`
/// for its lifetime and pre-validates names, uniqueness, references, cycles,
/// and inheritance depth (including unused profiles) iteratively with O(1) stack.
pub const Library = struct {
    profiles: []const Profile,
    parents: []?usize,

    pub fn init(
        alloc: std.mem.Allocator,
        profiles: []const Profile,
        limits: Limits,
        detail: ?*ErrorDetail,
    ) InitError!Library {
        if (detail) |d| d.* = .{};
        if (profiles.len > limits.max_profiles) return error.ResourceLimit;
        if (profiles.len > 0 and limits.max_chain_depth == 0) return error.ResourceLimit;

        const parents = try alloc.alloc(?usize, profiles.len);
        errdefer alloc.free(parents);
        @memset(parents, null);

        for (profiles, 0..) |p, i| {
            if (p.name.len == 0 or p.name.len > limits.max_name_bytes or std.mem.indexOfScalar(u8, p.name, 0) != null) {
                if (detail) |d| d.profile_index = i;
                return error.InvalidName;
            }
            for (profiles[0..i]) |previous| {
                if (std.mem.eql(u8, previous.name, p.name)) {
                    if (detail) |d| d.profile_index = i;
                    return error.DuplicateName;
                }
            }
        }

        for (profiles, 0..) |p, i| {
            if (p.base) |base| {
                parents[i] = findInSlice(profiles, base) orelse {
                    if (detail) |d| d.profile_index = i;
                    return error.UnknownProfile;
                };
            }
        }

        // Iterative cycle + exact height check: guarantees cycles of any length
        // (including length == max_chain_depth) report ProfileCycle, and depth
        // overflow always attributes the offending derived profile regardless
        // of declaration order.
        const visited = try alloc.alloc(u8, profiles.len);
        defer alloc.free(visited);
        @memset(visited, 0);
        const heights = try alloc.alloc(usize, profiles.len);
        defer alloc.free(heights);
        @memset(heights, 0);
        const path = try alloc.alloc(usize, profiles.len);
        defer alloc.free(path);

        for (0..profiles.len) |start| {
            if (visited[start] == 2) continue;
            var path_len: usize = 0;
            var cur: ?usize = start;
            var base_height: usize = 0;
            while (cur) |node| {
                if (visited[node] == 1) {
                    if (detail) |d| d.profile_index = node;
                    return error.ProfileCycle;
                }
                if (visited[node] == 2) {
                    base_height = heights[node];
                    break;
                }
                visited[node] = 1;
                path[path_len] = node;
                path_len += 1;
                cur = parents[node];
            }
            var h = base_height;
            var k = path_len;
            while (k > 0) {
                k -= 1;
                const node = path[k];
                h += 1;
                heights[node] = h;
                visited[node] = 2;
                if (h > limits.max_chain_depth) {
                    if (detail) |d| d.profile_index = node;
                    return error.ResourceLimit;
                }
            }
        }

        return .{ .profiles = profiles, .parents = parents };
    }

    pub fn deinit(self: *Library, alloc: std.mem.Allocator) void {
        alloc.free(self.parents);
        self.* = undefined;
    }

    pub fn find(self: *const Library, name: []const u8) ?usize {
        return findInSlice(self.profiles, name);
    }

    /// Resolves effective endpoint QoS in precedence order (later overrides earlier):
    ///   `EndpointQos` defaults -> base chain -> derived profile -> `endpoint_override` -> `extra_override`.
    pub fn resolveEndpoint(
        self: *const Library,
        role: Role,
        profile_ref: ?[]const u8,
        endpoint_override: EndpointQosOverlay,
        extra_override: ?EndpointQosOverlay,
        detail: ?*ErrorDetail,
    ) ResolveError!ResolvedEndpoint {
        if (detail) |d| d.* = .{};
        var qos: EndpointQos = .{};
        var winners: [fields.len]Winner = @splat(.{});
        if (profile_ref) |ref| {
            const idx = self.find(ref) orelse return error.UnknownProfile;
            self.applyProfileChain(idx, role, &qos, &winners);
        }
        applyOverlay(endpoint_override, .endpoint, &qos, &winners, false);
        if (extra_override) |extra| applyOverlay(extra, .override, &qos, &winners, false);
        if (qos.invalidFieldEnum()) |field| {
            if (detail) |d| {
                d.field = field;
                d.winner = winners[@backingInt(field)].source;
                if (d.winner == .profile) d.profile_index = d.winner.profile;
            }
            return error.InvalidQos;
        }
        return .{ .qos = qos, .winners = winners };
    }

    /// Walks derived -> base iteratively, filling only fields not yet claimed
    /// by a more-derived profile (equivalent to base -> derived overwrites with
    /// O(1) stack and zero allocation).
    fn applyProfileChain(
        self: *const Library,
        start_idx: usize,
        role: Role,
        qos: *EndpointQos,
        winners: *[fields.len]Winner,
    ) void {
        var cur: ?usize = start_idx;
        while (cur) |idx| {
            const p = self.profiles[idx];
            const overlay = switch (role) {
                .writer => p.writer_qos,
                .reader => p.reader_qos,
            };
            applyOverlay(overlay, .{ .profile = idx }, qos, winners, true);
            cur = self.parents[idx];
        }
    }

    fn applyOverlay(
        overlay: EndpointQosOverlay,
        source: Winner.Source,
        qos: *EndpointQos,
        winners: *[fields.len]Winner,
        fill_unset_only: bool,
    ) void {
        inline for (fields, 0..) |field, i| {
            if (@field(overlay, field.name())) |v| {
                if (!fill_unset_only or winners[i].source == .default) {
                    @field(qos, field.name()) = v;
                    winners[i] = .{ .source = source };
                }
            }
        }
    }
};

fn findInSlice(profiles: []const Profile, name: []const u8) ?usize {
    for (profiles, 0..) |p, i| {
        if (std.mem.eql(u8, p.name, name)) return i;
    }
    return null;
}

// ── Unit tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "qos_profiles: single-base inheritance, endpoint and CLI overrides, provenance, and DDS apply" {
    try testing.expectEqual(@as(u32, 1), DataRepresentation.XCDR1.capability());
    try testing.expectEqual(@as(u32, 2), DataRepresentation.XCDR2.capability());

    const profiles = [_]Profile{
        .{
            .name = "Discovery::Base",
            .writer_qos = .{
                .reliability = .RELIABLE_RELIABILITY_QOS,
                .durability = .TRANSIENT_LOCAL_DURABILITY_QOS,
                .history_kind = .KEEP_LAST_HISTORY_QOS,
                .history_depth = 8,
                .max_samples = 64,
                .max_samples_per_instance = 64,
            },
            .reader_qos = .{
                .reliability = .RELIABLE_RELIABILITY_QOS,
                .durability = .TRANSIENT_LOCAL_DURABILITY_QOS,
                .data_representation = .XCDR2,
            },
        },
        .{
            .name = "Discovery::Derived",
            .base = "Discovery::Base",
            .writer_qos = .{
                .history_depth = 4,
                .data_representation = .XCDR2,
            },
            .reader_qos = .{
                .durability = .VOLATILE_DURABILITY_QOS,
            },
        },
    };
    var detail: ErrorDetail = .{};
    var lib = try Library.init(testing.allocator, &profiles, .{}, &detail);
    defer lib.deinit(testing.allocator);

    const w = try lib.resolveEndpoint(
        .writer,
        "Discovery::Derived",
        .{ .history_depth = 2 },
        .{ .durability = .VOLATILE_DURABILITY_QOS },
        &detail,
    );
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, w.qos.reliability);
    try testing.expectEqual(DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS, w.qos.durability);
    try testing.expectEqual(DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS, w.qos.history_kind);
    try testing.expectEqual(@as(i32, 2), w.qos.history_depth);
    try testing.expectEqual(@as(i32, 64), w.qos.max_samples);
    try testing.expectEqual(DataRepresentation.XCDR2, w.qos.data_representation);
    try testing.expectEqual(Winner.Source{ .profile = 0 }, w.winner(.reliability).source);
    try testing.expectEqual(Winner.Source{ .profile = 1 }, w.winner(.data_representation).source);
    try testing.expectEqual(Winner.Source.endpoint, w.winner(.history_depth).source);
    try testing.expectEqual(Winner.Source.override, w.winner(.durability).source);
    try testing.expectEqual(Winner.Source.default, w.winner(.max_instances).source);

    var dw_qos = defaultDataWriterQos();
    var w_rep: [1]i16 = undefined;
    w.qos.apply(&dw_qos);
    if (comptime @hasField(DDS.DataWriterQos, "data_representation")) {
        try w.qos.applyRepresentation(&dw_qos, &w_rep);
        try testing.expectEqual(@as(i16, 2), w_rep[0]);
    } else {
        try testing.expectError(error.UnsupportedRepresentation, w.qos.applyRepresentation(&dw_qos, &w_rep));
    }
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, dw_qos.reliability.kind);
    try testing.expectEqual(@as(u32, 100 * std.time.ns_per_ms), dw_qos.reliability.max_blocking_time.nanosec);
    try testing.expectEqual(DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS, dw_qos.durability.kind);
    try testing.expectEqual(DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS, dw_qos.history.kind);
    try testing.expectEqual(@as(i32, 2), dw_qos.history.depth);
    try testing.expectEqual(@as(i32, 64), dw_qos.resource_limits.max_samples);

    // XCDR1 representation and non-XTypes struct (lacking `data_representation`) handling.
    const xcdr1_qos: EndpointQos = .{};
    var xcdr1_dw = defaultDataWriterQos();
    var xcdr1_rep: [1]i16 = undefined;
    if (comptime @hasField(DDS.DataWriterQos, "data_representation")) {
        try xcdr1_qos.applyRepresentation(&xcdr1_dw, &xcdr1_rep);
        try testing.expectEqual(@as(i16, 0), xcdr1_rep[0]);
    } else {
        try xcdr1_qos.applyRepresentation(&xcdr1_dw, &xcdr1_rep);
    }
    var no_xtypes: struct {} = .{};
    var dummy_rep: [1]i16 = undefined;
    try xcdr1_qos.applyRepresentation(&no_xtypes, &dummy_rep);
    try testing.expectError(error.UnsupportedRepresentation, w.qos.applyRepresentation(&no_xtypes, &dummy_rep));

    const r = try lib.resolveEndpoint(.reader, "Discovery::Derived", .{}, null, &detail);
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, r.qos.reliability);
    try testing.expectEqual(DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS, r.qos.durability);
    try testing.expectEqual(DataRepresentation.XCDR2, r.qos.data_representation);
    try testing.expectEqual(@as(i32, 1), r.qos.history_depth);
    try testing.expectEqual(Winner.Source{ .profile = 0 }, r.winner(.reliability).source);
    try testing.expectEqual(Winner.Source{ .profile = 1 }, r.winner(.durability).source);

    var dr_qos: DDS.DataReaderQos = .{};
    var r_rep: [1]i16 = undefined;
    r.qos.apply(&dr_qos);
    if (comptime @hasField(DDS.DataReaderQos, "data_representation")) {
        try r.qos.applyRepresentation(&dr_qos, &r_rep);
        try testing.expectEqual(@as(i16, 2), r_rep[0]);
    } else {
        try testing.expectError(error.UnsupportedRepresentation, r.qos.applyRepresentation(&dr_qos, &r_rep));
    }
    try testing.expectEqual(DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS, dr_qos.reliability.kind);
    try testing.expectEqual(DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS, dr_qos.durability.kind);
    try testing.expectEqual(DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS, dr_qos.history.kind);
    try testing.expectEqual(@as(i32, 1), dr_qos.history.depth);
}

test "qos_profiles: KEEP_ALL does not constrain history_depth against max_samples_per_instance" {
    var lib = try Library.init(testing.allocator, &.{}, .{}, null);
    defer lib.deinit(testing.allocator);

    const keep_all = try lib.resolveEndpoint(.writer, null, .{
        .history_kind = .KEEP_ALL_HISTORY_QOS,
        .history_depth = 100,
        .max_samples = 16,
        .max_samples_per_instance = 8,
    }, null, null);
    try testing.expectEqual(DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS, keep_all.qos.history_kind);
    try testing.expectEqual(@as(i32, 100), keep_all.qos.history_depth);

    var detail: ErrorDetail = .{};
    try testing.expectError(error.InvalidQos, lib.resolveEndpoint(.writer, null, .{
        .history_kind = .KEEP_LAST_HISTORY_QOS,
        .history_depth = 100,
        .max_samples = 16,
        .max_samples_per_instance = 8,
    }, null, &detail));
    try testing.expectEqual(Field.history_depth, detail.field.?);
    try testing.expectEqual(Winner.Source.endpoint, detail.winner);

    // Override-caused InvalidQos and default-attributed InvalidQos.
    try testing.expectError(error.InvalidQos, lib.resolveEndpoint(.writer, null, .{}, .{ .history_depth = 0 }, &detail));
    try testing.expectEqual(Field.history_depth, detail.field.?);
    try testing.expectEqual(Winner.Source.override, detail.winner);

    try testing.expectError(error.InvalidQos, lib.resolveEndpoint(.writer, null, .{ .max_samples = 4 }, null, &detail));
    try testing.expectEqual(Field.max_samples_per_instance, detail.field.?);
    try testing.expectEqual(Winner.Source.default, detail.winner);
}

test "qos_profiles: rejects unsupported durability, invalid enums, bad names, cycles, and depth overflow" {
    var detail: ErrorDetail = .{};
    const bad_profiles = [_]Profile{
        .{ .name = "Transient", .writer_qos = .{ .durability = .TRANSIENT_DURABILITY_QOS } },
    };
    var lib = try Library.init(testing.allocator, &bad_profiles, .{}, &detail);
    defer lib.deinit(testing.allocator);

    try testing.expectError(error.InvalidQos, lib.resolveEndpoint(.writer, "Transient", .{}, null, &detail));
    try testing.expectEqual(Field.durability, detail.field.?);
    try testing.expectEqual(@as(?usize, 0), detail.profile_index);
    try testing.expectEqual(Winner.Source{ .profile = 0 }, detail.winner);

    try testing.expectError(error.UnknownProfile, lib.resolveEndpoint(.writer, "Missing", .{}, null, &detail));

    const bad_rel: EndpointQos = .{ .reliability = @fromBackingInt(@intCast(99)) };
    try testing.expectEqualStrings("reliability", bad_rel.invalidField().?);
    const bad_hist: EndpointQos = .{ .history_kind = @fromBackingInt(@intCast(99)) };
    try testing.expectEqualStrings("history_kind", bad_hist.invalidField().?);
    const zero_depth: EndpointQos = .{ .history_depth = 0 };
    try testing.expectError(error.InvalidQos, zero_depth.validate());
    const zero_samples: EndpointQos = .{ .max_samples = 0 };
    try testing.expectEqualStrings("max_samples", zero_samples.invalidField().?);
    const zero_inst: EndpointQos = .{ .max_instances = 0 };
    try testing.expectEqualStrings("max_instances", zero_inst.invalidField().?);
    const zero_spi: EndpointQos = .{ .max_samples_per_instance = 0 };
    try testing.expectEqualStrings("max_samples_per_instance", zero_spi.invalidField().?);
    const bad_max_inst: EndpointQos = .{ .max_samples = 4, .max_instances = 8, .max_samples_per_instance = 4 };
    try testing.expectEqualStrings("max_instances", bad_max_inst.invalidField().?);
    const bad_max_spi: EndpointQos = .{ .max_samples = 4, .max_samples_per_instance = 8 };
    try testing.expectEqualStrings("max_samples_per_instance", bad_max_spi.invalidField().?);

    // Invalid / too-long / NUL / duplicate / missing-base names.
    try testing.expectError(error.InvalidName, Library.init(testing.allocator, &.{.{ .name = "" }}, .{}, &detail));
    try testing.expectEqual(@as(?usize, 0), detail.profile_index);
    try testing.expectError(error.InvalidName, Library.init(testing.allocator, &.{.{ .name = "a\x00b" }}, .{}, &detail));
    try testing.expectError(error.InvalidName, Library.init(testing.allocator, &.{.{ .name = "longname" }}, .{ .max_name_bytes = 4 }, &detail));
    try testing.expectError(error.DuplicateName, Library.init(testing.allocator, &.{ .{ .name = "a" }, .{ .name = "a" } }, .{}, &detail));
    try testing.expectEqual(@as(?usize, 1), detail.profile_index);
    try testing.expectError(error.UnknownProfile, Library.init(testing.allocator, &.{.{ .name = "a", .base = "nope" }}, .{}, &detail));
    try testing.expectEqual(@as(?usize, 0), detail.profile_index);

    // Cycles of length >= max_chain_depth and lasso tails must still classify as ProfileCycle.
    try testing.expectError(error.ProfileCycle, Library.init(testing.allocator, &.{
        .{ .name = "a", .base = "a" },
    }, .{ .max_chain_depth = 1 }, &detail));
    try testing.expectEqual(@as(?usize, 0), detail.profile_index);
    try testing.expectError(error.ProfileCycle, Library.init(testing.allocator, &.{
        .{ .name = "a", .base = "b" },
        .{ .name = "b", .base = "a" },
    }, .{ .max_chain_depth = 2 }, &detail));
    try testing.expectError(error.ProfileCycle, Library.init(testing.allocator, &.{
        .{ .name = "a", .base = "b" },
        .{ .name = "b", .base = "c" },
        .{ .name = "c", .base = "a" },
    }, .{ .max_chain_depth = 2 }, &detail));
    try testing.expectError(error.ProfileCycle, Library.init(testing.allocator, &.{
        .{ .name = "a", .base = "b" },
        .{ .name = "b", .base = "c" },
        .{ .name = "c", .base = "b" },
    }, .{ .max_chain_depth = 2 }, &detail));

    // Depth overflow attributes the offending derived profile ("c") regardless
    // of whether ancestors appear before or after it.
    try testing.expectError(error.ResourceLimit, Library.init(testing.allocator, &.{
        .{ .name = "a" },
        .{ .name = "b", .base = "a" },
        .{ .name = "c", .base = "b" },
    }, .{ .max_chain_depth = 2 }, &detail));
    try testing.expectEqual(@as(?usize, 2), detail.profile_index);

    try testing.expectError(error.ResourceLimit, Library.init(testing.allocator, &.{
        .{ .name = "c", .base = "b" },
        .{ .name = "b", .base = "a" },
        .{ .name = "a" },
    }, .{ .max_chain_depth = 2 }, &detail));
    try testing.expectEqual(@as(?usize, 0), detail.profile_index);

    // max_chain_depth == 0 rejects any profile with no single base blamed.
    try testing.expectError(error.ResourceLimit, Library.init(testing.allocator, &.{.{ .name = "a" }}, .{ .max_chain_depth = 0 }, &detail));
    try testing.expectEqual(@as(?usize, null), detail.profile_index);

    try testing.expectError(error.ResourceLimit, Library.init(testing.allocator, &.{
        .{ .name = "a" },
        .{ .name = "b" },
    }, .{ .max_profiles = 1 }, &detail));
}

test "qos_profiles: Library.init releases partial allocations on OOM" {
    const Run = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const profiles = [_]Profile{
                .{ .name = "Base", .writer_qos = .{ .reliability = .RELIABLE_RELIABILITY_QOS } },
                .{ .name = "Derived", .base = "Base", .writer_qos = .{ .durability = .TRANSIENT_LOCAL_DURABILITY_QOS } },
            };
            var lib = try Library.init(alloc, &profiles, .{}, null);
            defer lib.deinit(alloc);
            _ = try lib.resolveEndpoint(.writer, "Derived", .{}, null, null);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}
