//! Tests for the C-ABI TypeSupport registration shim.
//!
//! Verifies that zzdds_register_type_support_checked and its variants bridge a
//! C-style sample processor and field getters into the Zig TypeSupport
//! infrastructure.

const std = @import("std");
const test_domain = @import("test_domain");
const testing = std.testing;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const zidl_bindings = @import("zidl_bindings");
const ManualRuntime = @import("manual_runtime").ManualRuntime;

const c_abi_ts = zzdds.c_abi.typesupport;
const DomainParticipantImpl = zzdds.dcps.DomainParticipantImpl;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const noop_security = zzdds.noop_security.noop_security_plugins;
const nil = zzdds.dcps;

// ── C-style process_sample_from_cdr stub ─────────────────────────────────────
//
// Simulates what `zidl -b c` generates: a complete sample's key is payload
// bytes [4..8] (after the 4-byte encap header), copied into the first 4
// bytes of the hash; a key-only sample's is payload[4], tagged 0xC0 in
// hash[15] to show which kind of call it was. A sample shorter than that
// is rejected.

fn stubProcessSample(payload: [*]const u8, len: usize, key_only: c_int, hash_out: *[16]u8) callconv(.c) c_int {
    hash_out.* = std.mem.zeroes([16]u8);
    if (key_only != 0) {
        if (len < 5) return -1;
        hash_out.*[0] = payload[4];
        hash_out.*[15] = 0xC0;
        return 0;
    }
    if (len < 8) return -1;
    @memcpy(hash_out.*[0..4], payload[4..8]);
    return 0;
}

// ── Minimal fixture ───────────────────────────────────────────────────────────

const MemoryTransport = zzdds.intraprocess.MemoryTransport;
const DirectDiscovery = zzdds.intraprocess.DirectDiscovery;

pub const Fixture = struct {
    delivery: IntraProcessDelivery,
    t: *MemoryTransport,
    d: *DirectDiscovery,
    factory: *DomainParticipantFactoryImpl,
    dp: DDS.DomainParticipant,
    /// Boxed C-ABI handle for `dp` -- what a real C caller actually has
    /// (zzdds_c.h's DDS_DomainParticipant is an opaque pointer, not the
    /// native {ptr, vtable} fat pointer). zzdds_register_type_support_checked must
    /// be exercised with *this*, not `dp` directly, or the test never
    /// catches a C-ABI signature mismatch (it previously didn't: passing
    /// `dp` natively happened to typecheck against the function's old,
    /// incorrect `participant: DDS.DomainParticipant` signature, masking a
    /// real bug that crashed every actual C caller).
    dp_boxed: *anyopaque,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator) !Fixture {
        var delivery = try IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();
        const t = try delivery.newTransport();
        errdefer t.deinit();
        const d = try delivery.newDiscovery();
        errdefer d.deinit();
        const factory = try DomainParticipantFactoryImpl.init(
            alloc,
            t.transport(),
            d.toDiscovery(),
            noop_security,
            .spec_random,
            .{},
        );
        errdefer factory.deinit();
        const dp = factory.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const dp_boxed = try zidl_bindings.boxEntity(alloc, dp.ptr, &DomainParticipantImpl.views);
        return .{ .delivery = delivery, .t = t, .d = d, .factory = factory, .dp = dp, .dp_boxed = dp_boxed, .alloc = alloc };
    }

    pub fn deinit(self: *Fixture) void {
        zidl_bindings.freeEntityBox(self.alloc, self.dp_boxed);
        _ = self.factory.toDDSFactory().delete_participant(self.dp);
        self.factory.deinit();
        self.d.deinit();
        self.t.deinit();
        self.delivery.deinit();
    }

    pub fn impl(self: *Fixture) *DomainParticipantImpl {
        return @ptrCast(@alignCast(self.dp.ptr));
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

// ── zzdds_set_key_projection ─────────────────────────────────────────────────

const PROJECTED = [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x2A };

fn projectKey(ctx: ?*anyopaque, sample: [*]const u8, sample_len: usize, out: ?[*]u8, out_size: usize, out_len: *usize) callconv(.c) DDS.ReturnCode_t {
    _ = ctx;
    _ = sample;
    if (sample_len == 0) return DDS.RETCODE_ERROR;
    out_len.* = PROJECTED.len;
    if (out_size < PROJECTED.len) return DDS.RETCODE_PRECONDITION_NOT_MET;
    @memcpy(out.?[0..PROJECTED.len], &PROJECTED);
    return DDS.RETCODE_OK;
}

var released: usize = 0;
fn releaseCtx(ctx: ?*anyopaque) callconv(.c) void {
    _ = ctx;
    released += 1;
}

test "c_abi TypeSupport: zzdds_set_key_projection installs one projection per type and releases the context" {
    released = 0;
    // A reference as an endpoint holds one, which outlives the participant.
    var held: ?zzdds.KeyProjection = null;
    {
        var fx = try Fixture.init(testing.allocator);
        defer fx.deinit();
        // The type must be registered first; the context stays the caller's.
        try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, c_abi_ts.zzdds_set_key_projection(fx.dp_boxed, "KeyedType", projectKey, null, releaseCtx));
        try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, c_abi_ts.zzdds_set_key_projection(fx.dp_boxed, "KeyedType", null, null, releaseCtx));
        try testing.expectEqual(@as(usize, 0), released);

        try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "KeyedType", stubProcessSample, 1, null));
        try testing.expectEqual(DDS.RETCODE_OK, c_abi_ts.zzdds_set_key_projection(fx.dp_boxed, "KeyedType", projectKey, null, releaseCtx));
        const kp = fx.impl().type_support_registry.get("KeyedType").?.key_projection.?;
        const key = kp.project(kp.ctx, &[_]u8{ 0, 1, 0, 0, 7, 7, 7, 7 }, testing.allocator).?;
        defer testing.allocator.free(key);
        try testing.expectEqualSlices(u8, &PROJECTED, key);
        try testing.expect(kp.project(kp.ctx, &.{}, testing.allocator) == null);

        // A second one is released at once: the first is kept.
        try testing.expectEqual(DDS.RETCODE_OK, c_abi_ts.zzdds_set_key_projection(fx.dp_boxed, "KeyedType", projectKey, null, releaseCtx));
        try testing.expectEqual(@as(usize, 1), released);
        try testing.expectEqual(kp.ctx, fx.impl().type_support_registry.get("KeyedType").?.key_projection.?.ctx);

        // Registering the type again, identically, keeps its projection.
        try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "KeyedType", stubProcessSample, 1, null));
        try testing.expectEqual(kp.ctx, fx.impl().type_support_registry.get("KeyedType").?.key_projection.?.ctx);

        kp.retain();
        held = kp;
    }
    // The kept one outlives the participant while a reference is held, and
    // is released with the last.
    try testing.expectEqual(@as(usize, 1), released);
    const kp = held.?;
    const key = kp.project(kp.ctx, &[_]u8{ 0, 1, 0, 0, 7, 7, 7, 7 }, testing.allocator).?;
    testing.allocator.free(key);
    kp.release();
    try testing.expectEqual(@as(usize, 2), released);
}

test "c_abi TypeSupport: a writer and a reader take a key projection reference and release it as they are freed" {
    released = 0;
    // A deleted writer or reader is freed, releasing its reference, once no
    // runtime turn holds it. The local match queues listener turns for both,
    // and on a shared runtime one could still be running when delete_* returns
    // (seen on Windows CI). On a manual runtime, nothing runs between settle()
    // and the deletions below.
    var mr: ManualRuntime = undefined;
    mr.init();
    defer mr.deinit();
    {
        var fx = try Fixture.init(testing.allocator);
        defer fx.deinit();
        try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "KeyedType", stubProcessSample, 1, null));
        try testing.expectEqual(DDS.RETCODE_OK, c_abi_ts.zzdds_set_key_projection(fx.dp_boxed, "KeyedType", projectKey, null, releaseCtx));
        const owner = fx.impl().type_support_registry.get("KeyedType").?.key_projection.?.owner.?;
        try testing.expectEqual(@as(usize, 1), owner.refs.load(.monotonic));

        const topic = fx.dp.create_topic("KeyedTopic", "KeyedType", .{}, null, 0);
        const desc = @as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
        const publisher = fx.dp.create_publisher(.{}, null, 0);
        const subscriber = fx.dp.create_subscriber(.{}, null, 0);
        const dw = publisher.create_datawriter(topic, .{}, null, 0);
        const dr = subscriber.create_datareader(desc, .{}, null, 0);
        try testing.expect(dw.ptr != nil.nil_datawriter.ptr and dr.ptr != nil.nil_datareader.ptr);
        try testing.expectEqual(@as(usize, 3), owner.refs.load(.monotonic));
        // The match and its listener turns run to completion.
        mr.settle();
        try testing.expectEqual(@as(usize, 3), owner.refs.load(.monotonic));

        try testing.expectEqual(DDS.RETCODE_OK, publisher.delete_datawriter(dw));
        try testing.expectEqual(DDS.RETCODE_OK, subscriber.delete_datareader(dr));
        try testing.expectEqual(@as(usize, 1), owner.refs.load(.monotonic));
        try testing.expectEqual(@as(usize, 0), released);
        try testing.expectEqual(DDS.RETCODE_OK, fx.dp.vtable.delete_contained_entities(fx.dp.ptr));
    }
    try testing.expectEqual(@as(usize, 1), released);
}

test "c_abi TypeSupport: checked registration hashes complete and key-only samples through its processor" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "TestType", stubProcessSample, 1, null));
    const processor = fx.impl().type_support_registry.get("TestType").?.sample_processor.?;

    // Payload: 4-byte encap + 4-byte key 0x01020304 in LE.
    const payload = [_]u8{
        0x00, 0x07, 0x00, 0x00, // encap: XCDR2 LE
        0x04, 0x03, 0x02, 0x01, // id = 0x01020304 LE
    };
    const hash = try processor.process(processor.ctx, &payload, .alive, @splat(0xcc));
    try testing.expectEqualSlices(u8, &.{ 0x04, 0x03, 0x02, 0x01 }, hash[0..4]);
    try testing.expectEqualSlices(u8, &std.mem.zeroes([12]u8), hash[4..]);
    // A DISPOSE gets the key-only call.
    const key_only = try processor.process(processor.ctx, payload[0..5], .not_alive_disposed, @splat(0xcc));
    try testing.expectEqual(@as(u8, 0x04), key_only[0]);
    try testing.expectEqual(@as(u8, 0xC0), key_only[15]);
    try testing.expectError(error.InvalidSample, processor.process(processor.ctx, payload[0..5], .alive, @splat(0)));
}

test "c_abi TypeSupport: a keyless checked registration publishes the zero hash" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "KeylessType", stubProcessSample, 0, null));
    const ts = fx.impl().type_support_registry.get("KeylessType").?;
    try testing.expect(!ts.has_key);
    const processor = ts.sample_processor.?;
    const hash = try processor.process(processor.ctx, &.{ 0, 7, 0, 0, 1, 2, 3, 4 }, .alive, @splat(0xcc));
    try testing.expectEqualSlices(u8, &std.mem.zeroes([16]u8), &hash);
    try testing.expectEqualSlices(u8, &std.mem.zeroes([16]u8), &try processor.process(processor.ctx, &.{}, .not_alive_disposed, @splat(0xcc)));
}

// ── ctx-carrying variant ──────────────────────────────────────────────────────
//
// Simulates a binding (e.g. Java/JNI) that can't generate a fresh, uniquely
// addressed native function per registered type -- one shared C function,
// disambiguated only by the ctx it's given.

fn stubProcessSampleCtx(ctx: ?*anyopaque, payload: [*]const u8, len: usize, key_only: c_int, hash_out: *[16]u8) callconv(.c) c_int {
    const tag: *const u8 = @ptrCast(@alignCast(ctx.?));
    hash_out.* = std.mem.zeroes([16]u8);
    if (len < 1) return -1;
    hash_out.*[0] = tag.*; // prove *this* ctx (not some other registration's) was used
    hash_out.*[1] = payload[0];
    hash_out.*[2] = @intCast(key_only);
    return 0;
}

var ctx_deinit_calls: u32 = 0;

fn stubCtxDeinit(ctx: ?*anyopaque) callconv(.c) void {
    _ = ctx;
    ctx_deinit_calls += 1;
}

test "c_abi TypeSupport: zzdds_register_type_support_checked_ctx forwards ctx to every call" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();

    var tag: u8 = 0xAB;
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "CtxType", stubProcessSampleCtx, 1, null, &tag, null));
    const processor = fx.impl().type_support_registry.get("CtxType").?.sample_processor.?;
    const hash_a = try processor.process(processor.ctx, &.{0x11}, .alive, @splat(0));
    const hash_b = try processor.process(processor.ctx, &.{0x22}, .not_alive_unregistered, @splat(0));
    try testing.expectEqualSlices(u8, &.{ 0xAB, 0x11, 0 }, hash_a[0..3]);
    try testing.expectEqualSlices(u8, &.{ 0xAB, 0x22, 1 }, hash_b[0..3]);
}

test "c_abi TypeSupport: ctx_deinit fires once, with the participant; a refused registration leaves its ctx with the caller" {
    ctx_deinit_calls = 0;
    var tag: u8 = 1;
    {
        var fx = try Fixture.init(testing.allocator);
        defer fx.deinit();

        try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "KeptType", stubProcessSampleCtx, 1, null, &tag, stubCtxDeinit));
        // An identical repeat changes nothing; a different one is refused.
        try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "KeptType", stubProcessSampleCtx, 1, null, &tag, stubCtxDeinit));
        try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "KeptType", stubProcessSampleCtx, 0, null, &tag, stubCtxDeinit));
        try testing.expectEqual(@as(u32, 0), ctx_deinit_calls);
    }
    try testing.expectEqual(@as(u32, 1), ctx_deinit_calls);
}

test "c_abi TypeSupport: checked registrations need a participant and a processor" {
    var tag: u8 = 0;
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked_ctx(null, "TestType", stubProcessSampleCtx, 1, null, &tag, null));
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "NoProcessor", null, 0, null));
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "BadHasKey", stubProcessSample, 2, null));
    try testing.expect(!fx.impl().type_support_registry.contains("NoProcessor"));
}

// ── get_field_from_cdr wiring ─────────────────────────────────────────────────
//
// Simulates what `zidl -b c` generates: reads a fake 1-byte "x" field at
// payload offset 4 (after the 4-byte encap header) when asked for field "x",
// otherwise reports no match. Exercises the scratch-buffer contract on a
// second, string-valued field ("name") to prove a real caller must copy into
// `scratch` rather than return a pointer into a local.

fn stubGetFieldFromCdr(
    payload: [*]const u8,
    payload_len: usize,
    field: [*]const u8,
    field_len: usize,
    out: *c_abi_ts.ZzddsFilterValue,
    scratch: [*]u8,
    scratch_len: usize,
) callconv(.c) bool {
    const field_name = field[0..field_len];
    if (std.mem.eql(u8, field_name, "x")) {
        if (payload_len < 5) return false;
        out.* = .{ .kind = 1, .i = payload[4] };
        return true;
    }
    if (std.mem.eql(u8, field_name, "name")) {
        // Deliberately materialize into a local first (as a real generated
        // deserializer would), then copy out of it -- proving the adapter's
        // contract (copy into `scratch`, don't point into a local) is
        // actually exercised, not just declared.
        const local_name = [_]u8{ 'R', 'E', 'D' };
        if (scratch_len < local_name.len) return false;
        @memcpy(scratch[0..local_name.len], &local_name);
        out.* = .{ .kind = 0, .s_ptr = scratch, .s_len = local_name.len };
        return true;
    }
    return false;
}

test "c_abi TypeSupport: zzdds_register_type_support_checked wires get_field_from_cdr" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "FilterableType", stubProcessSample, 1, stubGetFieldFromCdr));

    const ts = fx.impl().type_support_registry.get("FilterableType");
    try testing.expect(ts != null);
    try testing.expect(ts.?.get_field != null);

    const payload = [_]u8{
        0x00, 0x07, 0x00, 0x00, // encap: XCDR2 LE
        0x2A, // x = 42
    };
    var scratch: [64]u8 = undefined;

    const x_val = ts.?.get_field.?(ts.?.ctx, &payload, "x", &scratch);
    try testing.expect(x_val != null);
    try testing.expectEqual(@as(i64, 42), x_val.?.int);

    const name_val = ts.?.get_field.?(ts.?.ctx, &payload, "name", &scratch);
    try testing.expect(name_val != null);
    try testing.expectEqualStrings("RED", name_val.?.string);

    const missing_val = ts.?.get_field.?(ts.?.ctx, &payload, "nope", &scratch);
    try testing.expect(missing_val == null);
}

test "c_abi TypeSupport: NULL get_field_from_cdr leaves TypeSupport.get_field unset" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "NoFilterType", stubProcessSample, 1, null));
    try testing.expect(fx.impl().type_support_registry.get("NoFilterType").?.get_field == null);
}

test "typesupport C ABI: registration allocation failure frees each adapter and leaves the ctx with the caller" {
    for ([_]bool{ false, true }) |with_context| {
        // Fail the adapter, the owned type-name copy or map growth.
        for ([_]usize{ 0, 1, 2 }) |fail_index| {
            var fx = try Fixture.init(testing.allocator);
            defer fx.deinit();
            // Fill the registry, which holds the built-in types already, so
            // that the next registration grows the map.
            var filler: [16]u8 = undefined;
            var n: usize = 0;
            while (fx.impl().type_support_registry.available > 0) : (n += 1) {
                const name = try std.fmt.bufPrintSentinel(&filler, "Filler{d}", .{n}, 0);
                try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, name, stubProcessSample, 0, null));
            }
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
            fx.impl().alloc = failing.allocator();
            const Cleanup = struct {
                calls: usize = 0,
                fn destroy(ctx: ?*anyopaque) callconv(.c) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx.?));
                    self.calls += 1;
                }
            };
            var cleanup = Cleanup{};
            const result = if (with_context)
                c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "FailedRegistration", stubProcessSampleCtx, 0, null, &cleanup, Cleanup.destroy)
            else
                c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "FailedRegistration", stubProcessSample, 0, null);
            fx.impl().alloc = testing.allocator;
            try testing.expectEqual(@as(c_int, -1), result);
            try testing.expect(fx.impl().type_support_registry.get("FailedRegistration") == null);
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try testing.expectEqual(@as(usize, 0), cleanup.calls);
        }
    }
}

fn checkedSample(payload: [*]const u8, len: usize, key_only: c_int, hash: *[16]u8) callconv(.c) c_int {
    if (len != 2 or payload[0] != @as(u8, if (key_only == 0) 1 else 2)) return -1;
    hash.* = @splat(0);
    hash[0] = payload[1];
    return 0;
}
fn checkedGuid(value: u8, kind: u8) zzdds.rtps.Guid {
    return .{ .prefix = .{ .bytes = @splat(value) }, .entity_id = .{ .entity_key = .{ 0, 0, value }, .entity_kind = kind } };
}

test "checked C registration discards a rejected DATA, fragment and prematch sample before admission" {
    const rtps = zzdds.rtps;
    for ([_]bool{ false, true }) |reliable| {
        var fx = try Fixture.init(testing.allocator);
        defer fx.deinit();
        try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "Checked", checkedSample, 1, null));
        const ts = fx.impl().type_support_registry.get("Checked").?;
        const reader = try rtps.StatefulReader.init(testing.allocator, checkedGuid(61, 7), fx.t.transport(), reliable);
        defer reader.deinit();
        reader.setSampleProcessor(ts.sample_processor);
        const Delivered = struct {
            count: usize = 0,
            fn onData(ctx: *anyopaque, change: *const rtps.CacheChange) rtps.history.Delivery {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                std.debug.assert(std.mem.allEqual(u8, &change.key_hash, 0));
                self.count += 1;
                return .kept;
            }
        };
        var delivered = Delivered{};
        reader.setCallback(.{ .ctx = &delivered, .on_data = Delivered.onData });
        const writer = checkedGuid(62, 2);
        try reader.addMatchedWriter(try rtps.WriterProxy.init(testing.allocator, writer, &.{}, &.{}, reliable));
        var change = rtps.CacheChange{ .kind = .alive, .writer_guid = writer, .sequence_number = 1, .source_timestamp = .zero, .instance_handle = @splat(0), .key_hash = @splat(0xcc), .data = &.{ 0xff, 0 } };
        try testing.expectError(error.InvalidSample, reader.handleData(writer, change));
        // Discarded: received, so never repaired, and never delivered.
        try testing.expect(reader.writer_proxies.items[0].received.contains(1));
        try testing.expectEqual(@as(usize, 0), delivered.count);
        change.sequence_number = 2;
        change.data = &.{ 1, 0 };
        try reader.handleData(writer, change);
        try testing.expectEqual(@as(usize, 1), delivered.count);
        var first = rtps.message.submessage.DataFragSubmessage{ .flags = 0, .reader_entity_id = rtps.EntityIds.unknown, .writer_entity_id = writer.entity_id, .writer_sn = 3, .fragment_starting_num = 1, .fragments_in_submessage = 1, .fragment_size = 1, .data_size = 2, .inline_qos = null, .serialized_payload = &.{0xff} };
        var second = first;
        second.fragment_starting_num = 2;
        second.serialized_payload = &.{0};
        try reader.handleDataFrag(writer, .zero, first);
        try testing.expectError(error.InvalidSample, reader.handleDataFrag(writer, .zero, second));
        try testing.expect(reader.writer_proxies.items[0].received.contains(3));
        try testing.expectEqual(@as(usize, 0), reader.writer_proxies.items[0].reassembly.count());
        first.writer_sn = 4;
        second.writer_sn = 4;
        first.serialized_payload = &.{1};
        try reader.handleDataFrag(writer, .zero, first);
        try reader.handleDataFrag(writer, .zero, second);
        try testing.expectEqual(@as(usize, 2), delivered.count);
        const unmatched_writer = checkedGuid(63, 2);
        var cache = rtps.unmatched_cache.UnmatchedCache.init(testing.allocator, .{ .max_bytes = 1024, .max_writers = 4, .max_samples_per_writer = 4, .max_partials_per_writer = 4 });
        defer cache.deinit();
        change.writer_guid = unmatched_writer;
        change.data = &.{ 0xff, 0 };
        change.sequence_number = 1;
        cache.put(unmatched_writer, rtps.EntityIds.unknown, &change, true, 0, 1000000);
        _ = try reader.addOrRefreshMatchedWriterWith(try rtps.WriterProxy.init(testing.allocator, unmatched_writer, &.{}, &.{}, reliable), &.{ .cache = &cache }, null);
        try testing.expect(reader.writer_proxies.items[1].received.contains(1));
        try testing.expectEqual(@as(usize, 2), delivered.count);
        const processor = ts.sample_processor.?;
        const inline_hash: [16]u8 = @splat(7);
        try testing.expectEqualSlices(u8, &inline_hash, &try processor.process(processor.ctx, &.{}, .not_alive_disposed, inline_hash));
        try testing.expectError(error.InvalidSample, processor.process(processor.ctx, &.{ 0xff, 0 }, .not_alive_disposed, inline_hash));
        const zero: [16]u8 = @splat(0);
        try testing.expectEqualSlices(u8, &zero, &try processor.process(processor.ctx, &.{ 2, 0 }, .not_alive_disposed, inline_hash));
    }
}

const CheckedContext = struct {
    destroyed: usize = 0,
    fn process(_: ?*anyopaque, payload: [*]const u8, len: usize, key_only: c_int, out: *[16]u8) callconv(.c) c_int {
        return checkedSample(payload, len, key_only, out);
    }
    fn destroy(ctx: ?*anyopaque) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.destroyed += 1;
    }
};
test "checked contexts are immutable, idempotent and pinned through endpoint retirement" {
    var state = CheckedContext{};
    var fx = try Fixture.init(testing.allocator);
    var live = true;
    defer if (live) fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "Pinned", CheckedContext.process, 0, null, &state, CheckedContext.destroy));
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "Pinned", CheckedContext.process, 0, null, &state, CheckedContext.destroy));
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked_ctx(fx.dp_boxed, "Pinned", CheckedContext.process, 1, null, &state, CheckedContext.destroy));
    const processor = fx.impl().type_support_registry.get("Pinned").?.sample_processor.?;
    processor.retain.?(processor.ctx);
    fx.deinit();
    live = false;
    try testing.expectEqual(@as(usize, 0), state.destroyed);
    const zero: [16]u8 = @splat(0);
    try testing.expectEqualSlices(u8, &zero, &try processor.process(processor.ctx, &.{ 1, 42 }, .alive, @splat(1)));
    try testing.expectError(error.InvalidSample, processor.process(processor.ctx, &.{ 0xff, 0 }, .alive, @splat(0)));
    processor.release.?(processor.ctx);
    try testing.expectEqual(@as(usize, 1), state.destroyed);
}

test "checked registration installs the processor on a real legacy DataReader" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "CheckedReader", checkedSample, 1, null));
    const topic = fx.dp.create_topic("CheckedTopic", "CheckedReader", .{}, null, 0);
    const sub = fx.dp.create_subscriber(.{}, null, 0);
    const description = @as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    const reader = sub.create_datareader(description, .{}, null, 0);
    try testing.expect(reader.ptr != nil.NIL_PTR);
    const dr: *zzdds.dcps.DataReaderImpl = @ptrCast(@alignCast(reader.ptr));
    var active = fx.impl().active_readers.valueIterator();
    var protocol: ?zzdds.protocol.ProtocolReader = null;
    while (active.next()) |entry| {
        if (std.mem.eql(u8, entry.type_name, "CheckedReader")) protocol = entry.proto;
    }
    const pr = protocol.?;
    const writer = checkedGuid(64, 2);
    _ = try pr.addMatchedWriter(&.{ .guid = writer, .unicast_locators = &.{}, .multicast_locators = &.{}, .reliability = .best_effort });
    pr.handleIncomingChange(writer, 1, .zero, @splat(0xcc), .borrowed(&.{ 0xff, 0 }), .alive, null, null, null, null);
    try testing.expectEqual(@as(usize, 0), dr.pending.items.len);
    // The rejected SN is discarded: a valid sample follows it.
    pr.handleIncomingChange(writer, 2, .zero, @splat(0xcc), .borrowed(&.{ 1, 0 }), .alive, null, null, null, null);
    try testing.expectEqual(@as(usize, 1), dr.pending.items.len);
    // A conflicting or newly checked install must not alter an existing topic.
    const late = fx.dp.create_topic("LateCheckedTopic", "LateCheckedType", .{}, null, 0);
    try testing.expect(late.ptr != nil.NIL_PTR);
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "LateCheckedType", checkedSample, 1, null));
}

test "checked field getter contexts retain independent DataReader ownership" {
    const State = struct {
        destroyed: usize = 0,
        fn process(_: ?*anyopaque, payload: [*]const u8, len: usize, key_only: c_int, hash: *[16]u8) callconv(.c) c_int {
            return checkedSample(payload, len, key_only, hash);
        }
        fn field(_: ?*anyopaque, _: [*]const u8, _: usize, _: [*]const u8, _: usize, out: *c_abi_ts.ZzddsFilterValue, _: [*]u8, _: usize) callconv(.c) bool {
            out.* = .{ .kind = 1, .i = 42 };
            return true;
        }
        fn batch(ctx: ?*anyopaque, _: [*]const u8, _: usize, fields: [*]c_abi_ts.ZzddsFilterField, count: usize) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.destroyed != 0 or count != 1) return false;
            fields[0].value = .{ .kind = 1, .i = 42 };
            return true;
        }
        fn destroy(ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.destroyed += 1;
        }
    };
    var state = State{};
    var fx = try Fixture.init(testing.allocator);
    var live = true;
    defer if (live) fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked_ctx_batch(fx.dp_boxed, "CheckedField", State.process, 1, State.field, State.batch, &state, State.destroy));
    const topic = fx.dp.create_topic("CheckedFieldTopic", "CheckedField", .{}, null, 0);
    const sub = fx.dp.create_subscriber(.{}, null, 0);
    const td = @as(*zzdds.dcps.TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    const dr = sub.create_datareader(td, .{}, null, 0);
    const impl: *zzdds.dcps.DataReaderImpl = @ptrCast(@alignCast(dr.ptr));
    const getter = impl.get_field_fn.?;
    try testing.expect(getter.retain != null and getter.release != null);
    // Hold the same kind of reference a deferred reader operation owns.
    getter.retain.?(getter.ctx);
    fx.deinit();
    live = false;
    try testing.expectEqual(@as(usize, 0), state.destroyed);
    var scratch: [1]u8 = undefined;
    try testing.expectEqual(@as(i64, 42), getter.get(&.{}, "field", &scratch).?.int);
    var results: [1]zzdds.dcps.filter.FieldResult = undefined;
    try testing.expect(getter.get_fields.?(getter.ctx, "", &.{"field"}, &results));
    try testing.expectEqual(42, results[0].value.?.int);
    getter.release.?(getter.ctx);
    try testing.expectEqual(@as(usize, 1), state.destroyed);
}

test "checked C registration rejects NULL participant handles" {
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked(null, "NullChecked", checkedSample, 0, null));
    try testing.expectEqual(@as(c_int, -1), c_abi_ts.zzdds_register_type_support_checked_ctx(null, "NullCheckedCtx", CheckedContext.process, 0, null, null, null));
}

test "c_abi zzdds_register_type_metadata copies the metadata and refuses what it can't take" {
    if (comptime !@hasField(DDS.TopicQos, "data_representation")) return error.SkipZigTest;
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const md = zzdds.xtypes.metadata;
    const wire = zzdds.xtypes.wire;
    const a = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 1), .object = "min" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 1), .object = "complete" }});
    defer a.deinit(testing.allocator);
    const b = try md.TestMetadata.build(testing.allocator, &.{.{ .key = md.testHash(wire.EK_MINIMAL, 2), .object = "other" }}, &.{.{ .key = md.testHash(wire.EK_COMPLETE, 2), .object = "other complete" }});
    defer b.deinit(testing.allocator);
    const reg = c_abi_ts.zzdds_register_type_metadata;

    // The participant keeps its own copy, and announces it.
    const ti = try testing.allocator.dupe(u8, a.type_information);
    try testing.expectEqual(DDS.RETCODE_OK, reg(fx.dp_boxed, "T", ti.ptr, ti.len, a.type_objects.ptr, a.type_objects.len));
    @memset(ti, 0);
    testing.allocator.free(ti);
    try testing.expectEqualSlices(u8, a.type_information, fx.impl().type_metadata.typeInformation("T").?);

    // The same again is fine; different metadata for the name is not.
    try testing.expectEqual(DDS.RETCODE_OK, reg(fx.dp_boxed, "T", a.type_information.ptr, a.type_information.len, a.type_objects.ptr, a.type_objects.len));
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, reg(fx.dp_boxed, "T", b.type_information.ptr, b.type_information.len, b.type_objects.ptr, b.type_objects.len));

    // Bytes that don't parse, and NULLs.
    const junk = [_]u8{ 1, 2, 3 };
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, reg(fx.dp_boxed, "U", &junk, junk.len, a.type_objects.ptr, a.type_objects.len));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, reg(fx.dp_boxed, "U", a.type_information.ptr, a.type_information.len, &junk, junk.len));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, reg(null, "U", a.type_information.ptr, a.type_information.len, a.type_objects.ptr, a.type_objects.len));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, reg(fx.dp_boxed, null, a.type_information.ptr, a.type_information.len, a.type_objects.ptr, a.type_objects.len));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, reg(fx.dp_boxed, "U", null, 0, a.type_objects.ptr, a.type_objects.len));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, reg(fx.dp_boxed, "U", a.type_information.ptr, a.type_information.len, null, 0));
    try testing.expect(fx.impl().type_metadata.typeInformation("U") == null);
}

test "c_abi ZzddsFilterValue.toZig maps all six kinds" {
    const s = "hello";
    const s_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 0, .s_ptr = s.ptr, .s_len = s.len };
    try testing.expectEqualStrings("hello", s_val.toZig().?.string);

    const empty_s: c_abi_ts.ZzddsFilterValue = .{ .kind = 0, .s_ptr = null, .s_len = 0 };
    try testing.expectEqualStrings("", empty_s.toZig().?.string);

    const null_nonempty: c_abi_ts.ZzddsFilterValue = .{ .kind = 0, .s_ptr = null, .s_len = 3 };
    try testing.expect(null_nonempty.toZig() == null);

    const i_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 1, .i = -9007199254740993 };
    try testing.expectEqual(@as(i64, -9007199254740993), i_val.toZig().?.int);

    const u_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 2, .u = std.math.maxInt(u64) };
    try testing.expectEqual(std.math.maxInt(u64), u_val.toZig().?.uint);

    const f32_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 3, .f = 3.25 };
    try testing.expectEqual(@as(f32, 3.25), f32_val.toZig().?.float32);

    const f64_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 4, .f = 1.5 };
    try testing.expectEqual(@as(f64, 1.5), f64_val.toZig().?.float);

    const expected_f128: f128 = 1.0 + 1e-25;
    var be_bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &be_bytes, @bitCast(expected_f128), .big);
    const f128_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 5, .f128_bytes = be_bytes };
    try testing.expectEqual(expected_f128, f128_val.toZig().?.float128);

    const bad_val: c_abi_ts.ZzddsFilterValue = .{ .kind = 99 };
    try testing.expect(bad_val.toZig() == null);
}

const BatchState = struct {
    calls: usize = 0,

    fn scalar(_: ?*anyopaque, p: [*]const u8, n: usize, name: [*]const u8, len: usize, out: *c_abi_ts.ZzddsFilterValue, scratch: [*]u8, cap: usize) callconv(.c) bool {
        return stubGetFieldFromCdr(p, n, name, len, out, scratch, cap);
    }

    fn project(ctx: ?*anyopaque, p: [*]const u8, n: usize, fields: [*]c_abi_ts.ZzddsFilterField, count: usize) callconv(.c) bool {
        if (ctx) |ptr| {
            const state: *BatchState = @ptrCast(@alignCast(ptr));
            state.calls += 1;
        }
        if (n == 0) return false;
        for (fields[0..count]) |*field| {
            if (field.value.kind != -1) return false;
            const name = field.name[0..field.name_len];
            if (std.mem.eql(u8, name, "foreign")) {
                field.value = .{ .kind = 0, .s_ptr = fields[0].scratch, .s_len = 1 };
            } else if (std.mem.eql(u8, name, "long")) {
                field.value = .{ .kind = 0, .s_ptr = field.scratch, .s_len = field.scratch_len + 1 };
            } else {
                _ = stubGetFieldFromCdr(p, n, field.name, field.name_len, &field.value, field.scratch, field.scratch_len);
            }
        }
        return true;
    }
};

test "batch registration preserves scalar fallback, context and independent string storage" {
    var state = BatchState{};
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const ts = c_abi_ts;
    const handle = fx.dp_boxed;
    try testing.expectEqual(0, ts.zzdds_register_type_support_checked_ctx_batch(handle, "Ctx", CheckedContext.process, 1, BatchState.scalar, BatchState.project, &state, null));
    try testing.expectEqual(0, ts.zzdds_register_type_support_checked_batch(handle, "CheckedBatch", checkedSample, 1, stubGetFieldFromCdr, BatchState.project));
    // Identical repeats are idempotent. A change to only the batch callback conflicts.
    try testing.expectEqual(0, ts.zzdds_register_type_support_checked_batch(handle, "CheckedBatch", checkedSample, 1, stubGetFieldFromCdr, BatchState.project));
    try testing.expectEqual(-1, ts.zzdds_register_type_support_checked(handle, "CheckedBatch", checkedSample, 1, stubGetFieldFromCdr));
    for ([_][]const u8{ "Ctx", "CheckedBatch" }) |name| {
        const support = fx.impl().type_support_registry.get(name).?;
        const get = support.get_fields.?;
        const names = [_][]const u8{ "name", "x", "foreign", "long", "absent" };
        var slots: [names.len]zzdds.dcps.filter.FieldResult = undefined;
        try testing.expect(get(support.ctx, &.{ 0, 7, 0, 0, 42 }, &names, &slots));
        try testing.expectEqualStrings("RED", slots[0].value.?.string);
        try testing.expectEqual(42, slots[1].value.?.int);
        for (slots[2..]) |slot| try testing.expect(slot.value == null);
        try testing.expect(!get(support.ctx, "", &names, &slots));
        try testing.expect(!get(support.ctx, "", &names, slots[0..1]));
    }
    try testing.expectEqual(2, state.calls);
}

test "a batch callback requires a scalar getter on both registration paths" {
    const ts = c_abi_ts;
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const h = fx.dp_boxed;
    try testing.expectEqual(-1, ts.zzdds_register_type_support_checked_batch(h, "Bad", checkedSample, 0, null, BatchState.project));
    try testing.expectEqual(-1, ts.zzdds_register_type_support_checked_ctx_batch(h, "Bad", CheckedContext.process, 0, null, BatchState.project, null, null));
    try testing.expect(!fx.impl().type_support_registry.contains("Bad"));
}

test "c_abi zzdds_set_type_field_access sets a registered type's access until a topic of it exists" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const set = c_abi_ts.zzdds_set_type_field_access;
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "FilterableType", stubProcessSample, 1, stubGetFieldFromCdr));
    const access = struct {
        fn of(f: *Fixture) zzdds.dcps.FieldAccess {
            return f.impl().type_support_registry.get("FilterableType").?.field_access;
        }
    }.of;

    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(null, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, null, c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, "Unregistered", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, "FilterableType", 3));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, "FilterableType", -1));
    try testing.expectEqual(zzdds.dcps.FieldAccess.auto, access(&fx));

    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_GENERATED));
    try testing.expectEqual(zzdds.dcps.FieldAccess.generated, access(&fx));
    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(zzdds.dcps.FieldAccess.dynamic, access(&fx));
    // A repeat registration compares the registrations, not the access.
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "FilterableType", stubProcessSample, 1, stubGetFieldFromCdr));
    try testing.expectEqual(zzdds.dcps.FieldAccess.dynamic, access(&fx));

    // Once a topic of the type exists, only the access it has is fine.
    const topic = fx.dp.create_topic("FilterableTopic", "FilterableType", .{}, null, 0);
    try testing.expect(topic.ptr != zzdds.dcps.NIL_PTR);
    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_AUTO));
    try testing.expectEqual(zzdds.dcps.FieldAccess.dynamic, access(&fx));
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_topic(topic));
}

test "c_abi zzdds_set_type_field_access_auto sets what auto means for a registered type until a topic of it exists" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    const set = c_abi_ts.zzdds_set_type_field_access_auto;
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "FilterableType", stubProcessSample, 1, stubGetFieldFromCdr));
    const auto_as = struct {
        fn of(f: *Fixture) zzdds.dcps.FieldAccess {
            return f.impl().type_support_registry.get("FilterableType").?.auto_field_access;
        }
    }.of;

    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(null, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, null, c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, "Unregistered", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, set(fx.dp_boxed, "FilterableType", 3));
    try testing.expectEqual(zzdds.dcps.FieldAccess.generated, auto_as(&fx));

    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(zzdds.dcps.FieldAccess.dynamic, auto_as(&fx));
    // It leaves the type's access auto.
    try testing.expectEqual(zzdds.dcps.FieldAccess.auto, fx.impl().type_support_registry.get("FilterableType").?.field_access);
    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_AUTO));
    try testing.expectEqual(zzdds.dcps.FieldAccess.generated, auto_as(&fx));
    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));

    const topic = fx.dp.create_topic("FilterableTopic", "FilterableType", .{}, null, 0);
    try testing.expect(topic.ptr != zzdds.dcps.NIL_PTR);
    try testing.expectEqual(DDS.RETCODE_OK, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_DYNAMIC));
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, set(fx.dp_boxed, "FilterableType", c_abi_ts.ZZDDS_FIELD_ACCESS_GENERATED));
    try testing.expectEqual(zzdds.dcps.FieldAccess.dynamic, auto_as(&fx));
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_topic(topic));
}

var counted_gets: usize = 0;
fn countingGetFieldFromCdr(payload: [*]const u8, payload_len: usize, field: [*]const u8, field_len: usize, out: *c_abi_ts.ZzddsFilterValue, scratch: [*]u8, scratch_len: usize) callconv(.c) bool {
    counted_gets += 1;
    return stubGetFieldFromCdr(payload, payload_len, field, field_len, out, scratch, scratch_len);
}

test "c_abi zzdds_cdr_filter matches serialized samples as a reader of its ContentFilteredTopic" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "FilterableType", stubProcessSample, 1, countingGetFieldFromCdr));
    const topic = fx.dp.create_topic("FilterableTopic", "FilterableType", .{}, null, 0);
    const cft = fx.dp.create_contentfilteredtopic("FilterableCft", topic, "x = 42", null);
    try testing.expect(cft.ptr != zzdds.dcps.NIL_PTR);
    const cft_handle = cft.vtable.get_c_abi_handle(cft.ptr);

    try testing.expect(c_abi_ts.zzdds_cdr_filter_create(null) == null);
    const filter = c_abi_ts.zzdds_cdr_filter_create(cft_handle) orelse return error.NoFilter;
    const x42 = [_]u8{ 0x00, 0x07, 0x00, 0x00, 42 };
    const x41 = [_]u8{ 0x00, 0x07, 0x00, 0x00, 41 };
    counted_gets = 0;
    try testing.expect(c_abi_ts.zzdds_cdr_filter_match(filter, &x42, x42.len));
    try testing.expect(!c_abi_ts.zzdds_cdr_filter_match(filter, &x41, x41.len));
    try testing.expectEqual(@as(usize, 2), counted_gets);
    // A sample the getter can't read can't be evaluated, and passes.
    try testing.expect(c_abi_ts.zzdds_cdr_filter_match(filter, null, 0));
    try testing.expect(c_abi_ts.zzdds_cdr_filter_match(null, &x41, x41.len));

    // It counts as a reader of the ContentFilteredTopic.
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, fx.dp.delete_contentfilteredtopic(cft));
    c_abi_ts.zzdds_cdr_filter_delete(filter);
    c_abi_ts.zzdds_cdr_filter_delete(null);
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_contentfilteredtopic(cft));
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_topic(topic));
}

test "c_abi zzdds_cdr_filter passes every sample of a type without a field getter, and takes only its participant's ContentFilteredTopics" {
    var fx = try Fixture.init(testing.allocator);
    defer fx.deinit();
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(fx.dp_boxed, "PlainType", stubProcessSample, 1, null));
    const topic = fx.dp.create_topic("PlainTopic", "PlainType", .{}, null, 0);
    const cft = fx.dp.create_contentfilteredtopic("PlainCft", topic, "x = 42", null);
    const filter = c_abi_ts.zzdds_cdr_filter_create(cft.vtable.get_c_abi_handle(cft.ptr)) orelse return error.NoFilter;
    const x41 = [_]u8{ 0x00, 0x07, 0x00, 0x00, 41 };
    try testing.expect(c_abi_ts.zzdds_cdr_filter_match(filter, &x41, x41.len));
    c_abi_ts.zzdds_cdr_filter_delete(filter);

    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_contentfilteredtopic(cft));
    try testing.expectEqual(DDS.RETCODE_OK, fx.dp.delete_topic(topic));

    // Another participant's ContentFilteredTopic isn't this one's to filter.
    var fx2 = try Fixture.init(testing.allocator);
    defer fx2.deinit();
    const other = fx2.dp;
    const other_boxed = fx2.dp_boxed;
    try testing.expectEqual(@as(c_int, 0), c_abi_ts.zzdds_register_type_support_checked(other_boxed, "PlainType", stubProcessSample, 1, null));
    const other_topic = other.create_topic("PlainTopic", "PlainType", .{}, null, 0);
    const other_cft = other.create_contentfilteredtopic("PlainCft", other_topic, "x = 42", null);
    try testing.expect(other_cft.ptr != zzdds.dcps.NIL_PTR);
    try testing.expectError(error.NotFound, fx.impl().cdrFilter(@ptrCast(@alignCast(other_cft.ptr))));
    try testing.expectEqual(DDS.RETCODE_OK, other.delete_contentfilteredtopic(other_cft));
    try testing.expectEqual(DDS.RETCODE_OK, other.delete_topic(other_topic));
}
