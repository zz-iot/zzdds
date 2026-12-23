const std = @import("std");

pub const DDS = struct {
    pub const DataWriter = usize;
    pub const DataReader = usize;
    pub const InstanceStateKind = u32;
    pub const InstanceHandle_t = i32;
    pub const SampleStateMask = u32;
    pub const ViewStateMask = u32;
    pub const InstanceStateMask = u32;
    pub const SampleInfo = struct {
        valid_data: bool = true,
        instance_state: u32 = 1,
        instance_handle: i32 = 0,
    };
    pub const Time_t = struct {
        sec: i32 = 0,
        nanosec: u32 = 0,
    };
};

pub const WriteKind = enum { alive, dispose, unregister };

pub const OwnedRawSample = struct {
    data: []u8,
    info: DDS.SampleInfo,
    /// Set by a typed reader whose decode of it failed (zzdds's two-step take).
    failed: bool = false,

    pub fn deinit(self: *const @This()) void {
        std.heap.page_allocator.free(self.data);
    }
};

var pending: ?OwnedRawSample = null;
var last_kind: ?WriteKind = null;
var last_key_hash: [16]u8 = @as([16]u8, @splat(0));

pub fn reset() void {
    if (pending) |s| s.deinit();
    pending = null;
    last_kind = null;
    last_key_hash = @as([16]u8, @splat(0));
}

/// Writer handle 2 stands for an XCDR2 writer; any other is XCDR1.
pub fn writerUsesXcdr2(dw: DDS.DataWriter) bool {
    return dw == 2;
}

/// Write loans, 8-byte aligned as zzdds gives them. A publish keeps the
/// bytes as the pending sample, as writeRaw does, and ends the loan.
pub const WriteLoan = struct { data: []align(8) u8 };

pub fn loanRaw(_: DDS.DataWriter, size: usize) !WriteLoan {
    return .{ .data = try std.heap.page_allocator.alignedAlloc(u8, .@"8", size) };
}

pub fn publishLoanRaw(dw: DDS.DataWriter, loan: *WriteLoan, len: usize, kind: WriteKind, key_hash: [16]u8) !void {
    defer returnLoanRaw(dw, loan);
    if (len > loan.data.len) return error.BadParameter;
    try writeRaw(dw, kind, key_hash, loan.data[0..len]);
}

pub fn publishLoanRawWithTimestamp(dw: DDS.DataWriter, loan: *WriteLoan, len: usize, kind: WriteKind, key_hash: [16]u8, _: DDS.Time_t) !void {
    return publishLoanRaw(dw, loan, len, kind, key_hash);
}

pub fn returnLoanRaw(_: DDS.DataWriter, loan: *WriteLoan) void {
    std.heap.page_allocator.free(loan.data);
    loan.data = &.{};
}

pub fn writeRaw(_: DDS.DataWriter, kind: WriteKind, key_hash: [16]u8, payload: []const u8) !void {
    reset();
    const copy = try std.heap.page_allocator.dupe(u8, payload);
    pending = .{
        .data = copy,
        .info = .{ .valid_data = true, .instance_state = 1, .instance_handle = 7 },
    };
    last_kind = kind;
    last_key_hash = key_hash;
}

pub fn writeRawWithTimestamp(_: DDS.DataWriter, kind: WriteKind, key_hash: [16]u8, payload: []const u8, _: DDS.Time_t) !void {
    reset();
    const copy = try std.heap.page_allocator.dupe(u8, payload);
    pending = .{
        .data = copy,
        .info = .{ .valid_data = true, .instance_state = 1, .instance_handle = 7 },
    };
    last_kind = kind;
    last_key_hash = key_hash;
}

pub fn registerInstanceRaw(_: DDS.DataWriter, _: [16]u8, _: []const u8) DDS.InstanceHandle_t {
    return 0;
}

pub const GetKeyValueError = error{ AlreadyDeleted, NotEnabled, BadParameter, OutOfMemory };

pub const KeyValue = struct { payload: []u8, key_only: bool };

pub fn getKeyValueWriter(_: DDS.DataWriter, _: DDS.InstanceHandle_t, _: std.mem.Allocator) GetKeyValueError!KeyValue {
    return error.BadParameter;
}

pub fn lookupInstanceWriter(_: DDS.DataWriter, _: [16]u8) DDS.InstanceHandle_t {
    return 0;
}

pub fn takeRaw(_: DDS.DataReader) ?OwnedRawSample {
    const s = pending orelse return null;
    pending = null;
    return s;
}

pub fn readNextSampleRaw(_: DDS.DataReader) ?OwnedRawSample {
    return null;
}

pub fn takeNextInstanceRaw(_: DDS.DataReader, _: DDS.InstanceHandle_t) ?OwnedRawSample {
    return null;
}

pub fn readNextInstanceRaw(_: DDS.DataReader, _: DDS.InstanceHandle_t) ?OwnedRawSample {
    return null;
}

pub fn takeFilteredRaw(
    _: DDS.DataReader,
    out: *std.ArrayListUnmanaged(OwnedRawSample),
    _: i32,
    _: DDS.SampleStateMask,
    _: DDS.ViewStateMask,
    _: DDS.InstanceStateMask,
    _: ?DDS.InstanceHandle_t,
    caller_alloc: std.mem.Allocator,
) !void {
    if (pending) |s| {
        try out.append(caller_alloc, s);
        pending = null;
    }
}

pub fn readFilteredRaw(
    _: DDS.DataReader,
    out: *std.ArrayListUnmanaged(OwnedRawSample),
    _: i32,
    _: DDS.SampleStateMask,
    _: DDS.ViewStateMask,
    _: DDS.InstanceStateMask,
    _: ?DDS.InstanceHandle_t,
    caller_alloc: std.mem.Allocator,
) !void {
    if (pending) |s| {
        // OwnedRawSample.deinit() above always frees via page_allocator, so the
        // payload copy must come from there too; caller_alloc only grows `out`'s
        // own backing array, mirroring the real caller_alloc/impl.alloc split in
        // src/raw_ops.zig.
        const copy = try std.heap.page_allocator.dupe(u8, s.data);
        try out.append(caller_alloc, .{ .data = copy, .info = s.info });
    }
}

pub fn getKeyValueReader(_: DDS.DataReader, _: DDS.InstanceHandle_t, _: std.mem.Allocator) GetKeyValueError!KeyValue {
    return error.BadParameter;
}

pub fn lookupInstanceReader(_: DDS.DataReader, _: [16]u8) ?DDS.InstanceHandle_t {
    return null;
}

pub fn capturedKind() ?WriteKind {
    return last_kind;
}

pub fn capturedKeyHash() [16]u8 {
    return last_key_hash;
}

/// The last payload written, until a reader takes it.
pub fn capturedPayload() ?[]const u8 {
    return if (pending) |s| s.data else null;
}
