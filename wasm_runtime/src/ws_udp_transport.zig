//! Portable WebSocket-backed UDP transport implementing `zzdds.transport.Transport`.
//!
//! Each WebSocket binary datagram carries a 7-byte header:
//!   `[type: u8 = 0x02][ip4: 4 bytes][port: u16 BE][rtps_payload...]`
//!
//! Parameterized over a small `Ops` struct so host unit tests can exercise all
//! framing, ring, multicast, and handler-fanout paths deterministically without
//! a browser or WASM runtime.

const std = @import("std");
const dds = @import("zzdds");
const transport_if = dds.transport;
const Locator = transport_if.Locator;
const Channel = transport_if.Channel;
const IoVec = transport_if.IoVec;
const SendOutcome = transport_if.SendOutcome;
const ReceiveHandler = transport_if.ReceiveHandler;
const LocatorChangeHandler = transport_if.LocatorChangeHandler;
const Transport = transport_if.Transport;
const ServiceResult = dds.runtime.ServiceResult;

const rx_ring_mod = @import("rx_ring.zig");
pub const RxStats = rx_ring_mod.RxStats;

pub const WireType = struct {
    /// Relay -> Browser: `[0x01][ip4:4][port:2 BE]` assigning unicast locator.
    pub const assign_locator: u8 = 0x01;
    /// Bidirectional: `[0x02][ip4:4][port:2 BE][rtps_payload...]`
    pub const datagram: u8 = 0x02;
};

pub const TxStats = struct {
    tx_packets: u64 = 0,
    tx_bytes: u64 = 0,
    tx_errors: u32 = 0,
    tx_would_block: u32 = 0,
};

pub const TransportConfig = struct {
    max_handlers: usize = 16,
    rx_ring_slots: usize = 64,
    rx_slot_bytes: usize = 4096,
    max_tx_datagram: usize = 4096,
};

pub const SendResult = enum {
    ok,
    would_block,
    err,
};

pub fn WsUdpTransport(comptime Ops: type, comptime cfg: TransportConfig) type {
    comptime {
        if (cfg.max_handlers == 0) @compileError("max_handlers must be > 0");
    }

    const Ring = rx_ring_mod.RxRing(cfg.rx_ring_slots, cfg.rx_slot_bytes);

    return struct {
        const Self = @This();

        ops: *Ops,
        local_ip: [4]u8,
        local_port: u16,
        handlers: [cfg.max_handlers]?ReceiveHandler = @splat(null),
        handler_count: usize = 0,
        rx_ring: Ring = Ring.init(),
        tx_stats: TxStats = .{},
        tx_scratch: [cfg.max_tx_datagram]u8 = undefined,
        wake_ctx: ?*anyopaque = null,
        wake_fn: ?*const fn (*anyopaque) void = null,
        locator_change: ?LocatorChangeHandler = null,
        closed: bool = false,

        pub fn init(ops: *Ops, local_ip: [4]u8, local_port: u16) Self {
            return .{
                .ops = ops,
                .local_ip = local_ip,
                .local_port = local_port,
            };
        }

        pub fn setWakeHook(self: *Self, ctx: *anyopaque, wake_fn: *const fn (*anyopaque) void) void {
            self.wake_ctx = ctx;
            self.wake_fn = wake_fn;
        }

        /// Update the advertised unicast locator (e.g., on relay reconnect) and
        /// notify `LocatorChangeHandler` so SPDP re-announces immediately.
        pub fn setLocalLocator(self: *Self, ip: [4]u8, port: u16) void {
            const changed = !std.mem.eql(u8, &self.local_ip, &ip) or self.local_port != port;
            self.local_ip = ip;
            self.local_port = port;
            if (changed) {
                if (self.locator_change) |lc| lc.on_change(lc.ctx);
            }
        }

        /// Push an incoming RTPS datagram from JS/WebSocket into the RX ring.
        /// Never calls DDS directly; wakes the progress backend so `rt.drive()`
        /// drains it on the next turn.
        pub fn onRecvDatagram(self: *Self, src_ip: [4]u8, src_port: u16, payload: []const u8) bool {
            if (self.closed) return false;
            const ok = self.rx_ring.push(src_ip, src_port, payload);
            if (ok) {
                if (self.wake_fn) |wf| wf(self.wake_ctx.?);
            }
            return ok;
        }

        pub fn hasPendingRx(self: *const Self) bool {
            return !self.rx_ring.isEmpty();
        }

        pub fn rxStats(self: *const Self) RxStats {
            return self.rx_ring.stats;
        }

        pub fn txStats(self: *const Self) TxStats {
            return self.tx_stats;
        }

        /// Drain up to `budget` queued datagrams into all registered receive handlers.
        pub fn drainRx(self: *Self, budget: u32) ServiceResult {
            var serviced: u32 = 0;
            while (serviced < budget) {
                const slot = self.rx_ring.peek() orelse break;
                const src = Locator.udp4(slot.src_ip, slot.src_port);
                const data = slot.slice();

                // Snapshot handlers so a callback adding/removing handlers cannot corrupt iteration.
                var snap: [cfg.max_handlers]ReceiveHandler = undefined;
                var n: usize = 0;
                for (self.handlers) |maybe_h| {
                    if (maybe_h) |h| {
                        snap[n] = h;
                        n += 1;
                    }
                }
                for (snap[0..n]) |h| {
                    h.on_receive(h.ctx, data, src, Channel.none);
                }

                self.rx_ring.pop();
                serviced += 1;
            }
            return .{
                .serviced = serviced,
                .more = !self.rx_ring.isEmpty(),
            };
        }

        pub fn transport(self: *Self) Transport {
            return .{
                .ctx = self,
                .vtable = &vtable,
            };
        }

        const vtable: Transport.Vtable = .{
            .capabilities = .{ .unicast = true, .multicast = true },
            .can_reach = vtCanReach,
            .send = vtSend,
            .send_gather = vtSendGather,
            .listen = vtListen,
            .join_multicast = vtJoinMulticast,
            .leave_multicast = vtLeaveMulticast,
            .unlisten = vtUnlisten,
            .unicast_locators = vtUnicastLocators,
            .set_locator_change_handler = vtSetLocatorChangeHandler,
            .close = vtClose,
        };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn vtCanReach(_: *anyopaque, loc: *const Locator) bool {
            return loc.* == .udp_v4;
        }

        fn vtSend(ctx: *anyopaque, locator: *const Locator, data: []const u8) anyerror!void {
            const self = of(ctx);
            if (self.closed) return error.Closed;
            const u = switch (locator.*) {
                .udp_v4 => |v| v,
                else => return error.UnsupportedLocator,
            };
            switch (self.ops.sendDatagram(u.addr, u.port, data)) {
                .ok => {
                    self.tx_stats.tx_packets +%= 1;
                    self.tx_stats.tx_bytes +%= data.len;
                },
                .would_block => {
                    self.tx_stats.tx_would_block +%= 1;
                    return error.WouldBlock;
                },
                .err => {
                    self.tx_stats.tx_errors +%= 1;
                    return error.SendFailed;
                },
            }
        }

        fn vtSendGather(ctx: *anyopaque, locator: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome {
            const self = of(ctx);
            if (self.closed) return error.Closed;
            const u = switch (locator.*) {
                .udp_v4 => |v| v,
                else => return error.UnsupportedLocator,
            };

            var total: usize = 0;
            for (iovecs) |iov| total += iov.len;
            if (total > cfg.max_tx_datagram) {
                self.tx_stats.tx_errors +%= 1;
                return error.MessageTooBig;
            }

            var off: usize = 0;
            for (iovecs) |iov| {
                @memcpy(self.tx_scratch[off .. off + iov.len], iov.base[0..iov.len]);
                off += iov.len;
            }

            return switch (self.ops.sendDatagram(u.addr, u.port, self.tx_scratch[0..total])) {
                .ok => {
                    self.tx_stats.tx_packets +%= 1;
                    self.tx_stats.tx_bytes +%= total;
                    return .completed;
                },
                .would_block => {
                    self.tx_stats.tx_would_block +%= 1;
                    return .would_block;
                },
                .err => {
                    self.tx_stats.tx_errors +%= 1;
                    return error.SendFailed;
                },
            };
        }

        fn vtListen(ctx: *anyopaque, _: *const Locator, handler: ReceiveHandler) anyerror!void {
            const self = of(ctx);
            if (self.closed) return error.Closed;
            for (self.handlers) |maybe_h| {
                if (maybe_h) |h| {
                    if (h.ctx == handler.ctx and h.on_receive == handler.on_receive) return;
                }
            }
            for (&self.handlers) |*slot| {
                if (slot.* == null) {
                    slot.* = handler;
                    self.handler_count += 1;
                    return;
                }
            }
            return error.TooManyHandlers;
        }

        fn vtJoinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {}

        fn vtLeaveMulticast(_: *anyopaque, _: *const Locator) void {}

        fn vtUnlisten(ctx: *anyopaque, _: *const Locator, handler: ReceiveHandler) void {
            const self = of(ctx);
            for (&self.handlers) |*slot| {
                if (slot.*) |h| {
                    if (h.ctx == handler.ctx and h.on_receive == handler.on_receive) {
                        slot.* = null;
                        self.handler_count -= 1;
                        return;
                    }
                }
            }
        }

        fn vtUnicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
            const self = of(ctx);
            out.clearRetainingCapacity();
            if (self.local_port != 0) {
                try out.append(alloc, Locator.udp4(self.local_ip, self.local_port));
            }
        }

        fn vtSetLocatorChangeHandler(ctx: *anyopaque, handler: ?LocatorChangeHandler) void {
            of(ctx).locator_change = handler;
        }

        fn vtClose(ctx: *anyopaque) void {
            const self = of(ctx);
            self.closed = true;
            self.handlers = @splat(null);
            self.handler_count = 0;
        }
    };
}
