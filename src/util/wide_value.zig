//! 64-bit shared values across hosted and freestanding targets
//! (docs/design/platform-abstraction.md#wide-atomics).
//!
//! - Tier 1 (hosted OS): aliases `std.atomic.Value(T)` with zero overhead.
//! - Tier 2 (freestanding + `single_threaded`): lowers to plain `T`; interrupts
//!   and other cores must hand work off to the sole driver outside zzdds.
//! - Tier 3 (freestanding + multi-threaded): compile-time error until a
//!   lock- or critical-section-guarded implementation is supplied.

const std = @import("std");
const builtin = @import("builtin");

pub fn WideValue(comptime T: type) type {
    if (builtin.os.tag != .freestanding) return std.atomic.Value(T);
    if (!builtin.single_threaded) {
        @compileError("multi-threaded freestanding WideValue requires a synchronized Tier 3 implementation");
    }

    return struct {
        raw: T,

        const Self = @This();

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        pub fn load(self: *const Self, _: std.builtin.AtomicOrder) T {
            return self.raw;
        }

        pub fn store(self: *Self, value: T, _: std.builtin.AtomicOrder) void {
            self.raw = value;
        }

        pub fn swap(self: *Self, value: T, _: std.builtin.AtomicOrder) T {
            const old = self.raw;
            self.raw = value;
            return old;
        }

        pub fn fetchAdd(self: *Self, amount: T, _: std.builtin.AtomicOrder) T {
            const old = self.raw;
            self.raw +%= amount;
            return old;
        }

        pub fn fetchSub(self: *Self, amount: T, _: std.builtin.AtomicOrder) T {
            const old = self.raw;
            self.raw -%= amount;
            return old;
        }

        pub fn fetchOr(self: *Self, mask: T, _: std.builtin.AtomicOrder) T {
            const old = self.raw;
            self.raw |= mask;
            return old;
        }

        pub fn cmpxchgWeak(
            self: *Self,
            expected: T,
            desired: T,
            _: std.builtin.AtomicOrder,
            _: std.builtin.AtomicOrder,
        ) ?T {
            if (self.raw != expected) return self.raw;
            self.raw = desired;
            return null;
        }

        pub fn cmpxchgStrong(
            self: *Self,
            expected: T,
            desired: T,
            _: std.builtin.AtomicOrder,
            _: std.builtin.AtomicOrder,
        ) ?T {
            if (self.raw != expected) return self.raw;
            self.raw = desired;
            return null;
        }
    };
}
