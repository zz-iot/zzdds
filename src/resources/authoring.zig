//! Strict authored resource records -> concrete shared builder plans.
const std = @import("std");
const rt = @import("zidl_bindings");
comptime {
    if (!@hasDecl(rt, "authoring")) @compileError("resource authoring requires zidl v0.3.23 or newer");
}
const generic = rt.authoring;
const schema = @import("resource_authoring_generated");
const toml = @import("../config/toml.zig");
const R = @import("root.zig");
const QP = @import("qos_profiles.zig");

pub const Diagnostic = struct {
    phase: enum { syntax, decode, resolve } = .syntax,
    detail: generic.Diagnostic = .{},
};

pub const Origin = struct {
    participant: []const u8,
    endpoint: []const u8,
    reader: bool,
    field: []const u8,
    source_file: []const u8,
    location: ?generic.Location,
    profile: ?[]const u8,
};

pub const Resolved = struct {
    arena: std.heap.ArenaAllocator,
    plan: R.Plan,
    origins: []const Origin,
    source_name: []const u8,
    skipped: []const generic.Skipped,

    pub fn deinit(self: *@This()) void {
        self.plan.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Parsed = struct {
    decoded: generic.Decoded(schema.ResourceDocument),
    source_name: []const u8,

    pub fn deinit(self: *@This()) void {
        self.decoded.deinit();
        self.* = undefined;
    }

    pub fn resolve(self: *const @This(), alloc: std.mem.Allocator, limits: R.Limits, diag: *Diagnostic) !Resolved {
        diag.* = .{ .phase = .resolve };
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        var ctx = Resolver{ .a = arena.allocator(), .parsed = self, .diag = diag, .limits = limits };
        const doc = self.decoded.value;
        if (doc.schema_version != 1) return ctx.fail(error.UnsupportedSchema, &.{"schema_version"});
        const raw_profiles = elements(doc.profiles);
        var count: usize = 1;
        count = std.math.add(usize, count, raw_profiles.len) catch return ctx.fail(error.ResourceLimit, &.{});
        for (elements(doc.participants)) |p| {
            count = std.math.add(usize, count, 1) catch return ctx.fail(error.ResourceLimit, &.{});
            inline for (.{ "types", "topics", "publishers", "subscribers", "writers", "readers" }) |field| {
                count = std.math.add(usize, count, elements(@field(p, field)).len) catch return ctx.fail(error.ResourceLimit, &.{});
            }
        }
        if (count > limits.max_resources) return ctx.fail(error.ResourceLimit, &.{});

        const profiles = try alloc.alloc(QP.Profile, raw_profiles.len);
        defer alloc.free(profiles);
        for (raw_profiles, profiles, 0..) |p, *out, i| {
            const key = try ctx.segment(&.{"profiles"}, p.name, i);
            out.* = .{
                .name = p.name,
                .base = p.base,
                .writer_qos = try ctx.toOverlay(p.writer_qos, &.{ "profiles", key, "writer_qos" }),
                .reader_qos = try ctx.toOverlay(p.reader_qos, &.{ "profiles", key, "reader_qos" }),
            };
        }
        var qp_detail: QP.ErrorDetail = .{};
        var lib = QP.Library.init(alloc, profiles, .{
            .max_profiles = limits.max_resources,
            .max_name_bytes = limits.max_name_bytes,
            .max_chain_depth = 64,
        }, &qp_detail) catch |err| {
            if (err == error.OutOfMemory) return err;
            const idx = qp_detail.profile_index orelse return ctx.fail(err, &.{"profiles"});
            return switch (err) {
                error.InvalidName, error.DuplicateName => ctx.fail(err, &.{"profiles"}),
                else => blk: {
                    const key = try ctx.segment(&.{"profiles"}, raw_profiles[idx].name, idx);
                    break :blk ctx.fail(err, &.{ "profiles", key, "base" });
                },
            };
        };
        defer lib.deinit(alloc);
        ctx.lib = &lib;

        const participants = try ctx.a.alloc(R.Participant, elements(doc.participants).len);
        if (participants.len > limits.max_resources) return ctx.fail(error.ResourceLimit, &.{"participants"});
        for (elements(doc.participants), participants, 0..) |p, *out, i| {
            const key = try ctx.segment(&.{"participants"}, p.name, i);
            const prefix = &[_][]const u8{ "participants", key };
            const domain = p.domain_id orelse return ctx.fail(error.MissingDomain, prefix);
            const types = try ctx.a.alloc(R.Type, elements(p.types).len);
            for (elements(p.types), types) |t, *dest| dest.* = .{ .name = t.name };
            const topics = try ctx.a.alloc(R.Topic, elements(p.topics).len);
            for (elements(p.topics), topics, 0..) |t, *dest, n| {
                if (!hasName(types, t.type_ref)) {
                    const tk = try ctx.segment(&.{ "participants", key, "topics" }, t.name, n);
                    return ctx.fail(error.UnknownReference, &.{ "participants", key, "topics", tk, "type_ref" });
                }
                dest.* = .{ .name = t.name, .topic_name = t.topic_name, .type_ref = t.type_ref };
            }
            const pubs = try ctx.a.alloc(R.Container, elements(p.publishers).len);
            for (elements(p.publishers), pubs) |c, *dest| dest.* = .{ .name = c.name };
            const subs = try ctx.a.alloc(R.Container, elements(p.subscribers).len);
            for (elements(p.subscribers), subs) |c, *dest| dest.* = .{ .name = c.name };
            out.* = .{
                .name = p.name,
                .domain_id = domain,
                .types = types,
                .topics = topics,
                .publishers = pubs,
                .subscribers = subs,
                .writers = try ctx.endpoints(key, p.name, elements(p.writers), pubs, topics, false),
                .readers = try ctx.endpoints(key, p.name, elements(p.readers), subs, topics, true),
            };
        }
        const origins = try ctx.origins.toOwnedSlice(ctx.a);
        const source_name = try ctx.a.dupe(u8, self.source_name);
        const skipped = try ctx.a.dupe(generic.Skipped, self.decoded.skipped);
        for (skipped) |*item| {
            item.path = try copyPath(ctx.a, item.path);
            item.input_path = try copyPath(ctx.a, item.input_path);
        }
        // Plan deep-copies the concrete graph. Parsed records can be freed next.
        const plan = R.Plan.resolve(alloc, .{ .name = doc.name, .participants = participants }, .{
            .max_resources = limits.max_resources - raw_profiles.len,
            .max_name_bytes = limits.max_name_bytes,
        }) catch |err| return ctx.fail(err, &.{});
        return .{ .arena = arena, .plan = plan, .origins = origins, .source_name = source_name, .skipped = skipped };
    }
};

pub fn parse(alloc: std.mem.Allocator, source_name: []const u8, bytes: []const u8, diag: *Diagnostic) !Parsed {
    diag.* = .{};
    var syntax_diag: toml.Diagnostic = .{};
    var document = toml.parseOwned(alloc, bytes, &syntax_diag, .{}) catch |err| {
        diag.detail.code = err;
        diag.detail.location = .{ .offset = syntax_diag.location.offset, .line = syntax_diag.location.line, .column = syntax_diag.location.column };
        return err;
    };
    defer document.deinit();
    diag.phase = .decode;
    var decoded = try schema.ResourceDocument.decodeToml(alloc, document.table, .{ .named_field = "name", .conditional_members = true }, &diag.detail);
    errdefer decoded.deinit();
    const name = try decoded.arena.allocator().dupe(u8, source_name);
    return .{ .decoded = decoded, .source_name = name };
}

fn copyPath(alloc: std.mem.Allocator, path: []const []const u8) ![]const []const u8 {
    const result = try alloc.alloc([]const u8, path.len);
    for (path, result) |part, *out| out.* = try alloc.dupe(u8, part);
    return result;
}

fn elements(seq: anytype) []const rt.SeqElem(@TypeOf(seq)) {
    return if (seq._buffer) |buf| buf[0..seq._length] else &.{};
}

fn hasName(items: anytype, name: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item.name, name)) return true;
    return false;
}

const Resolver = struct {
    a: std.mem.Allocator,
    parsed: *const Parsed,
    diag: *Diagnostic,
    limits: R.Limits,
    lib: *const QP.Library = undefined,
    origins: std.ArrayList(Origin) = .empty,

    fn fail(ctx: *@This(), err: anyerror, path: []const []const u8) anyerror {
        ctx.diag.detail.code = err;
        ctx.diag.detail.path_len = 0;
        var n = path.len;
        while (true) {
            if (ctx.parsed.decoded.source(path[0..n])) |loc| {
                ctx.diag.detail.location = loc;
                break;
            }
            if (n == 0) break;
            n -= 1;
        }
        for (path, 0..) |part, i| {
            if (i != 0) ctx.appendDiagnostic(".");
            ctx.appendDiagnostic(part);
        }
        return err;
    }

    fn appendDiagnostic(ctx: *@This(), text: []const u8) void {
        const d = &ctx.diag.detail;
        const n = @min(text.len, d.path.len - d.path_len);
        @memcpy(d.path[d.path_len..][0..n], text[0..n]);
        d.path_len += n;
        if (n != text.len) d.path_truncated = true;
    }

    fn segment(ctx: *@This(), prefix: []const []const u8, name: []const u8, i: usize) ![]const u8 {
        return if (ctx.parsed.decoded.collectionIsNamed(prefix)) name else try std.fmt.allocPrint(ctx.a, "{d}", .{i});
    }

    fn toOverlay(ctx: *@This(), value: schema.ResourceQos, prefix: []const []const u8) !QP.EndpointQosOverlay {
        var out: QP.EndpointQosOverlay = .{};
        if (value.reliability) |v| {
            out.reliability = switch (v) {
                .BEST_EFFORT_RELIABILITY_QOS => .BEST_EFFORT_RELIABILITY_QOS,
                .RELIABLE_RELIABILITY_QOS => .RELIABLE_RELIABILITY_QOS,
                else => return ctx.fail(error.InvalidEnum, prefix),
            };
        }
        if (value.durability) |v| {
            out.durability = switch (v) {
                .VOLATILE_DURABILITY_QOS => .VOLATILE_DURABILITY_QOS,
                .TRANSIENT_LOCAL_DURABILITY_QOS => .TRANSIENT_LOCAL_DURABILITY_QOS,
                else => return ctx.fail(error.InvalidEnum, prefix),
            };
        }
        if (value.history_kind) |v| {
            out.history_kind = switch (v) {
                .KEEP_LAST_HISTORY_QOS => .KEEP_LAST_HISTORY_QOS,
                .KEEP_ALL_HISTORY_QOS => .KEEP_ALL_HISTORY_QOS,
                else => return ctx.fail(error.InvalidEnum, prefix),
            };
        }
        if (value.data_representation) |v| {
            out.data_representation = switch (v) {
                .XCDR1 => .XCDR1,
                .XCDR2 => .XCDR2,
                else => return ctx.fail(error.InvalidEnum, prefix),
            };
        }
        out.history_depth = value.history_depth;
        out.max_samples = value.max_samples;
        out.max_instances = value.max_instances;
        out.max_samples_per_instance = value.max_samples_per_instance;
        return out;
    }

    fn winnerLocation(
        ctx: *@This(),
        source: QP.Winner.Source,
        field: QP.Field,
        pk: []const u8,
        kind: []const u8,
        ek: []const u8,
        reader: bool,
    ) !?generic.Location {
        return switch (source) {
            .default, .override => null,
            .endpoint => ctx.parsed.decoded.source(&.{ "participants", pk, kind, ek, "qos", field.name() }),
            .profile => |p_idx| blk: {
                const p_key = try ctx.segment(&.{"profiles"}, ctx.lib.profiles[p_idx].name, p_idx);
                break :blk ctx.parsed.decoded.source(&.{ "profiles", p_key, if (reader) "reader_qos" else "writer_qos", field.name() });
            },
        };
    }

    fn endpoints(
        ctx: *@This(),
        pk: []const u8,
        participant: []const u8,
        authored: []const schema.ResourceEndpoint,
        containers: []const R.Container,
        topics: []const R.Topic,
        reader: bool,
    ) ![]R.Endpoint {
        const result = try ctx.a.alloc(R.Endpoint, authored.len);
        const kind = if (reader) "readers" else "writers";
        const role: QP.Role = if (reader) .reader else .writer;
        for (authored, result, 0..) |e, *out, i| {
            const key = try ctx.segment(&.{ "participants", pk, kind }, e.name, i);
            if (!hasName(containers, e.container_ref)) return ctx.fail(error.UnknownReference, &.{ "participants", pk, kind, key, "container_ref" });
            if (!hasName(topics, e.topic_ref)) return ctx.fail(error.UnknownReference, &.{ "participants", pk, kind, key, "topic_ref" });

            const endpoint_overlay = try ctx.toOverlay(e.qos, &.{ "participants", pk, kind, key, "qos" });
            var detail: QP.ErrorDetail = .{};
            const resolved = ctx.lib.resolveEndpoint(role, e.profile_ref, endpoint_overlay, null, &detail) catch |err| switch (err) {
                error.UnknownProfile => return ctx.fail(error.UnknownProfile, &.{ "participants", pk, kind, key, "profile_ref" }),
                error.InvalidQos => {
                    const f = detail.field.?;
                    const failure = ctx.fail(error.InvalidQos, &.{ "participants", pk, kind, key, "qos", f.name() });
                    if (try ctx.winnerLocation(detail.winner, f, pk, kind, key, reader)) |loc| ctx.diag.detail.location = loc;
                    return failure;
                },
            };

            out.* = .{ .name = e.name, .container_ref = e.container_ref, .topic_ref = e.topic_ref, .qos = resolved.qos };
            for (QP.fields, resolved.winners) |field, winner| {
                const profile_name: ?[]const u8 = switch (winner.source) {
                    .profile => |p_idx| try ctx.a.dupe(u8, ctx.lib.profiles[p_idx].name),
                    else => null,
                };
                try ctx.origins.append(ctx.a, .{
                    .participant = try ctx.a.dupe(u8, participant),
                    .endpoint = try ctx.a.dupe(u8, e.name),
                    .reader = reader,
                    .field = field.name(),
                    .source_file = try ctx.a.dupe(u8, ctx.parsed.source_name),
                    .location = try ctx.winnerLocation(winner.source, field, pk, kind, key, reader),
                    .profile = profile_name,
                });
            }
        }
        return result;
    }
};
