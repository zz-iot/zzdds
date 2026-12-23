const std = @import("std");
const zidl_cdr = @import("zidl_cdr");
const zzdds = @import("zzdds");
const smoke = @import("binding_smoke");

pub fn main() !void {
    defer zzdds.reset();

    var sample = smoke.BindingSmokeStatus{
        .id = 7,
        .count = 42,
        .label = try zidl_cdr.BoundedArray(u8, 32).fromSlice("zig-smoke"),
    };

    const expected_hash = smoke.BindingSmokeStatus.computeKeyHash(&sample);
    const writer = smoke.BindingSmokeStatusDataWriter.init(1, std.heap.page_allocator);
    try writer.write(sample, 0);

    try std.testing.expectEqual(zzdds.WriteKind.alive, zzdds.capturedKind().?);
    try std.testing.expectEqualSlices(u8, &expected_hash, &zzdds.capturedKeyHash());

    const reader = smoke.BindingSmokeStatusDataReader.init(1, std.heap.page_allocator);
    var taken_value: smoke.BindingSmokeStatus = .{};
    var taken_info: zzdds.DDS.SampleInfo = .{};
    const got = try reader.take_next_sample(&taken_value, &taken_info);
    if (!got) return error.NoSample;

    try std.testing.expectEqual(sample.id, taken_value.id);
    try std.testing.expectEqual(sample.count, taken_value.count);
    try std.testing.expectEqualStrings(sample.label.slice(), taken_value.label.slice());
    try std.testing.expectEqual(@as(u32, 1), taken_info.instance_state);
    try std.testing.expectEqual(@as(zzdds.DDS.InstanceHandle_t, 7), taken_info.instance_handle);

    // Batched take()/read() grow their `out` list with the *caller's* allocator
    // (see src/raw_ops.zig's caller_alloc parameter) while each sample's payload
    // is freed by the adapter's own page_allocator — using a separate
    // DebugAllocator here for the reader means any mismatch between those two
    // (the exact bug this parameter was added to fix) trips an immediate
    // "Invalid free" panic on the mismatched .free() call, not just a leak.
    var batch_gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(batch_gpa.deinit() == .ok);
    const batch_alloc = batch_gpa.allocator();

    try writer.write(sample, 0);
    const batch_reader = smoke.BindingSmokeStatusDataReader.init(1, batch_alloc);

    // BindingSmokeStatus has no heap-owning fields (label is a fixed-size
    // BoundedArray), so the generator omits SampledValue.deinit() — only the
    // container itself needs freeing.
    var taken: std.ArrayListUnmanaged(smoke.BindingSmokeStatusDataReader.SampledValue) = .empty;
    defer taken.deinit(batch_alloc);
    const got_batch = try batch_reader.take(&taken, -1, 0xFFFF, 0xFFFF, 0xFFFF);
    if (!got_batch or taken.items.len != 1) return error.UnexpectedBatchResult;
    try std.testing.expectEqual(sample.id, taken.items[0].value.id);
    try std.testing.expectEqual(sample.count, taken.items[0].value.count);

    sample.count += 1;
    try writer.dispose(sample, 0);
    try std.testing.expectEqual(zzdds.WriteKind.dispose, zzdds.capturedKind().?);

    try writer.unregister_instance(sample, 0);
    try std.testing.expectEqual(zzdds.WriteKind.unregister, zzdds.capturedKind().?);

    try mutableTopics(1, .{ 0x00, 0x03 }, &.{ 0x00, 0x03, 0x00, 0x00, 0x02, 0x7f, 0x00, 0x00 });
    try mutableTopics(2, .{ 0x00, 0x0b }, &.{ 0x00, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 });
}

/// Mutable topics through the wrappers: XCDR1 (writer 1) encodes them as
/// PL_CDR, XCDR2 (writer 2) as PL_CDR2, in samples, key-only samples and key
/// projections (XTypes 1.3 §7.4.1.2, §7.4.3.5.3).
fn mutableTopics(dw: usize, encap: [2]u8, empty_key: []const u8) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(gpa.deinit() == .ok);
    const alloc = gpa.allocator();
    const xcdr2 = dw == 2;
    const sample = smoke.BindingSmokeMutable{
        .id = 9,
        .label = try zidl_cdr.BoundedArray(u8, 32).fromSlice("mutable"),
    };
    const writer = smoke.BindingSmokeMutableDataWriter.init(dw, std.heap.page_allocator);
    try writer.write(sample, 0);
    const payload = zzdds.capturedPayload().?;
    try std.testing.expectEqualSlices(u8, &encap, payload[0..2]);
    if (!xcdr2) try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x7f, 0x00, 0x00 }, payload[payload.len - 4 ..]);

    // The key projection of the sample, as a reader's instance map makes it.
    const projected = smoke.BindingSmokeMutableTypeSupport.projectKeyFromCdr(undefined, payload, alloc).?;
    defer alloc.free(projected);
    const key = try smoke.BindingSmokeMutableTypeSupport.keyCdr(&sample, xcdr2, alloc);
    defer alloc.free(key);
    try std.testing.expectEqualSlices(u8, key, projected);
    try std.testing.expectEqualSlices(u8, &encap, key[0..2]);

    const reader = smoke.BindingSmokeMutableDataReader.init(1, std.heap.page_allocator);
    var taken: smoke.BindingSmokeMutable = .{};
    var info: zzdds.DDS.SampleInfo = .{};
    if (!try reader.take_next_sample(&taken, &info)) return error.NoSample;
    try std.testing.expectEqual(sample.id, taken.id);
    try std.testing.expectEqualStrings(sample.label.slice(), taken.label.slice());

    // A dispose sends the key-only form, the same bytes as the projection.
    try writer.dispose(sample, 0);
    try std.testing.expectEqualSlices(u8, key, zzdds.capturedPayload().?);

    const keyless = smoke.BindingSmokeMutableKeylessDataWriter.init(dw, std.heap.page_allocator);
    try keyless.write(.{ .count = 3 }, 0);
    try std.testing.expectEqualSlices(u8, &encap, zzdds.capturedPayload().?[0..2]);
    const keyless_reader = smoke.BindingSmokeMutableKeylessDataReader.init(1, std.heap.page_allocator);
    var keyless_taken: smoke.BindingSmokeMutableKeyless = .{};
    if (!try keyless_reader.take_next_sample(&keyless_taken, &info)) return error.NoSample;
    try std.testing.expectEqual(@as(u32, 3), keyless_taken.count);
    try keyless.dispose(.{ .count = 3 }, 0);
    try std.testing.expectEqualSlices(u8, empty_key, zzdds.capturedPayload().?);
    const keyless_key = try smoke.BindingSmokeMutableKeylessTypeSupport.keyCdr(undefined, xcdr2, alloc);
    defer alloc.free(keyless_key);
    try std.testing.expectEqualSlices(u8, empty_key, keyless_key);
    zzdds.reset();
}
