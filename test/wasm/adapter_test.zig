const std = @import("std");
const dds = @import("zzdds");
const wasm = @import("zzdds_wasm");

const MockOps = struct {
    sent_count: usize = 0,
    last_ip: [4]u8 = .{ 0, 0, 0, 0 },
    last_port: u16 = 0,
    last_len: usize = 0,
    last_buf: [2048]u8 = undefined,
    fail_mode: wasm.SendResult = .ok,

    pub fn sendDatagram(self: *MockOps, dest_ip: [4]u8, dest_port: u16, data: []const u8) wasm.SendResult {
        if (self.fail_mode != .ok) return self.fail_mode;
        self.sent_count += 1;
        self.last_ip = dest_ip;
        self.last_port = dest_port;
        self.last_len = @min(data.len, self.last_buf.len);
        @memcpy(self.last_buf[0..self.last_len], data[0..self.last_len]);
        return .ok;
    }
};

test "RxRing push/peek/pop, empty pop, wraparound, and overflow accounting" {
    var ring = wasm.RxRing(2, 16).init();
    try std.testing.expect(ring.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), ring.len());
    try std.testing.expect(ring.peek() == null);
    ring.pop(); // no-op when empty

    try std.testing.expect(ring.push(.{ 10, 0, 0, 2 }, 7410, "hello"));
    try std.testing.expectEqual(@as(usize, 1), ring.len());
    try std.testing.expect(ring.push(.{ 10, 0, 0, 3 }, 7411, "world"));
    try std.testing.expectEqual(@as(usize, 2), ring.len());

    // Full drop
    try std.testing.expect(!ring.push(.{ 10, 0, 0, 4 }, 7412, "drop"));
    // Oversize drop
    try std.testing.expect(!ring.push(.{ 10, 0, 0, 4 }, 7412, "0123456789abcdefX"));

    try std.testing.expectEqual(@as(u32, 1), ring.stats.rx_dropped_full);
    try std.testing.expectEqual(@as(u32, 1), ring.stats.rx_dropped_oversize);
    try std.testing.expectEqual(@as(usize, 2), ring.stats.high_water);
    try std.testing.expectEqual(@as(u64, 2), ring.stats.rx_packets);
    try std.testing.expectEqual(@as(u64, 10), ring.stats.rx_bytes);

    const s1 = ring.peek().?;
    try std.testing.expectEqualStrings("hello", s1.slice());
    try std.testing.expectEqual(@as(u16, 7410), s1.src_port);
    ring.pop();

    // Wraparound push
    try std.testing.expect(ring.push(.{ 10, 0, 0, 5 }, 7413, "wrap"));
    const s2 = ring.peek().?;
    try std.testing.expectEqualStrings("world", s2.slice());
    ring.pop();

    const s3 = ring.peek().?;
    try std.testing.expectEqualStrings("wrap", s3.slice());
    ring.pop();
    try std.testing.expect(ring.isEmpty());
}

test "WsUdpTransport send, sendGather, errors, handlers, locators, and close" {
    var ops: MockOps = .{};
    const Tr = wasm.WsUdpTransport(MockOps, .{
        .max_handlers = 2,
        .rx_ring_slots = 4,
        .rx_slot_bytes = 64,
        .max_tx_datagram = 16,
    });
    var tr = Tr.init(&ops, .{ 10, 0, 0, 2 }, 7410);
    var pb = wasm.WasmProgressBackend(Tr).init(&tr);
    pb.bindTransportWake();

    const t = tr.transport();
    const loc = dds.transport.Locator.udp4(.{ 239, 255, 0, 1 }, 7400);
    const inv: dds.transport.Locator = .invalid;
    try std.testing.expect(t.canReach(&loc));
    try std.testing.expect(!t.canReach(&inv));
    try std.testing.expect(!tr.hasPendingRx());

    // Direct send + error paths
    try t.send(&loc, "RTPS-hello");
    try std.testing.expectEqual(@as(usize, 1), ops.sent_count);
    try std.testing.expectEqualStrings("RTPS-hello", ops.last_buf[0..ops.last_len]);
    try std.testing.expectError(error.UnsupportedLocator, t.send(&inv, "x"));

    ops.fail_mode = .would_block;
    try std.testing.expectError(error.WouldBlock, t.send(&loc, "x"));
    ops.fail_mode = .err;
    try std.testing.expectError(error.SendFailed, t.send(&loc, "x"));
    ops.fail_mode = .ok;

    // Gather send + error paths
    const p1 = "RTPS";
    const p2 = "-gather";
    const iovecs = [_]dds.transport.IoVec{
        .{ .base = p1.ptr, .len = p1.len },
        .{ .base = p2.ptr, .len = p2.len },
    };
    try std.testing.expectEqual(dds.transport.SendOutcome.completed, try t.sendGather(&loc, &iovecs));
    try std.testing.expectEqualStrings("RTPS-gather", ops.last_buf[0..ops.last_len]);

    try std.testing.expectError(error.UnsupportedLocator, t.sendGather(&inv, &iovecs));
    const big = "0123456789abcdefX";
    const big_iov = [_]dds.transport.IoVec{.{ .base = big.ptr, .len = big.len }};
    try std.testing.expectError(error.MessageTooBig, t.sendGather(&loc, &big_iov));

    ops.fail_mode = .would_block;
    try std.testing.expectEqual(dds.transport.SendOutcome.would_block, try t.sendGather(&loc, &iovecs));
    ops.fail_mode = .err;
    try std.testing.expectError(error.SendFailed, t.sendGather(&loc, &iovecs));
    ops.fail_mode = .ok;

    try std.testing.expectEqual(@as(u64, 2), tr.txStats().tx_packets);
    try std.testing.expectEqual(@as(u32, 2), tr.txStats().tx_would_block);
    try std.testing.expectEqual(@as(u32, 3), tr.txStats().tx_errors);

    // Multicast no-ops + unicast locators
    try t.joinMulticast(&loc);
    t.leaveMulticast(&loc);
    var locs: std.ArrayListUnmanaged(dds.transport.Locator) = .empty;
    defer locs.deinit(std.testing.allocator);
    try t.unicastLocators(&locs, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), locs.items.len);
    try std.testing.expectEqual(@as(u16, 7410), locs.items[0].udp_v4.port);

    // Receive handler registration, dedup, capacity, unlisten, and budget draining
    const RecvCtx = struct {
        received: usize = 0,
        last_port: u16 = 0,
        fn onRecv(ctx: *anyopaque, data: []const u8, src: dds.transport.Locator, _: dds.transport.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.received += data.len;
            self.last_port = src.udp_v4.port;
        }
    };
    var r1: RecvCtx = .{};
    var r2: RecvCtx = .{};
    var r3: RecvCtx = .{};
    const h1: dds.transport.ReceiveHandler = .{ .ctx = &r1, .on_receive = RecvCtx.onRecv };
    const h2: dds.transport.ReceiveHandler = .{ .ctx = &r2, .on_receive = RecvCtx.onRecv };
    const h3: dds.transport.ReceiveHandler = .{ .ctx = &r3, .on_receive = RecvCtx.onRecv };

    try t.listen(&loc, h1);
    try t.listen(&loc, h1); // duplicate ignored
    try t.listen(&loc, h2);
    try std.testing.expectError(error.TooManyHandlers, t.listen(&loc, h3));

    try std.testing.expect(tr.onRecvDatagram(.{ 10, 0, 0, 9 }, 7422, "pkt-1"));
    try std.testing.expect(tr.onRecvDatagram(.{ 10, 0, 0, 9 }, 7423, "pkt-2"));
    try std.testing.expect(tr.hasPendingRx());
    try std.testing.expectEqual(@as(u64, 2), tr.rxStats().rx_packets);

    // ProgressBackend hooks (prepareWait, wait, wakeAll, service with budget=1)
    const pbi = pb.progressBackend();
    const tok = pbi.prepareWait();
    pbi.wait(null, tok);
    pbi.wakeAll();
    try std.testing.expect(pbi.prepareWait() != tok);

    const res1 = pbi.service(1);
    try std.testing.expectEqual(@as(u32, 1), res1.serviced);
    try std.testing.expect(res1.more);
    try std.testing.expectEqual(@as(usize, 5), r1.received);
    try std.testing.expectEqual(@as(usize, 5), r2.received);
    try std.testing.expectEqual(@as(u16, 7422), r1.last_port);

    t.unlisten(&loc, h2);
    const res2 = pbi.service(4);
    try std.testing.expectEqual(@as(u32, 1), res2.serviced);
    try std.testing.expect(!res2.more);
    try std.testing.expectEqual(@as(usize, 10), r1.received);
    try std.testing.expectEqual(@as(usize, 5), r2.received);

    // Locator change notification (only fires when changed)
    const LcCtx = struct {
        changes: u32 = 0,
        fn onChange(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.changes += 1;
        }
    };
    var lc: LcCtx = .{};
    t.setLocatorChangeHandler(.{ .ctx = &lc, .on_change = LcCtx.onChange });
    tr.setLocalLocator(.{ 10, 0, 0, 2 }, 7410); // unchanged
    try std.testing.expectEqual(@as(u32, 0), lc.changes);
    tr.setLocalLocator(.{ 192, 168, 1, 50 }, 7415);
    try std.testing.expectEqual(@as(u32, 1), lc.changes);

    // Close prevents further listen/send/recv
    t.close();
    try std.testing.expect(!tr.onRecvDatagram(.{ 10, 0, 0, 9 }, 7424, "after-close"));
    try std.testing.expectError(error.Closed, t.send(&loc, "x"));
    try std.testing.expectError(error.Closed, t.sendGather(&loc, &iovecs));
    try std.testing.expectError(error.Closed, t.listen(&loc, h1));
}

test "wasm_host nextDelayMs and exportAllocator" {
    var scripted = dds.runtime.ScriptedBackend.init(10_000_000);
    var rt = dds.runtime.Runtime.init(scripted.clock(), scripted.backend(), .{ .mode = .manual });
    defer {
        rt.releaseOwner();
        rt.deinit();
    }

    // No timer armed -> -1
    try std.testing.expectEqual(@as(i32, -1), wasm.wasm_host.nextDelayMs(&rt, 10_000_000, 250));

    var ctx = dds.runtime.Context.init(&rt, 4);
    defer ctx.deinit();
    const Cb = struct {
        fn onTimer(_: *dds.runtime.Timer, _: *dds.runtime.Turn) void {}
    };
    var timer = dds.runtime.Timer.init(&ctx, Cb.onTimer);
    _ = rt.armTimer(&timer, 15_500_000);

    // Future deadline within max_ms -> rounded up to 6 ms
    try std.testing.expectEqual(@as(i32, 6), wasm.wasm_host.nextDelayMs(&rt, 10_000_000, 250));
    // Clamped to max_ms
    try std.testing.expectEqual(@as(i32, 3), wasm.wasm_host.nextDelayMs(&rt, 10_000_000, 3));
    // Already due -> 0
    try std.testing.expectEqual(@as(i32, 0), wasm.wasm_host.nextDelayMs(&rt, 20_000_000, 250));
    rt.cancelTimer(&timer);

    // exportAllocator
    const AE = wasm.wasm_host.exportAllocator(std.testing.allocator);
    try std.testing.expect(AE.wasmAlloc(0) == null);
    const p = AE.wasmAlloc(32).?;
    p[0] = 0xAA;
    p[31] = 0x55;
    AE.wasmFree(p, 32);
    AE.wasmFree(null, 32);
    AE.wasmFree(p, 0);
}
