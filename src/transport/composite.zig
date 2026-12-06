//! A participant's data transport with shared memory beside it
//! (docs/design/shmem-inbox-transport.md#participant-integration): one
//! `Transport` that sends to `shmem` locators through the participant's
//! inbox transport and to every other locator through its network transport
//! (UDP or TCP).
//!
//! It owns neither side. Each is attached to the runtime, listened on and
//! closed by its owner: the network side is often the factory's shared UDP
//! transport, which another `attach_backend` must not reach.

const std = @import("std");
const iface = @import("interface.zig");

const Locator = iface.Locator;
const Transport = iface.Transport;
const ReceiveHandler = iface.ReceiveHandler;
const LocatorChangeHandler = iface.LocatorChangeHandler;
const IoVec = iface.IoVec;
const SendOutcome = iface.SendOutcome;
const WritableWaiter = iface.WritableWaiter;
const Channel = iface.Channel;

/// Must not move once `transport` is taken: the `Transport` points at it.
pub const Composite = struct {
    /// Takes `shmem` locators.
    local: Transport,
    /// Takes every other locator, and everything no locator names.
    network: Transport,
    /// The network side's capabilities, and its optional entries: what
    /// callers can tell is there (`canNotifyWritable`, channels) is there
    /// exactly when the network side has it, the only side that blocks or
    /// has channels.
    vtable: Transport.Vtable,

    pub fn init(local: Transport, network: Transport) Composite {
        const n = network.vtable;
        return .{
            .local = local,
            .network = network,
            .vtable = .{
                .capabilities = n.capabilities,
                .can_reach = vtCanReach,
                .send = vtSend,
                .send_gather = vtSendGather,
                .notify_writable = if (n.notify_writable != null) vtNotifyWritable else null,
                .cancel_writable = if (n.cancel_writable != null) vtCancelWritable else null,
                .send_on_channel = if (n.send_on_channel != null) vtSendOnChannel else null,
                .open_channel = if (n.open_channel != null) vtOpenChannel else null,
                .close_channel = if (n.close_channel != null) vtCloseChannel else null,
                .listen = vtListen,
                .join_multicast = vtJoinMulticast,
                .leave_multicast = vtLeaveMulticast,
                .unlisten = vtUnlisten,
                .unicast_locators = vtUnicastLocators,
                .set_locator_change_handler = vtSetLocatorChangeHandler,
                .close = vtClose,
                .connection_generation = vtConnectionGeneration,
                .reports_loss = vtReportsLoss,
                .blocks_when_full = vtBlocksWhenFull,
                .max_message = vtMaxMessage,
            },
        };
    }

    pub fn transport(self: *Composite) Transport {
        return .{ .ctx = self, .vtable = &self.vtable };
    }

    fn of(ctx: *anyopaque) *Composite {
        return @ptrCast(@alignCast(ctx));
    }

    /// The side a locator belongs to.
    fn side(self: *Composite, loc: *const Locator) Transport {
        return if (loc.* == .shmem) self.local else self.network;
    }

    fn vtCanReach(ctx: *anyopaque, loc: *const Locator) bool {
        return of(ctx).side(loc).canReach(loc);
    }

    fn vtSend(ctx: *anyopaque, loc: *const Locator, data: []const u8) anyerror!void {
        return of(ctx).side(loc).send(loc, data);
    }

    fn vtSendGather(ctx: *anyopaque, loc: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome {
        return of(ctx).side(loc).sendGather(loc, iovecs);
    }

    fn vtNotifyWritable(ctx: *anyopaque, waiter: *WritableWaiter) void {
        of(ctx).network.notifyWritable(waiter);
    }

    fn vtCancelWritable(ctx: *anyopaque, waiter: *WritableWaiter) void {
        of(ctx).network.cancelWritable(waiter);
    }

    fn vtSendOnChannel(ctx: *anyopaque, channel: Channel, loc: *const Locator, data: []const u8) anyerror!void {
        return of(ctx).network.sendOnChannel(channel, loc, data);
    }

    fn vtOpenChannel(ctx: *anyopaque, local: *const Locator, remote: *const Locator) anyerror!Channel {
        return of(ctx).network.openChannel(local, remote);
    }

    fn vtCloseChannel(ctx: *anyopaque, channel: Channel) void {
        of(ctx).network.closeChannel(channel);
    }

    fn vtListen(ctx: *anyopaque, loc: *const Locator, handler: ReceiveHandler) anyerror!void {
        return of(ctx).side(loc).listen(loc, handler);
    }

    fn vtUnlisten(ctx: *anyopaque, loc: *const Locator, handler: ReceiveHandler) void {
        of(ctx).side(loc).unlisten(loc, handler);
    }

    fn vtJoinMulticast(ctx: *anyopaque, group: *const Locator) anyerror!void {
        return of(ctx).network.joinMulticast(group);
    }

    fn vtLeaveMulticast(ctx: *anyopaque, group: *const Locator) void {
        of(ctx).network.leaveMulticast(group);
    }

    /// Shared memory's first, so that selection, which keeps the first of
    /// equally good locators, prefers it; then the network side's.
    fn vtUnicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
        const self = of(ctx);
        // Each side clears the list it is given.
        try self.local.unicastLocators(out, alloc);
        var network: std.ArrayListUnmanaged(Locator) = .empty;
        defer network.deinit(alloc);
        try self.network.unicastLocators(&network, alloc);
        try out.appendSlice(alloc, network.items);
    }

    /// The network side's: the shared-memory locator never changes.
    fn vtSetLocatorChangeHandler(ctx: *anyopaque, handler: ?LocatorChangeHandler) void {
        of(ctx).network.setLocatorChangeHandler(handler);
    }

    /// Closes neither side: each has its owner.
    fn vtClose(_: *anyopaque) void {}

    fn vtConnectionGeneration(ctx: *anyopaque, loc: *const Locator) u32 {
        return of(ctx).side(loc).connectionGeneration(loc);
    }

    fn vtReportsLoss(ctx: *anyopaque, loc: *const Locator) bool {
        return of(ctx).side(loc).reportsLoss(loc);
    }

    fn vtBlocksWhenFull(ctx: *anyopaque, loc: *const Locator) bool {
        return of(ctx).side(loc).blocksWhenFull(loc);
    }

    /// 0 from a side with no limit of its own: the writer's governs.
    fn vtMaxMessage(ctx: *anyopaque, loc: *const Locator) usize {
        return of(ctx).side(loc).maxMessage(loc) orelse 0;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A transport that records what reaches it. With `blocking`, it has the
/// optional entries of a transport that blocks and has channels.
fn Probe(comptime blocking: bool) type {
    return struct {
        own: Locator,
        /// The last operation, and the locator it named.
        last: []const u8 = "",
        at: ?Locator = null,
        closed: bool = false,

        const Self = @This();

        fn record(ctx: *anyopaque, op: []const u8, loc: ?*const Locator) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.last = op;
            self.at = if (loc) |l| l.* else null;
        }

        fn canReach(ctx: *anyopaque, loc: *const Locator) bool {
            record(ctx, "can_reach", loc);
            return true;
        }
        fn send(ctx: *anyopaque, loc: *const Locator, _: []const u8) anyerror!void {
            record(ctx, "send", loc);
        }
        fn sendGather(ctx: *anyopaque, loc: *const Locator, _: []const IoVec) anyerror!SendOutcome {
            record(ctx, "send_gather", loc);
            return .completed;
        }
        fn notifyWritable(ctx: *anyopaque, _: *WritableWaiter) void {
            record(ctx, "notify_writable", null);
        }
        fn cancelWritable(ctx: *anyopaque, _: *WritableWaiter) void {
            record(ctx, "cancel_writable", null);
        }
        fn sendOnChannel(ctx: *anyopaque, _: Channel, loc: *const Locator, _: []const u8) anyerror!void {
            record(ctx, "send_on_channel", loc);
        }
        fn openChannel(ctx: *anyopaque, _: *const Locator, remote: *const Locator) anyerror!Channel {
            record(ctx, "open_channel", remote);
            return .{ .token = 1, .generation = 0 };
        }
        fn closeChannel(ctx: *anyopaque, _: Channel) void {
            record(ctx, "close_channel", null);
        }
        fn listen(ctx: *anyopaque, loc: *const Locator, _: ReceiveHandler) anyerror!void {
            record(ctx, "listen", loc);
        }
        fn unlisten(ctx: *anyopaque, loc: *const Locator, _: ReceiveHandler) void {
            record(ctx, "unlisten", loc);
        }
        fn joinMulticast(ctx: *anyopaque, loc: *const Locator) anyerror!void {
            record(ctx, "join_multicast", loc);
        }
        fn leaveMulticast(ctx: *anyopaque, loc: *const Locator) void {
            record(ctx, "leave_multicast", loc);
        }
        fn unicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            out.clearRetainingCapacity();
            try out.append(alloc, self.own);
        }
        fn setLocatorChangeHandler(ctx: *anyopaque, _: ?LocatorChangeHandler) void {
            record(ctx, "set_locator_change_handler", null);
        }
        fn close(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.closed = true;
        }
        fn connectionGeneration(ctx: *anyopaque, loc: *const Locator) u32 {
            record(ctx, "connection_generation", loc);
            return 7;
        }

        const vtable: Transport.Vtable = .{
            .capabilities = .{ .unicast = true, .multicast = blocking },
            .can_reach = canReach,
            .send = send,
            .send_gather = sendGather,
            .notify_writable = if (blocking) notifyWritable else null,
            .cancel_writable = if (blocking) cancelWritable else null,
            .send_on_channel = if (blocking) sendOnChannel else null,
            .open_channel = if (blocking) openChannel else null,
            .close_channel = if (blocking) closeChannel else null,
            .listen = listen,
            .join_multicast = joinMulticast,
            .leave_multicast = leaveMulticast,
            .unlisten = unlisten,
            .unicast_locators = unicastLocators,
            .set_locator_change_handler = setLocatorChangeHandler,
            .close = close,
            .connection_generation = connectionGeneration,
        };

        fn transport(self: *Self) Transport {
            return .{ .ctx = self, .vtable = &vtable };
        }
    };
}

const shm: Locator = .{ .shmem = .{ .host = 1, .key = 2, .version = 1 } };
const udp = Locator.udp4(.{ 192, 168, 1, 2 }, 7411);

fn ignore(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}

test "each locator goes to its own side, and only there" {
    var local: Probe(false) = .{ .own = shm };
    var network: Probe(true) = .{ .own = udp };
    var c = Composite.init(local.transport(), network.transport());
    const t = c.transport();
    var dummy: u8 = 0;
    const h: ReceiveHandler = .{ .ctx = &dummy, .on_receive = ignore };

    const Op = struct {
        fn run(tr: Transport, loc: *const Locator, handler: ReceiveHandler, k: usize) !void {
            switch (k) {
                0 => _ = tr.canReach(loc),
                1 => try tr.send(loc, "x"),
                2 => _ = try tr.sendGather(loc, &.{.{ .base = "x".ptr, .len = 1 }}),
                3 => try tr.listen(loc, handler),
                4 => tr.unlisten(loc, handler),
                5 => _ = tr.connectionGeneration(loc),
                else => unreachable,
            }
        }
    };
    const ops = [_][]const u8{ "can_reach", "send", "send_gather", "listen", "unlisten", "connection_generation" };
    for (ops, 0..) |op, k| {
        local.last = "";
        network.last = "";
        try Op.run(t, &shm, h, k);
        try testing.expectEqualStrings(op, local.last);
        try testing.expect(local.at.?.eql(shm));
        try testing.expectEqualStrings("", network.last);

        local.last = "";
        try Op.run(t, &udp, h, k);
        try testing.expectEqualStrings(op, network.last);
        try testing.expect(network.at.?.eql(udp));
        try testing.expectEqualStrings("", local.last);
    }
}

test "what names no locator goes to the network side, which has the only optional entries" {
    var local: Probe(false) = .{ .own = shm };
    var network: Probe(true) = .{ .own = udp };
    var c = Composite.init(local.transport(), network.transport());
    const t = c.transport();
    try testing.expectEqual(network.transport().capabilities(), t.capabilities());
    try testing.expect(t.canNotifyWritable());

    var w: WritableWaiter = .{ .on_writable = undefined };
    t.notifyWritable(&w);
    try testing.expectEqualStrings("notify_writable", network.last);
    t.cancelWritable(&w);
    try testing.expectEqualStrings("cancel_writable", network.last);
    try t.sendOnChannel(.{ .token = 1, .generation = 0 }, &udp, "x");
    try testing.expectEqualStrings("send_on_channel", network.last);
    _ = try t.openChannel(&udp, &udp);
    try testing.expectEqualStrings("open_channel", network.last);
    t.closeChannel(.{ .token = 1, .generation = 0 });
    try testing.expectEqualStrings("close_channel", network.last);
    const group = Locator.udp4(.{ 239, 255, 0, 1 }, 7401);
    try t.joinMulticast(&group);
    try testing.expectEqualStrings("join_multicast", network.last);
    t.leaveMulticast(&group);
    try testing.expectEqualStrings("leave_multicast", network.last);
    t.setLocatorChangeHandler(null);
    try testing.expectEqualStrings("set_locator_change_handler", network.last);
    try testing.expectEqualStrings("", local.last);

    // Closing the composite closes neither side.
    t.close();
    try testing.expect(!local.closed and !network.closed);
}

test "a network side that doesn't block or have channels makes a composite that doesn't either" {
    var local: Probe(false) = .{ .own = shm };
    var network: Probe(false) = .{ .own = udp };
    var c = Composite.init(local.transport(), network.transport());
    const t = c.transport();
    try testing.expect(!t.canNotifyWritable());
    try testing.expectError(error.ChannelUnsupported, t.sendOnChannel(.{ .token = 1, .generation = 0 }, &udp, "x"));
    try testing.expectError(error.ChannelUnsupported, t.openChannel(&udp, &udp));
}

test "the unicast locators are shared memory's first, then the network side's" {
    var local: Probe(false) = .{ .own = shm };
    var network: Probe(true) = .{ .own = udp };
    var c = Composite.init(local.transport(), network.transport());
    var out: std.ArrayListUnmanaged(Locator) = .empty;
    defer out.deinit(testing.allocator);
    try out.append(testing.allocator, Locator.udp4(.{ 10, 0, 0, 1 }, 1));
    try c.transport().unicastLocators(&out, testing.allocator);
    try testing.expectEqualSlices(Locator, &.{ shm, udp }, out.items);
}
