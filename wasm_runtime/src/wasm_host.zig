//! Browser WASM host bindings (`extern "env"` imports, clocks, entropy,
//! logging, and `JsNetOps` for `WsUdpTransport`).

const std = @import("std");
const builtin = @import("builtin");
const dds = @import("zzdds");
const ws_udp = @import("ws_udp_transport.zig");

pub const is_wasm = builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding;

extern "env" fn js_now_mono_ns() i64;
extern "env" fn js_now_wall_ns() i64;
extern "env" fn js_random_fill(ptr: [*]u8, len: usize) void;
extern "env" fn js_net_send(ip_be: u32, port: u16, ptr: [*]const u8, len: usize) i32;
extern "env" fn js_log(level: u32, ptr: [*]const u8, len: usize) void;

var dummy_clock_ctx: u8 = 0;

const mono_clock_vt: dds.util.time.Clock.Vtable = .{
    .now_ns = monoNowNs,
    .sleep_ns = noopSleep,
};

const wall_clock_vt: dds.util.time.Clock.Vtable = .{
    .now_ns = wallNowNs,
    .sleep_ns = noopSleep,
};

fn monoNowNs(_: *anyopaque) i64 {
    return js_now_mono_ns();
}

fn wallNowNs(_: *anyopaque) i64 {
    return js_now_wall_ns();
}

fn noopSleep(_: *anyopaque, _: i64) void {}

pub fn monoClock() dds.util.time.Clock {
    return .{ .ctx = &dummy_clock_ctx, .vtable = &mono_clock_vt };
}

pub fn wallClock() dds.util.time.Clock {
    return .{ .ctx = &dummy_clock_ctx, .vtable = &wall_clock_vt };
}

fn wasmEntropy(buf: []u8) void {
    js_random_fill(buf.ptr, buf.len);
}

/// Configure `zzdds` freestanding clocks, entropy, and listener allocator for WASM.
pub fn configurePlatform(alloc: std.mem.Allocator) void {
    if (comptime builtin.os.tag == .freestanding) {
        dds.util.time.configureFreestandingClocks(monoClock(), wallClock());
        dds.util.guid_gen.configureFreestandingEntropy(wasmEntropy);
        dds.util.listener_identity.configureFreestandingAllocator(alloc);
    }
}

/// `std.Options.logFn` implementation forwarding to `js_log`.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buf: [512]u8 = undefined;
    const prefix = if (scope == .default) "" else "(" ++ @tagName(scope) ++ ") ";
    const msg = std.fmt.bufPrint(&buf, prefix ++ format, args) catch buf[0..buf.len];
    const lvl: u32 = switch (level) {
        .err => 0,
        .warn => 1,
        .info => 2,
        .debug => 3,
    };
    js_log(lvl, msg.ptr, msg.len);
}

/// `WsUdpTransport` Ops backed by JS `js_net_send`.
pub const JsNetOps = struct {
    pub fn sendDatagram(_: *JsNetOps, dest_ip: [4]u8, dest_port: u16, data: []const u8) ws_udp.SendResult {
        const ip_be = std.mem.readInt(u32, &dest_ip, .big);
        const rc = js_net_send(ip_be, dest_port, data.ptr, data.len);
        return switch (rc) {
            0 => .ok,
            1 => .would_block,
            else => .err,
        };
    }
};

/// Convert `rt.nextDeadline()` (monotonic ns) into a JS `setTimeout` delay in ms.
/// Returns `-1` when no timer is armed, `0` if already due, or `1..max_ms`.
pub fn nextDelayMs(rt: *dds.runtime.Runtime, now_ns: i64, max_ms: i32) i32 {
    const deadline = rt.nextDeadline() orelse return -1;
    const rem_ns = deadline - now_ns;
    if (rem_ns <= 0) return 0;
    const rem_ms = @divTrunc(rem_ns + 999_999, 1_000_000);
    if (rem_ms > max_ms) return max_ms;
    return @intCast(rem_ms);
}

/// Helper for JS to allocate/free linear memory buffers in WASM.
pub fn exportAllocator(comptime alloc: std.mem.Allocator) type {
    return struct {
        pub fn wasmAlloc(len: usize) ?[*]u8 {
            if (len == 0) return null;
            const slice = alloc.alloc(u8, len) catch return null;
            return slice.ptr;
        }
        pub fn wasmFree(ptr: ?[*]u8, len: usize) void {
            const p = ptr orelse return;
            if (len == 0) return;
            alloc.free(p[0..len]);
        }
    };
}
