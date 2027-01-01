//! Cooperative browser/WASM `ProgressBackend` implementing the 5 required
//! hooks of `zzdds.runtime.ProgressBackend.Vtable`.
//!
//! Never blocks: JS drives the runtime via `rt.drive(max_turns, 0)` on incoming
//! WebSocket datagrams, app publishes, and a `setTimeout` scheduled from
//! `rt.nextDeadline()`.

const std = @import("std");
const dds = @import("zzdds");
const ProgressBackend = dds.runtime.ProgressBackend;
const ServiceResult = dds.runtime.ServiceResult;

pub const BackendStats = struct {
    service_calls: u64 = 0,
    rx_slots_serviced: u64 = 0,
    wakes: u64 = 0,
};

pub fn WasmProgressBackend(comptime TransportType: type) type {
    return struct {
        const Self = @This();

        transport_ptr: *TransportType,
        wake_seq: u32 = 0,
        stats: BackendStats = .{},

        pub fn init(transport_ptr: *TransportType) Self {
            return .{ .transport_ptr = transport_ptr };
        }

        pub fn bindTransportWake(self: *Self) void {
            self.transport_ptr.setWakeHook(self, vtWake);
        }

        pub fn progressBackend(self: *Self) ProgressBackend {
            return .{
                .ctx = self,
                .vtable = &vtable,
            };
        }

        const vtable: ProgressBackend.Vtable = .{
            .wake = vtWake,
            .wake_all = vtWake,
            .prepare_wait = vtPrepareWait,
            .wait = vtWait,
            .service = vtService,
        };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn vtWake(ctx: *anyopaque) void {
            const self = of(ctx);
            self.wake_seq +%= 1;
            self.stats.wakes +%= 1;
        }

        fn vtPrepareWait(ctx: *anyopaque) u32 {
            return of(ctx).wake_seq;
        }

        fn vtWait(_: *anyopaque, _: ?i64, _: u32) void {
            // Browser main thread must never block; JS schedules wakeups via nextDeadline().
        }

        fn vtService(ctx: *anyopaque, budget: u32) ServiceResult {
            const self = of(ctx);
            self.stats.service_calls +%= 1;
            const res = self.transport_ptr.drainRx(budget);
            self.stats.rx_slots_serviced +%= res.serviced;
            return res;
        }
    };
}
