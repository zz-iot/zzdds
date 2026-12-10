//! Lossy transport shim for deterministic fault-injection testing.
//!
//! Wraps any Transport and applies a PacketPolicy to each outgoing send().
//! All other vtable calls pass through to the inner transport unchanged.
//!
//! The send sequence counter is 1-indexed and increments on every send()
//! regardless of whether the packet is dropped, making drop patterns
//! deterministic and reproducible across runs.
//!
//! Typical use:
//!   var policy = LossyTransport.DropEveryNth.init(3);
//!   var lossy = try LossyTransport.init(alloc, inner, policy.packetPolicy());
//!   defer lossy.deinit(alloc);
//!   const t = lossy.transport();

const std = @import("std");
const WideValue = @import("../util/wide_value.zig").WideValue;
const iface = @import("interface.zig");

pub const Locator = iface.Locator;
pub const Transport = iface.Transport;
pub const ReceiveHandler = iface.ReceiveHandler;
pub const LocatorChangeHandler = iface.LocatorChangeHandler;

// ── PacketPolicy ──────────────────────────────────────────────────────────────

/// Pluggable drop/transform decision for each outgoing packet.
/// Returning true drops the packet; false forwards it to the inner transport.
///
/// `seq` is the 1-indexed send sequence number for this LossyTransport instance.
/// `locator` and `data` allow content- or destination-aware policies.
pub const PacketPolicy = struct {
    ctx: *anyopaque,
    should_drop: *const fn (
        ctx: *anyopaque,
        locator: *const Locator,
        data: []const u8,
        seq: u64,
    ) bool,
};

// ── Built-in policies ─────────────────────────────────────────────────────────

/// Drop every Nth outgoing packet (1-indexed: first drop at seq == n).
pub const DropEveryNth = struct {
    n: u64,

    pub fn init(n: u64) DropEveryNth {
        return .{ .n = n };
    }

    pub fn packetPolicy(self: *DropEveryNth) PacketPolicy {
        return .{ .ctx = self, .should_drop = shouldDrop };
    }

    fn shouldDrop(ctx: *anyopaque, _: *const Locator, _: []const u8, seq: u64) bool {
        const self: *DropEveryNth = @ptrCast(@alignCast(ctx));
        return self.n > 0 and seq % self.n == 0;
    }
};

/// Drop only the first N outgoing packets (those with seq ≤ n).
/// All subsequent packets are forwarded.  Thread-safe: n is immutable after init.
pub const DropFirst = struct {
    n: u64,

    pub fn init(n: u64) DropFirst {
        return .{ .n = n };
    }

    pub fn packetPolicy(self: *DropFirst) PacketPolicy {
        return .{ .ctx = self, .should_drop = shouldDrop };
    }

    fn shouldDrop(ctx: *anyopaque, _: *const Locator, _: []const u8, seq: u64) bool {
        const self: *const DropFirst = @ptrCast(@alignCast(ctx));
        return seq <= self.n;
    }
};

/// Pass all packets through (useful for parameterised test scaffolding).
pub const DropNone = struct {
    pub fn packetPolicy(self: *DropNone) PacketPolicy {
        return .{ .ctx = self, .should_drop = shouldDrop };
    }

    fn shouldDrop(_: *anyopaque, _: *const Locator, _: []const u8, _: u64) bool {
        return false;
    }
};

// ── LossyTransport ────────────────────────────────────────────────────────────

pub const LossyTransport = struct {
    inner: Transport,
    policy: PacketPolicy,
    /// Monotonically increasing send sequence (1-indexed).
    send_seq: WideValue(u64),
    /// Total packets forwarded.
    sent: WideValue(u64),
    /// Total packets dropped.
    dropped: WideValue(u64),
    /// Channels closed through the shim.
    channels_closed: WideValue(u64),

    pub fn init(
        alloc: std.mem.Allocator,
        inner: Transport,
        policy: PacketPolicy,
    ) !*LossyTransport {
        const self = try alloc.create(LossyTransport);
        self.* = .{
            .inner = inner,
            .policy = policy,
            .send_seq = WideValue(u64).init(0),
            .sent = WideValue(u64).init(0),
            .dropped = WideValue(u64).init(0),
            .channels_closed = WideValue(u64).init(0),
        };
        return self;
    }

    pub fn deinit(self: *LossyTransport, alloc: std.mem.Allocator) void {
        alloc.destroy(self);
    }

    /// The shim has no work of its own: it runs on a runtime exactly as the
    /// inner transport does, attaching it in turn.
    pub fn transport(self: *LossyTransport) Transport {
        return .{ .ctx = self, .vtable = &lossy_vtable };
    }

    // ── Vtable implementations ────────────────────────────────────────────────

    fn vtAttachBackend(ctx: *anyopaque, backend: @import("../runtime/backend.zig").ProgressBackend) anyerror!void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.attachBackend(backend);
    }

    fn vtAttachRuntime(ctx: *anyopaque, rt: *@import("../runtime/core.zig").Runtime) void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        self.inner.attachRuntime(rt);
    }

    fn vtCanReach(ctx: *anyopaque, loc: *const Locator) bool {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.vtable.can_reach(self.inner.ctx, loc);
    }

    fn vtSend(ctx: *anyopaque, loc: *const Locator, data: []const u8) anyerror!void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        const seq = self.send_seq.fetchAdd(1, .monotonic) + 1; // 1-indexed
        if (self.policy.should_drop(self.policy.ctx, loc, data, seq)) {
            _ = self.dropped.fetchAdd(1, .monotonic);
            return;
        }
        _ = self.sent.fetchAdd(1, .monotonic);
        return self.inner.vtable.send(self.inner.ctx, loc, data);
    }

    /// Forwards to the inner transport's sendOnChannel under the same drop
    /// policy and counters as vtSend — "all other vtable calls pass through
    /// unchanged" (this file's own doc comment) applies to channel sends
    /// too.
    ///
    /// Support is checked first, before touching send_seq or the drop
    /// policy at all: checking after would make whether the caller sees
    /// error.ChannelUnsupported depend on the loss sequence — a dropped
    /// attempt would silently "succeed" (never reaching the inner transport
    /// to fail), while a forwarded one would correctly fail, so the same
    /// unsupported inner transport would appear to support channels on some
    /// calls and not others (PR #84 review).
    fn vtSendOnChannel(ctx: *anyopaque, channel: iface.Channel, loc: *const Locator, data: []const u8) anyerror!void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        if (self.inner.vtable.send_on_channel == null) return error.ChannelUnsupported;
        const seq = self.send_seq.fetchAdd(1, .monotonic) + 1; // 1-indexed
        if (self.policy.should_drop(self.policy.ctx, loc, data, seq)) {
            _ = self.dropped.fetchAdd(1, .monotonic);
            return;
        }
        _ = self.sent.fetchAdd(1, .monotonic);
        return self.inner.sendOnChannel(channel, loc, data);
    }

    fn vtOpenChannel(ctx: *anyopaque, local: *const Locator, remote: *const Locator) anyerror!iface.Channel {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.openChannel(local, remote);
    }

    fn vtCloseChannel(ctx: *anyopaque, channel: iface.Channel) void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        _ = self.channels_closed.fetchAdd(1, .monotonic);
        self.inner.closeChannel(channel);
    }

    fn vtListen(ctx: *anyopaque, loc: *const Locator, h: ReceiveHandler) anyerror!void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.vtable.listen(self.inner.ctx, loc, h);
    }

    fn vtJoinMulticast(ctx: *anyopaque, loc: *const Locator) anyerror!void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.vtable.join_multicast(self.inner.ctx, loc);
    }

    fn vtLeaveMulticast(ctx: *anyopaque, loc: *const Locator) void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        self.inner.vtable.leave_multicast(self.inner.ctx, loc);
    }

    fn vtUnlisten(ctx: *anyopaque, loc: *const Locator, h: ReceiveHandler) void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        self.inner.vtable.unlisten(self.inner.ctx, loc, h);
    }

    fn vtUnicastLocators(
        ctx: *anyopaque,
        out: *std.ArrayListUnmanaged(Locator),
        alloc: std.mem.Allocator,
    ) anyerror!void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.vtable.unicast_locators(self.inner.ctx, out, alloc);
    }

    fn vtSetLocatorChangeHandler(ctx: *anyopaque, h: ?LocatorChangeHandler) void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        self.inner.vtable.set_locator_change_handler(self.inner.ctx, h);
    }

    fn vtClose(ctx: *anyopaque) void {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        self.inner.vtable.close(self.inner.ctx);
    }

    /// As its inner transport says, though this one drops silently: a test of
    /// what a reliable writer does about a loss it isn't told of.
    fn vtReportsLoss(ctx: *anyopaque, loc: *const Locator) bool {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.reportsLoss(loc);
    }

    fn vtBlocksWhenFull(ctx: *anyopaque, loc: *const Locator) bool {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        return self.inner.blocksWhenFull(loc);
    }

    /// As its inner transport says, up to what Transport.sendGather can
    /// flatten: with no send_gather of its own, so that its policy sees each
    /// message whole, this one sends nothing larger.
    fn vtMaxMessage(ctx: *anyopaque, loc: *const Locator) usize {
        const self: *LossyTransport = @ptrCast(@alignCast(ctx));
        const inner = self.inner.maxMessage(loc) orelse return 0;
        return @min(inner, Transport.max_flattened_send);
    }
};

const lossy_vtable = Transport.Vtable{
    .capabilities = .{},
    .can_reach = LossyTransport.vtCanReach,
    .send = LossyTransport.vtSend,
    .send_on_channel = LossyTransport.vtSendOnChannel,
    .open_channel = LossyTransport.vtOpenChannel,
    .close_channel = LossyTransport.vtCloseChannel,
    .listen = LossyTransport.vtListen,
    .join_multicast = LossyTransport.vtJoinMulticast,
    .leave_multicast = LossyTransport.vtLeaveMulticast,
    .unlisten = LossyTransport.vtUnlisten,
    .unicast_locators = LossyTransport.vtUnicastLocators,
    .set_locator_change_handler = LossyTransport.vtSetLocatorChangeHandler,
    .attach_backend = LossyTransport.vtAttachBackend,
    .attach_runtime = LossyTransport.vtAttachRuntime,
    .reports_loss = LossyTransport.vtReportsLoss,
    .blocks_when_full = LossyTransport.vtBlocksWhenFull,
    .max_message = LossyTransport.vtMaxMessage,
    .close = LossyTransport.vtClose,
};

// ── Tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

// Minimal inner transport that records every send() call.
const RecordingCtx = struct {
    sends: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(self: *RecordingCtx, alloc: std.mem.Allocator) void {
        for (self.sends.items) |s| alloc.free(s);
        self.sends.deinit(alloc);
    }

    fn vtSend(ctx: *anyopaque, _: *const Locator, data: []const u8) anyerror!void {
        const self: *RecordingCtx = @ptrCast(@alignCast(ctx));
        // Store a copy so the test can inspect it after the call.
        const copy = try testing.allocator.dupe(u8, data);
        try self.sends.append(testing.allocator, copy);
    }

    fn vtCanReach(_: *anyopaque, _: *const Locator) bool {
        return true;
    }
    fn vtListen(_: *anyopaque, _: *const Locator, _: ReceiveHandler) anyerror!void {}
    fn vtJoinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {}
    fn vtLeaveMulticast(_: *anyopaque, _: *const Locator) void {}
    fn vtUnlisten(_: *anyopaque, _: *const Locator, _: ReceiveHandler) void {}
    fn vtUnicastLocators(_: *anyopaque, _: *std.ArrayListUnmanaged(Locator), _: std.mem.Allocator) anyerror!void {}
    fn vtSetLocatorChangeHandler(_: *anyopaque, _: ?LocatorChangeHandler) void {}
    fn vtClose(_: *anyopaque) void {}

    const vtable = Transport.Vtable{
        .capabilities = .{},
        .can_reach = vtCanReach,
        .send = vtSend,
        .listen = vtListen,
        .join_multicast = vtJoinMulticast,
        .leave_multicast = vtLeaveMulticast,
        .unlisten = vtUnlisten,
        .unicast_locators = vtUnicastLocators,
        .set_locator_change_handler = vtSetLocatorChangeHandler,
        .close = vtClose,
    };

    pub fn transport(self: *RecordingCtx) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

const dummy_locator = Locator{ .udp_v4 = .{ .addr = .{ 127, 0, 0, 1 }, .port = 1234 } };

test "LossyTransport: the largest message is its inner transport's, up to what it can send whole" {
    const Inner = struct {
        var limit: usize = 0;
        fn vtMaxMessage(_: *anyopaque, _: *const Locator) usize {
            return limit;
        }
    };
    var rec = RecordingCtx{};
    defer rec.deinit(testing.allocator);
    var vtable = RecordingCtx.vtable;
    vtable.max_message = Inner.vtMaxMessage;
    var policy = DropNone{};
    const lossy = try LossyTransport.init(testing.allocator, .{ .ctx = &rec, .vtable = &vtable }, policy.packetPolicy());
    defer lossy.deinit(testing.allocator);
    const t = lossy.transport();

    try testing.expectEqual(@as(?usize, null), t.maxMessage(&dummy_locator));
    Inner.limit = 1000;
    try testing.expectEqual(@as(?usize, 1000), t.maxMessage(&dummy_locator));
    // An inner transport that takes 1 MiB: what it advertises, it sends.
    Inner.limit = 1024 * 1024;
    const max = t.maxMessage(&dummy_locator).?;
    try testing.expectEqual(Transport.max_flattened_send, max);
    const big = try testing.allocator.alloc(u8, max);
    defer testing.allocator.free(big);
    @memset(big, 0x5A);
    const halves = [_]iface.IoVec{ .{ .base = big.ptr, .len = max / 2 }, .{ .base = big.ptr + max / 2, .len = max - max / 2 } };
    _ = try t.sendGather(&dummy_locator, &halves);
    try testing.expectEqual(@as(usize, 1), rec.sends.items.len);
    try testing.expectEqual(max, rec.sends.items[0].len);
}

test "DropNone forwards all packets" {
    var rec = RecordingCtx{};
    defer rec.deinit(testing.allocator);

    var policy = DropNone{};
    const lossy = try LossyTransport.init(testing.allocator, rec.transport(), policy.packetPolicy());
    defer lossy.deinit(testing.allocator);
    const t = lossy.transport();

    for (0..5) |_| try t.send(&dummy_locator, &[_]u8{0xAA});

    try testing.expectEqual(@as(usize, 5), rec.sends.items.len);
    try testing.expectEqual(@as(u64, 5), lossy.sent.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), lossy.dropped.load(.monotonic));
}

test "DropEveryNth drops every Nth packet" {
    var rec = RecordingCtx{};
    defer rec.deinit(testing.allocator);

    var policy = DropEveryNth.init(3);
    const lossy = try LossyTransport.init(testing.allocator, rec.transport(), policy.packetPolicy());
    defer lossy.deinit(testing.allocator);
    const t = lossy.transport();

    // Send 9 packets; expect drops at seq 3, 6, 9 → 6 forwarded, 3 dropped.
    for (0..9) |_| try t.send(&dummy_locator, &[_]u8{0xBB});

    try testing.expectEqual(@as(usize, 6), rec.sends.items.len);
    try testing.expectEqual(@as(u64, 6), lossy.sent.load(.monotonic));
    try testing.expectEqual(@as(u64, 3), lossy.dropped.load(.monotonic));
}

test "DropEveryNth send_seq increments even for dropped packets" {
    var rec = RecordingCtx{};
    defer rec.deinit(testing.allocator);

    var policy = DropEveryNth.init(2);
    const lossy = try LossyTransport.init(testing.allocator, rec.transport(), policy.packetPolicy());
    defer lossy.deinit(testing.allocator);
    const t = lossy.transport();

    for (0..4) |_| try t.send(&dummy_locator, &[_]u8{0xCC});

    // seq 1 → forward, 2 → drop, 3 → forward, 4 → drop
    try testing.expectEqual(@as(usize, 2), rec.sends.items.len);
    try testing.expectEqual(@as(u64, 4), lossy.send_seq.load(.monotonic));
}

test "LossyTransport: pass-through methods delegate to inner" {
    var rec = RecordingCtx{};
    defer rec.deinit(testing.allocator);

    var policy = DropNone{};
    const lossy = try LossyTransport.init(testing.allocator, rec.transport(), policy.packetPolicy());
    defer lossy.deinit(testing.allocator);
    const t = lossy.transport();

    const dummy_rx = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
    };
    var rx_ctx: u8 = 0;
    const handler = ReceiveHandler{ .ctx = &rx_ctx, .on_receive = dummy_rx.f };
    // Exercise the callback itself (RecordingCtx.vtListen is a no-op stub).
    handler.on_receive(handler.ctx, &.{}, dummy_locator, iface.Channel.none);

    _ = t.canReach(&dummy_locator);
    try t.listen(&dummy_locator, handler);
    try t.joinMulticast(&dummy_locator);
    t.leaveMulticast(&dummy_locator);
    t.unlisten(&dummy_locator, handler);
    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(testing.allocator);
    try t.unicastLocators(&locs, testing.allocator);
    t.setLocatorChangeHandler(null);
    t.close();
}

const ChannelCtx = struct {
    opened: ?Locator = null,
    closed: ?iface.Channel = null,

    fn vtOpenChannel(ctx: *anyopaque, _: *const Locator, remote: *const Locator) anyerror!iface.Channel {
        const self: *ChannelCtx = @ptrCast(@alignCast(ctx));
        self.opened = remote.*;
        return .{ .token = 3, .generation = 9 };
    }
    fn vtCloseChannel(ctx: *anyopaque, channel: iface.Channel) void {
        const self: *ChannelCtx = @ptrCast(@alignCast(ctx));
        self.closed = channel;
    }

    const vtable = blk: {
        var v = RecordingCtx.vtable;
        v.open_channel = vtOpenChannel;
        v.close_channel = vtCloseChannel;
        break :blk v;
    };

    fn transport(self: *ChannelCtx) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "LossyTransport: opening and closing channels go to the inner transport" {
    var inner = ChannelCtx{};
    var policy = DropNone{};
    const lossy = try LossyTransport.init(testing.allocator, inner.transport(), policy.packetPolicy());
    defer lossy.deinit(testing.allocator);
    const t = lossy.transport();
    const channel = try t.openChannel(&dummy_locator, &dummy_locator);
    try testing.expectEqual(iface.Channel{ .token = 3, .generation = 9 }, channel);
    try testing.expect(inner.opened.?.eql(dummy_locator));
    t.closeChannel(channel);
    try testing.expectEqual(channel, inner.closed.?);

    // An inner transport without channels still says so through the wrapper.
    var rec = RecordingCtx{};
    const plain = try LossyTransport.init(testing.allocator, rec.transport(), policy.packetPolicy());
    defer plain.deinit(testing.allocator);
    try testing.expectError(error.ChannelUnsupported, plain.transport().openChannel(&dummy_locator, &dummy_locator));
    plain.transport().closeChannel(channel);
}
