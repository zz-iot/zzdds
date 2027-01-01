//! Bounded static-slot RX ring buffer for incoming RTPS datagrams.
//!
//! Incoming packets from JS/WebSocket are pushed into this ring without
//! invoking any DDS code reentrantly; `ProgressBackend.service(budget)` then
//! drains up to `budget` datagrams per turn into registered `ReceiveHandler`s.

const std = @import("std");

pub const RxStats = struct {
    rx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    rx_dropped_full: u32 = 0,
    rx_dropped_oversize: u32 = 0,
    high_water: usize = 0,
};

pub fn RxRing(comptime capacity: usize, comptime max_payload: usize) type {
    comptime {
        if (capacity == 0) @compileError("RxRing capacity must be > 0");
        if (max_payload == 0) @compileError("RxRing max_payload must be > 0");
    }

    return struct {
        const Self = @This();

        pub const Slot = struct {
            src_ip: [4]u8 = .{ 0, 0, 0, 0 },
            src_port: u16 = 0,
            len: u32 = 0,
            data: [max_payload]u8 = undefined,

            pub fn slice(self: *const Slot) []const u8 {
                return self.data[0..self.len];
            }
        };

        slots: [capacity]Slot = undefined,
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,
        stats: RxStats = .{},

        pub fn init() Self {
            return .{};
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn push(self: *Self, src_ip: [4]u8, src_port: u16, payload: []const u8) bool {
            if (payload.len > max_payload) {
                self.stats.rx_dropped_oversize +%= 1;
                return false;
            }
            if (self.count == capacity) {
                self.stats.rx_dropped_full +%= 1;
                return false;
            }
            var slot = &self.slots[self.tail];
            slot.src_ip = src_ip;
            slot.src_port = src_port;
            slot.len = @intCast(payload.len);
            @memcpy(slot.data[0..payload.len], payload);
            self.tail = (self.tail + 1) % capacity;
            self.count += 1;
            if (self.count > self.stats.high_water) self.stats.high_water = self.count;
            self.stats.rx_packets +%= 1;
            self.stats.rx_bytes +%= payload.len;
            return true;
        }

        pub fn peek(self: *const Self) ?*const Slot {
            if (self.count == 0) return null;
            return &self.slots[self.head];
        }

        pub fn pop(self: *Self) void {
            if (self.count == 0) return;
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
        }
    };
}
