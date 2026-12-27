const std = @import("std");
const builtin = @import("builtin");
const zzdds = @import("zzdds");
const tcp_mod = zzdds.tcp_transport;
const TcpTransport = tcp_mod.TcpTransport;
const iface = zzdds.transport;
const Locator = iface.Locator;
const LocatorWire = iface.LocatorWire;
const LocatorKind = iface.LocatorKind;
const ReceiveHandler = iface.ReceiveHandler;
const time_mod = zzdds.util.time;
const HostedPoll = zzdds.runtime.testing.HostedPoll;
const ManualPoll = zzdds.runtime.testing.ManualPoll;

const testing = std.testing;

fn sleepMs(ms: u64) void {
    time_mod.sleepNs(ms * std.time.ns_per_ms);
}

const Mutex = zzdds.util.mutex.Mutex;
const Condvar = zzdds.util.condvar.Condvar;

/// Thread-safe event counter backed by a mutex + condition variable.
/// The receive-thread callback calls post(); the test thread calls waitFor(n)
/// which blocks until the count reaches n.  No polling, no fixed sleeps.
const Latch = struct {
    mu: Mutex = .{},
    cond: Condvar = .{},
    n: usize = 0,

    fn post(self: *Latch) void {
        self.mu.lock();
        self.n += 1;
        self.mu.unlock();
        self.cond.signal();
    }

    fn waitFor(self: *Latch, expected: usize) void {
        self.mu.lock();
        defer self.mu.unlock();
        while (self.n < expected) self.cond.wait(&self.mu);
    }
};

/// Receive handler that posts to a Latch on every message.  Used by tests that
/// only care about delivery count, not payload.
const LatchCounter = struct {
    latch: *Latch,
    fn f(ctx: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.latch.post();
    }
    fn handler(self: *@This()) ReceiveHandler {
        return .{ .ctx = self, .on_receive = f };
    }
};

/// Captures the Channel and src Locator from the first on_receive call, and
/// posts to a Latch. Used by sendOnChannel tests that need to reply on the
/// exact channel a message arrived on.
const ChannelCapture = struct {
    latch: Latch = .{},
    channel: iface.Channel = iface.Channel.none,
    src: Locator = .invalid,

    fn onRecv(ctx: *anyopaque, _: []const u8, src: Locator, channel: iface.Channel) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.channel = channel;
        self.src = src;
        self.latch.post();
    }
    fn handler(self: *@This()) ReceiveHandler {
        return .{ .ctx = self, .on_receive = onRecv };
    }
};

/// Like ChannelCapture, but also captures on_channel_closed.
const ChannelLifecycle = struct {
    recv_latch: Latch = .{},
    closed_latch: Latch = .{},
    channel: iface.Channel = iface.Channel.none,
    closed_channel: iface.Channel = iface.Channel.none,
    src: Locator = .invalid,

    fn onRecv(ctx: *anyopaque, _: []const u8, src: Locator, channel: iface.Channel) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.channel = channel;
        self.src = src;
        self.recv_latch.post();
    }
    fn onClosed(ctx: *anyopaque, channel: iface.Channel) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.closed_channel = channel;
        self.closed_latch.post();
    }
    fn handler(self: *@This()) ReceiveHandler {
        return .{ .ctx = self, .on_receive = onRecv, .on_channel_closed = onClosed };
    }
};

/// Listen on port 0 (IPv4 loopback), return the OS-assigned port.
fn listenAndGetPort(t: iface.Transport, h: ReceiveHandler, alloc: std.mem.Allocator) !u16 {
    const loc = Locator.tcp4(.{ 127, 0, 0, 1 }, 0);
    try t.listen(&loc, h);
    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(alloc);
    try t.unicastLocators(&locs, alloc);
    return locs.items[0].tcp_v4.port;
}

/// Listen on port 0 (IPv6 loopback ::1), return the OS-assigned port.
fn listenAndGetPortV6(t: iface.Transport, h: ReceiveHandler, alloc: std.mem.Allocator) !u16 {
    var lo6 = std.mem.zeroes([16]u8);
    lo6[15] = 1; // ::1
    const loc = Locator.tcp6(lo6, 0);
    try t.listen(&loc, h);
    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(alloc);
    try t.unicastLocators(&locs, alloc);
    return locs.items[0].tcp_v6.port;
}

// ── LocatorWire round-trip for TCP locator kinds ──────────────────────────────

test "LocatorWire tcp_v4 round-trip" {
    const loc = Locator.tcp4(.{ 10, 0, 0, 1 }, 57000);
    const wire = loc.toRtpsWire();
    try testing.expectEqual(LocatorKind.tcp_v4, wire.kind);
    try testing.expectEqual(@as(u32, 57000), wire.port);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, wire.address[12..16].*);

    const back = wire.toLocator();
    try testing.expect(back.eql(loc));
}

test "LocatorWire tcp_v6 round-trip" {
    var addr: [16]u8 = std.mem.zeroes([16]u8);
    addr[15] = 1; // ::1
    const loc = Locator.tcp6(addr, 57001);
    const wire = loc.toRtpsWire();
    try testing.expectEqual(LocatorKind.tcp_v6, wire.kind);
    try testing.expectEqual(@as(u32, 57001), wire.port);
    try testing.expectEqualSlices(u8, &addr, &wire.address);

    const back = wire.toLocator();
    try testing.expect(back.eql(loc));
}

test "Locator.wireKind tcp_v4 and tcp_v6" {
    try testing.expectEqual(LocatorKind.tcp_v4, Locator.tcp4(.{ 1, 2, 3, 4 }, 100).wireKind());
    try testing.expectEqual(LocatorKind.tcp_v6, Locator.tcp6(std.mem.zeroes([16]u8), 200).wireKind());
}

test "TcpTransport.vtCanReach returns true for tcp, false for udp" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const t_ptr = try TcpTransport.init(alloc, .{});
    defer t_ptr.deinit();
    try t_ptr.transport().attachBackend(hp.backend());
    const t = t_ptr.transport();

    try testing.expect(t.canReach(&Locator.tcp4(.{ 127, 0, 0, 1 }, 0)));
    try testing.expect(t.canReach(&Locator.tcp6(std.mem.zeroes([16]u8), 0)));
    try testing.expect(!t.canReach(&Locator.udp4(.{ 127, 0, 0, 1 }, 7400)));
    try testing.expect(!t.canReach(&Locator{ .shmem = .{ .host = 0, .key = 0, .version = 0 } }));
}

// ── RTPS-TCP framing: send + receive a message ────────────────────────────────

test "tcp transport: loopback send and receive" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var received: []u8 = &.{};
    var recv_count: usize = 0;

    var recv_latch = Latch{};
    const Ctx = struct {
        buf: *[]u8,
        count: *usize,
        alloc: std.mem.Allocator,
        latch: *Latch,

        fn onRecv(ctx: *anyopaque, data: []const u8, _: Locator, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.alloc.free(self.buf.*);
            self.buf.* = self.alloc.dupe(u8, data) catch &.{};
            self.count.* += 1;
            self.latch.post();
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = onRecv };
        }
    };
    var ctx = Ctx{ .buf = &received, .count = &recv_count, .alloc = alloc, .latch = &recv_latch };

    const port = try listenAndGetPort(st, ctx.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), ctx.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    const payload = "Hello RTPS-TCP";
    try ct.send(&dest, payload);

    recv_latch.waitFor(1);

    try testing.expectEqual(@as(usize, 1), recv_count);
    try testing.expectEqualSlices(u8, payload, received);

    alloc.free(received);
}

// ── Multiple handlers on the same port (fan-out) ──────────────────────────────

test "tcp transport: fan-out to two handlers" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var latch_a = Latch{};
    var latch_b = Latch{};
    var ca = LatchCounter{ .latch = &latch_a };
    var cb = LatchCounter{ .latch = &latch_b };

    const port = try listenAndGetPort(st, ca.handler(), alloc);
    const listen_loc = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    defer st.unlisten(&listen_loc, ca.handler());

    // Second handler on the same port.
    try st.listen(&listen_loc, cb.handler());
    defer st.unlisten(&listen_loc, cb.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    try ct.send(&dest, "ping");
    latch_a.waitFor(1);
    latch_b.waitFor(1);

    try testing.expectEqual(@as(usize, 1), latch_a.n);
    try testing.expectEqual(@as(usize, 1), latch_b.n);

    // Unlisten A; only B receives subsequent messages.
    st.unlisten(&listen_loc, ca.handler());
    try ct.send(&dest, "pong");
    latch_b.waitFor(2);
    try testing.expectEqual(@as(usize, 1), latch_a.n);
    try testing.expectEqual(@as(usize, 2), latch_b.n);
}

/// A one-shot event.
const Event = struct {
    mu: Mutex = .{},
    cond: Condvar = .{},
    is_set: bool = false,

    fn set(self: *Event) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.is_set = true;
        self.cond.broadcast();
    }

    fn wait(self: *Event) void {
        self.mu.lock();
        defer self.mu.unlock();
        while (!self.is_set) self.cond.wait(&self.mu);
    }

    /// Whether it was set within `timeout_ns`.
    fn waitFor(self: *Event, timeout_ns: u64) bool {
        self.mu.lock();
        defer self.mu.unlock();
        if (!self.is_set) self.cond.timedWaitNs(&self.mu, timeout_ns) catch {};
        return self.is_set;
    }
};

test "tcp transport: unlisten of a handler waits for a dispatch still calling it" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    const Blocking = struct {
        entered: Event = .{},
        release: Event = .{},
        finished: std.atomic.Value(bool) = .init(false),
        fn f(ctx: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.finished.load(.acquire)) return;
            self.entered.set();
            self.release.wait();
            self.finished.store(true, .release);
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = f };
        }
    };
    const Ignore = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
    };
    var other: u8 = 0;
    const keep: ReceiveHandler = .{ .ctx = &other, .on_receive = Ignore.f };
    var blocking: Blocking = .{};
    // The transport keeps a handler, so unlisten closes no listener.
    const port = try listenAndGetPort(st, keep, alloc);
    const listen_loc = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    defer st.unlisten(&listen_loc, keep);
    try st.listen(&listen_loc, blocking.handler());

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    try client.transport().send(&listen_loc, "ping");
    blocking.entered.wait();

    const Unlisten = struct {
        done: Event = .{},
        finished_first: bool = false,
        fn run(self: *@This(), t: iface.Transport, loc: *const Locator, h: ReceiveHandler, b: *Blocking) void {
            t.unlisten(loc, h);
            self.finished_first = b.finished.load(.acquire);
            self.done.set();
        }
    };
    var un: Unlisten = .{};
    const thread = try std.Thread.spawn(.{}, Unlisten.run, .{ &un, st, &listen_loc, blocking.handler(), &blocking });
    // Without the wait, unlisten returns while the callback is still blocked.
    const returned_early = un.done.waitFor(200 * std.time.ns_per_ms);
    blocking.release.set();
    thread.join();
    try testing.expect(!returned_early);
    try testing.expect(un.finished_first);
}

test "tcp transport: a handler may unlisten itself from its own callback" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());

    const SelfRemoving = struct {
        transport: iface.Transport,
        loc: Locator = undefined,
        done: Event = .{},
        fn f(ctx: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.done.waitFor(0)) return;
            self.transport.unlisten(&self.loc, self.handler());
            self.done.set();
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = f };
        }
    };
    var other: u8 = 0;
    const Ignore = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
    };
    const keep: ReceiveHandler = .{ .ctx = &other, .on_receive = Ignore.f };
    const port = try listenAndGetPort(server.transport(), keep, alloc);
    var h: SelfRemoving = .{ .transport = server.transport(), .loc = Locator.tcp4(.{ 127, 0, 0, 1 }, port) };
    defer server.transport().unlisten(&h.loc, keep);
    try server.transport().listen(&h.loc, h.handler());

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    try client.transport().send(&h.loc, "ping");
    // Returns: the dispatch calling it does not wait for itself.
    h.done.wait();
}

test "tcp transport: a handler unlistening itself on one thread returns once another thread's dispatch ends" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();
    var capture = ChannelCapture{};
    const port = try listenAndGetPort(st, capture.handler(), alloc);
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    defer st.unlisten(&dest, capture.handler());

    const Blocking = struct {
        entered: Event = .{},
        release: Event = .{},
        fn f(ctx: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.entered.waitFor(0)) return;
            self.entered.set();
            self.release.wait();
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = f };
        }
    };
    // Told its channel closed, it waits for `go`, then unlistens itself.
    const SelfRemoving = struct {
        transport: iface.Transport,
        loc: Locator = undefined,
        closed_seen: Event = .{},
        go: Event = .{},
        unlistening: Event = .{},
        done: Event = .{},
        fn ignore(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        fn closed(ctx: *anyopaque, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.closed_seen.waitFor(0)) return;
            self.closed_seen.set();
            self.go.wait();
            self.unlistening.set();
            self.transport.unlisten(&self.loc, self.handler());
            self.done.set();
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = ignore, .on_channel_closed = closed };
        }
    };
    const client = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();
    var blocking: Blocking = .{};
    const client_port = try listenAndGetPort(ct, blocking.handler(), alloc);
    const client_loc = Locator.tcp4(.{ 127, 0, 0, 1 }, client_port);
    defer ct.unlisten(&client_loc, blocking.handler());
    var removing: SelfRemoving = .{ .transport = ct, .loc = client_loc };
    try ct.listen(&client_loc, removing.handler());

    const first = try ct.openChannel(&dest, &dest);
    try ct.sendOnChannel(first, &dest, "first");
    capture.latch.waitFor(1);
    const reply_channel = capture.channel;
    const reply_src = capture.src;
    const second = try ct.openChannel(&dest, &dest);

    // Closing the second, on another thread, tells its handlers there,
    // off the backend's thread.
    const Close = struct {
        fn run(t: iface.Transport, ch: iface.Channel) void {
            t.closeChannel(ch);
        }
    };
    const thread = try std.Thread.spawn(.{}, Close.run, .{ ct, second });
    removing.closed_seen.wait();
    // Meanwhile a reply on the first blocks in a dispatch on the backend's.
    try st.sendOnChannel(reply_channel, &reply_src, "pong");
    blocking.entered.wait();
    // The handler unlistens itself, and waits for that dispatch.
    removing.go.set();
    removing.unlistening.wait();
    // Time for it to start waiting: released earlier, the blocked dispatch
    // ends before the wait, and the test passes without showing the wake.
    var never: Event = .{};
    _ = never.waitFor(100 * std.time.ns_per_ms);
    blocking.release.set();
    // Without a wake as the count falls to the waiter's own, it never returns.
    const returned = removing.done.waitFor(10 * std.time.ns_per_s);
    thread.join();
    try testing.expect(returned);
}

// ── Connection reuse by host ──────────────────────────────────────────────────

test "tcp transport: default does not reuse by host" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    var latch_a = Latch{};
    var latch_b = Latch{};
    var ca = LatchCounter{ .latch = &latch_a };
    var cb = LatchCounter{ .latch = &latch_b };

    const server_a = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server_a.deinit();
    try server_a.transport().attachBackend(hp.backend());
    const server_b = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server_b.deinit();
    try server_b.transport().attachBackend(hp.backend());

    const port_a = try listenAndGetPort(server_a.transport(), ca.handler(), alloc);
    const port_b = try listenAndGetPort(server_b.transport(), cb.handler(), alloc);

    defer server_a.transport().unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port_a), ca.handler());
    defer server_b.transport().unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port_b), cb.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const loc_a = Locator.tcp4(.{ 127, 0, 0, 1 }, port_a);
    const loc_b = Locator.tcp4(.{ 127, 0, 0, 1 }, port_b);

    try ct.send(&loc_a, "a");
    try ct.send(&loc_b, "b");
    latch_a.waitFor(1);
    latch_b.waitFor(1);

    try testing.expectEqual(@as(usize, 1), latch_a.n);
    try testing.expectEqual(@as(usize, 1), latch_b.n);
    {
        client.conn_mu.lock();
        defer client.conn_mu.unlock();
        try testing.expectEqual(@as(usize, 2), client.connections.count());
    }
}

test "tcp transport: connection reuse by host is opt-in" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    var latch_a = Latch{};
    var latch_b = Latch{};
    var ca = LatchCounter{ .latch = &latch_a };
    var cb = LatchCounter{ .latch = &latch_b };

    const server_a = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server_a.deinit();
    try server_a.transport().attachBackend(hp.backend());
    const server_b = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server_b.deinit();
    try server_b.transport().attachBackend(hp.backend());

    const port_a = try listenAndGetPort(server_a.transport(), ca.handler(), alloc);
    const port_b = try listenAndGetPort(server_b.transport(), cb.handler(), alloc);

    defer server_a.transport().unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port_a), ca.handler());
    defer server_b.transport().unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port_b), cb.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{ .reuse_connection_by_host = true });
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const loc_a = Locator.tcp4(.{ 127, 0, 0, 1 }, port_a);
    const loc_b = Locator.tcp4(.{ 127, 0, 0, 1 }, port_b);

    try sendEventually(ct, &loc_a, "discovery");
    try sendEventually(ct, &loc_b, "data");
    latch_a.waitFor(2);

    try testing.expectEqual(@as(usize, 2), latch_a.n);
    try testing.expectEqual(@as(usize, 0), latch_b.n);
    {
        client.conn_mu.lock();
        defer client.conn_mu.unlock();
        try testing.expectEqual(@as(usize, 1), client.connections.count());
    }
}

// ── vtListen: UnsupportedLocator for non-TCP locator ─────────────────────────

test "tcp transport: listening or sending without a progress backend fails: nothing would service it" {
    const tcp = try TcpTransport.init(testing.allocator, .{ .bind_address = "127.0.0.1" });
    defer tcp.deinit();
    const t = tcp.transport();
    var latch = Latch{};
    var counter = LatchCounter{ .latch = &latch };
    try testing.expectError(error.NoProgressBackend, t.listen(&Locator.tcp4(.{ 127, 0, 0, 1 }, 0), counter.handler()));
    try testing.expectError(error.NoProgressBackend, t.send(&Locator.tcp4(.{ 127, 0, 0, 1 }, 9), "ping"));
    try testing.expectEqual(@as(usize, 0), tcp.channels.liveCount());
}

test "tcp transport: vtListen rejects non-TCP locator" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const t_ptr = try TcpTransport.init(alloc, .{});
    defer t_ptr.deinit();
    try t_ptr.transport().attachBackend(hp.backend());
    const t = t_ptr.transport();

    var sentinel: u8 = 0;
    const h = ReceiveHandler{
        .ctx = &sentinel,
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    };
    try testing.expectError(error.UnsupportedLocator, t.listen(&Locator.udp4(.{ 0, 0, 0, 0 }, 7400), h));
}

// ── vtUnicastLocators: empty before listen, populated after ──────────────────

test "tcp transport: unicastLocators before and after listen" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(alloc);

    try t.unicastLocators(&locs, alloc);
    try testing.expectEqual(@as(usize, 0), locs.items.len);

    var sentinel: u8 = 0;
    const h = ReceiveHandler{
        .ctx = &sentinel,
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    };
    const listen_loc = Locator.tcp4(.{ 127, 0, 0, 1 }, 0);
    try t.listen(&listen_loc, h);

    try t.unicastLocators(&locs, alloc);
    try testing.expectEqual(@as(usize, 1), locs.items.len);
    try testing.expectEqual(@as(u8, 127), locs.items[0].tcp_v4.addr[0]);
    try testing.expect(locs.items[0].tcp_v4.port > 0);
}

test "tcp transport: unlisten last handler stops listener" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var sentinel: u8 = 0;
    const h = ReceiveHandler{
        .ctx = &sentinel,
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    };

    const port = try listenAndGetPort(t, h, alloc);
    const listen_loc = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    t.unlisten(&listen_loc, h);

    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(alloc);
    try t.unicastLocators(&locs, alloc);
    try testing.expectEqual(@as(usize, 0), locs.items.len);

    // Windows can complete a connect/send briefly after closing a listening
    // socket. The portable contract here is that the transport no longer
    // advertises a listener after the final handler is removed.
    if (builtin.os.tag != .windows) {
        const client = try TcpTransport.init(alloc, .{});
        defer client.deinit();
        try client.transport().attachBackend(hp.backend());
        try expectDialRefused(client, &listen_loc);
    }
}

// ── vtClose via Transport interface ──────────────────────────────────────────

test "tcp transport: vtClose tears down via vtable" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();
    t.close(); // calls deinit(); do NOT call tcp.deinit() again
}

// ── vtJoinMulticast / vtLeaveMulticast ────────────────────────────────────────

test "tcp transport: joinMulticast returns UnsupportedOperation" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();
    const mc = Locator.udp4(.{ 239, 255, 0, 1 }, 7400);
    try testing.expectError(error.UnsupportedOperation, t.joinMulticast(&mc));
}

test "tcp transport: leaveMulticast is a no-op" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();
    const mc = Locator.udp4(.{ 239, 255, 0, 1 }, 7400);
    t.leaveMulticast(&mc); // must not crash
}

// ── vtSetLocatorChangeHandler ─────────────────────────────────────────────────

test "tcp transport: vtSetLocatorChangeHandler sets and clears" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var fired: bool = false;
    const h = iface.LocatorChangeHandler{
        .ctx = &fired,
        .on_change = struct {
            fn f(ctx: *anyopaque) void {
                const b: *bool = @ptrCast(@alignCast(ctx));
                b.* = true;
            }
        }.f,
    };
    t.setLocatorChangeHandler(h);
    try testing.expect(tcp.locator_change_handler != null);
    t.setLocatorChangeHandler(null);
    try testing.expect(tcp.locator_change_handler == null);
}

// ── vtListen PortConflict rolls back handler ──────────────────────────────────

test "tcp transport: vtListen PortConflict rolls back handler" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var sentinel_a: u8 = 0;
    var sentinel_b: u8 = 0;
    const noop = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
    }.f;
    const ha = iface.ReceiveHandler{ .ctx = &sentinel_a, .on_receive = noop };
    const hb = iface.ReceiveHandler{ .ctx = &sentinel_b, .on_receive = noop };

    // First listen: binds to an OS-assigned port.
    const port = try listenAndGetPort(t, ha, alloc);
    defer t.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), ha);

    // Listen on a different port — must return PortConflict and NOT register hb.
    const conflict_loc = Locator.tcp4(.{ 127, 0, 0, 1 }, port +% 1);
    try testing.expectError(error.PortConflict, t.listen(&conflict_loc, hb));

    // handlers list must still contain only ha.
    tcp.handler_mu.lock();
    defer tcp.handler_mu.unlock();
    try testing.expectEqual(@as(usize, 1), tcp.handlers.items.len);
    try testing.expectEqual(sentinel_a, @as(*u8, @ptrCast(@alignCast(tcp.handlers.items[0].ctx))).*);
}

test "tcp transport: vtListen rejects different address family on active listener" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var sentinel_a: u8 = 0;
    var sentinel_b: u8 = 0;
    const noop = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
    }.f;
    const ha = iface.ReceiveHandler{ .ctx = &sentinel_a, .on_receive = noop };
    const hb = iface.ReceiveHandler{ .ctx = &sentinel_b, .on_receive = noop };

    const port = try listenAndGetPort(t, ha, alloc);
    defer t.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), ha);

    var lo6 = std.mem.zeroes([16]u8);
    lo6[15] = 1;
    try testing.expectError(error.PortConflict, t.listen(&Locator.tcp6(lo6, port), hb));
}

test "tcp transport: vtListen rejects more than 64 handlers" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var ctxs: [65]u8 = undefined;
    const noop = struct {
        fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
    }.f;

    var loc = Locator.tcp4(.{ 127, 0, 0, 1 }, 0);
    try t.listen(&loc, .{ .ctx = &ctxs[0], .on_receive = noop });
    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(alloc);
    try t.unicastLocators(&locs, alloc);
    loc = Locator.tcp4(.{ 127, 0, 0, 1 }, locs.items[0].tcp_v4.port);

    var i: usize = 1;
    while (i < 64) : (i += 1) {
        try t.listen(&loc, .{ .ctx = &ctxs[i], .on_receive = noop });
    }
    try testing.expectError(error.TooManyHandlers, t.listen(&loc, .{ .ctx = &ctxs[64], .on_receive = noop }));
}

// ── MessageTooLarge on oversized send ─────────────────────────────────────────

test "tcp transport: vtSend rejects empty message" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 1);
    try testing.expectError(error.EmptyMessage, t.send(&dest, &.{}));
}

test "tcp transport: vtSend rejects message larger than MAX_MSG_LEN" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    // Fake oversized slice: size check fires before any I/O so the pointer is never read.
    const ptr: [*]const u8 = @ptrFromInt(0x1000);
    const huge: []const u8 = ptr[0 .. 4 * 1024 * 1024 + 1];
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 1);
    try testing.expectError(error.MessageTooLarge, t.send(&dest, huge));
}

// ── vtSend to non-listening port returns ConnectFailed ───────────────────────

test "tcp transport: a send to a port with no server fails its dial (IPv4)" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    // Port 1 is privileged and never has a listener in test environments.
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 1);
    try expectDialRefused(tcp, &dest);
}

test "tcp transport: a send to a port with no server fails its dial (IPv6)" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    var lo6 = std.mem.zeroes([16]u8);
    lo6[15] = 1; // ::1
    const dest = Locator.tcp6(lo6, 1);
    expectDialRefused(tcp, &dest) catch |err| switch (err) {
        error.SocketCreateFailed => return, // IPv6 not available on this host
        else => return err,
    };
}

// ── vtListen BindFailed rolls back handler ────────────────────────────────────

test "tcp transport: vtListen BindFailed rolls back registered handler (IPv4)" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    // 192.0.2.x is TEST-NET-1 (RFC 5737): routable but never local, so bind fails.
    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "192.0.2.1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var sentinel: u8 = 0;
    const h = ReceiveHandler{
        .ctx = &sentinel,
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    };
    const loc = Locator.tcp4(.{ 192, 0, 2, 1 }, 0);
    try testing.expectError(error.BindFailed, t.listen(&loc, h));

    // Handler must have been rolled back — handlers list must be empty.
    tcp.handler_mu.lock();
    defer tcp.handler_mu.unlock();
    try testing.expectEqual(@as(usize, 0), tcp.handlers.items.len);
}

test "tcp transport: vtListen BindFailed rolls back registered handler (IPv6)" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    // 2001:db8::/32 is the documentation prefix (RFC 3849): valid IPv6 syntax
    // but not assigned to any local interface, so bind fails with EADDRNOTAVAIL.
    const tcp = try TcpTransport.init(alloc, .{ .bind_address = "2001:db8::1" });
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var sentinel: u8 = 0;
    const h = ReceiveHandler{
        .ctx = &sentinel,
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    };
    var doc6 = std.mem.zeroes([16]u8);
    // 2001:db8::1
    doc6[0] = 0x20;
    doc6[1] = 0x01;
    doc6[2] = 0x0d;
    doc6[3] = 0xb8;
    doc6[15] = 1;
    const loc = Locator.tcp6(doc6, 0);
    t.listen(&loc, h) catch |err| switch (err) {
        error.BindFailed => {}, // expected — address not assigned locally
        error.SocketCreateFailed => return, // IPv6 not available on this host
        else => return err,
    };

    // Handler must have been rolled back.
    tcp.handler_mu.lock();
    defer tcp.handler_mu.unlock();
    try testing.expectEqual(@as(usize, 0), tcp.handlers.items.len);
}

// ── Empty bind_address uses the concrete listen locator for advertisement ─────

test "tcp transport: IPv6 listen with empty bind_address advertises locator address" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{}); // bind_address = ""
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const st = tcp.transport();

    var lo6 = std.mem.zeroes([16]u8);
    lo6[15] = 1; // ::1
    const port = listenAndGetPortV6(st, (ReceiveHandler{
        .ctx = @as(*anyopaque, @ptrCast(&lo6)),
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    }), alloc) catch |err| switch (err) {
        error.BindFailed => return, // IPv6 not available on this host
        else => return err,
    };

    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(alloc);
    try st.unicastLocators(&locs, alloc);
    try testing.expectEqual(@as(usize, 1), locs.items.len);
    try testing.expect(locs.items[0] == .tcp_v6);
    try testing.expectEqual(@as(u8, 1), locs.items[0].tcp_v6.addr[15]);
    try testing.expectEqual(port, locs.items[0].tcp_v6.port);
}

test "tcp transport: empty bind_address rejects wildcard advertise locator" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    var sentinel: u8 = 0;
    const h = ReceiveHandler{
        .ctx = &sentinel,
        .on_receive = struct {
            fn f(_: *anyopaque, _: []const u8, _: Locator, _: iface.Channel) void {}
        }.f,
    };
    try testing.expectError(error.WildcardAdvertiseAddress, t.listen(&Locator.tcp4(.{ 0, 0, 0, 0 }, 0), h));
    try testing.expectError(error.WildcardAdvertiseAddress, t.listen(&Locator.tcp6(@splat(0), 0), h));
}

// ── Connection recovery: re-dial after connection close ──────────────────────

test "tcp transport: connection recovery after fd close" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var latch = Latch{};
    var ctr = LatchCounter{ .latch = &latch };

    const port = try listenAndGetPort(st, ctr.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), ctr.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{ .reuse_connection_by_host = false });
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);

    // Initial send establishes a connection.
    try ct.send(&dest, "first");
    latch.waitFor(1);
    try testing.expectEqual(@as(usize, 1), latch.n);

    // The server hangs up, simulating a network failure: the client's
    // backend reads the end of the stream and closes the connection. Shut
    // down, not closed: closing the fd would leave its source registered
    // with a handle a new connection may reuse. And on the server's side, as
    // in the generation test below: on Windows a send on a socket the same
    // process just shut down can still report success.
    {
        server.conn_mu.lock();
        defer server.conn_mu.unlock();
        for (server.live_connections.items) |co| {
            co.send_mu.lock();
            defer co.send_mu.unlock();
            if (co.fd_open.load(.acquire)) _ = std.c.shutdown(co.fd, 2); // SHUT_RDWR
        }
    }
    try waitLive(client, 0);

    // Send again — no connection is left, so vtSend re-dials and succeeds.
    try ct.send(&dest, "second");
    latch.waitFor(2);
    try testing.expectEqual(@as(usize, 2), latch.n);
}

test "tcp transport: a send whose write fails on its connection shuts it down and re-dials" {
    // A send on a socket the same process just shut down can still succeed
    // on Windows (see the generation test below).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    // The client's sockets are serviced only when the test drives them, so
    // nothing notices its connection end before the second send writes on it.
    var mp: ManualPoll = undefined;
    try mp.init(testing.allocator);
    defer mp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();
    var latch = Latch{};
    var ctr = LatchCounter{ .latch = &latch };
    const port = try listenAndGetPort(st, ctr.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), ctr.handler());

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(mp.backend());
    const ct = client.transport();
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);

    try ct.send(&dest, "first");
    try driveUntilReceived(&mp, &latch, 1);
    try testing.expectEqual(@as(u32, 1), ct.connectionGeneration(&dest));

    // The client's own connection stops taking writes, still registered:
    // the next send's write fails, abandons it and dials a new one.
    {
        client.conn_mu.lock();
        defer client.conn_mu.unlock();
        try testing.expectEqual(@as(u32, 1), client.connections.count());
        var it = client.connections.valueIterator();
        while (it.next()) |co| {
            co.*.send_mu.lock();
            defer co.*.send_mu.unlock();
            try testing.expectEqual(@as(c_int, 0), std.c.shutdown(co.*.fd, 1)); // SHUT_WR
        }
    }
    try ct.send(&dest, "second");
    try testing.expectEqual(@as(u32, 2), ct.connectionGeneration(&dest));
    try driveUntilReceived(&mp, &latch, 2);
}

/// Drives `mp` until `latch` counts `n`, for up to 5 s.
fn driveUntilReceived(mp: *ManualPoll, latch: *Latch, n: usize) !void {
    const deadline = time_mod.nanoTimestamp() + 5 * std.time.ns_per_s;
    while (true) {
        latch.mu.lock();
        const got = latch.n;
        latch.mu.unlock();
        if (got >= n) return;
        if (time_mod.nanoTimestamp() >= deadline) return error.NotReceived;
        try mp.drive(10 * std.time.ns_per_ms);
    }
}

test "tcp transport: connectionGeneration increments on reconnect, not on ordinary reuse" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var latch = Latch{};
    var ctr = LatchCounter{ .latch = &latch };

    const port = try listenAndGetPort(st, ctr.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), ctr.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{ .reuse_connection_by_host = false });
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);

    // A locator never connected to reports generation 0 — matches a
    // connectionless/UDP transport's constant-0 default, so RTPS code can
    // check unconditionally without caring which transport kind it has.
    try testing.expectEqual(@as(u32, 0), ct.connectionGeneration(&dest));

    // Initial connect: generation becomes 1.
    try ct.send(&dest, "first");
    latch.waitFor(1);
    try testing.expectEqual(@as(u32, 1), ct.connectionGeneration(&dest));

    // Ordinary reuse of the still-live connection must NOT bump the
    // generation — only a genuine new/reconnected TcpConnection should.
    try ct.send(&dest, "again");
    latch.waitFor(2);
    try testing.expectEqual(@as(u32, 1), ct.connectionGeneration(&dest));

    // Force the SERVER side to hang up, simulating a genuine peer-initiated
    // disconnect (crash, network partition, …) — the actual scenario
    // vtSend's redial-on-failure exists to recover from. Deliberately NOT a
    // client-side self-shutdown-and-keep-using-it: that isn't a real failure
    // mode any actual network event produces, and CI showed it isn't even
    // reliably observable — on Windows, a same-process send() on a socket
    // that process just shut down itself can still report success.
    {
        // recvLoop starts before acceptLoop registers the connection. Receiving
        // "again" therefore does not prove live_connections is populated yet:
        // shutting down an empty list would leave the connection alive forever.
        const deadline = time_mod.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (true) {
            server.conn_mu.lock();
            if (server.live_connections.items.len != 0) {
                defer server.conn_mu.unlock();
                for (server.live_connections.items) |co| {
                    try testing.expectEqual(@as(c_int, 0), std.c.shutdown(co.fd, 2)); // SHUT_RDWR
                }
                break;
            }
            server.conn_mu.unlock();
            if (time_mod.nanoTimestamp() >= deadline) return error.AcceptRegistrationNeverObserved;
            sleepMs(20);
        }
    }
    // The transport detects a dead connection lazily, on the next write
    // failure — there's no disconnect event for a send-only connection. After
    // shutdown() the local stack may not have processed the peer's FIN yet,
    // and the first post-shutdown send() can still succeed on the doomed
    // socket (the well-known "first send after a remote RST succeeds locally"
    // characteristic — CI has hit this on Windows and macOS). A fixed sleep
    // here is a guess at that settling time; under a slow/loaded runner
    // (ARM64 + DebugAllocator) it loses the race and generation stays 1.
    // Instead, drive the reconnect until the new TcpConnection is observed:
    // the first send() that lands after the FIN is processed triggers the
    // redial, earlier ones are harmless no-ops on the still-"live" socket.
    {
        const deadline = time_mod.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (time_mod.nanoTimestamp() < deadline) {
            ct.send(&dest, "second") catch {};
            if (ct.connectionGeneration(&dest) == 2) break;
            sleepMs(20);
        } else return error.ReconnectNeverObserved;
    }

    // Reconnect happened: generation is 2, and the byte reached the server
    // over the new connection.
    try testing.expectEqual(@as(u32, 2), ct.connectionGeneration(&dest));
    latch.waitFor(3);
}

// ── IPv6 loopback send + receive ──────────────────────────────────────────────

test "tcp transport: IPv6 loopback send and receive" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    var lo6 = std.mem.zeroes([16]u8);
    lo6[15] = 1; // ::1

    const server = try TcpTransport.init(alloc, .{ .bind_address = "::1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var received: []u8 = &.{};
    var recv_count: usize = 0;
    var recv_latch = Latch{};

    const Ctx = struct {
        buf: *[]u8,
        count: *usize,
        alloc: std.mem.Allocator,
        latch: *Latch,

        fn onRecv(ctx: *anyopaque, data: []const u8, _: Locator, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.alloc.free(self.buf.*);
            self.buf.* = self.alloc.dupe(u8, data) catch &.{};
            self.count.* += 1;
            self.latch.post();
        }
        fn handler(self: *@This()) ReceiveHandler {
            return .{ .ctx = self, .on_receive = onRecv };
        }
    };
    var ctx = Ctx{ .buf = &received, .count = &recv_count, .alloc = alloc, .latch = &recv_latch };

    const port = listenAndGetPortV6(st, ctx.handler(), alloc) catch |err| switch (err) {
        error.BindFailed => return, // IPv6 loopback not available on this system
        else => return err,
    };
    defer st.unlisten(&Locator.tcp6(lo6, port), ctx.handler());

    // Verify vtUnicastLocators returns a tcp_v6 locator.
    {
        var locs: std.ArrayListUnmanaged(Locator) = .empty;
        defer locs.deinit(alloc);
        try st.unicastLocators(&locs, alloc);
        try testing.expectEqual(@as(usize, 1), locs.items.len);
        try testing.expect(locs.items[0] == .tcp_v6);
        try testing.expectEqual(lo6, locs.items[0].tcp_v6.addr);
        try testing.expectEqual(port, locs.items[0].tcp_v6.port);
    }

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp6(lo6, port);
    try ct.send(&dest, "Hello IPv6 TCP");

    recv_latch.waitFor(1);

    try testing.expectEqual(@as(usize, 1), recv_count);
    try testing.expectEqualSlices(u8, "Hello IPv6 TCP", received);

    alloc.free(received);
}

// ── sendOnChannel: exact-connection replies ───────────────────────────────────

test "tcp transport: sendOnChannel replies on the exact accepted connection" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var capture = ChannelCapture{};
    const port = try listenAndGetPort(st, capture.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), capture.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    // TCP's handler list is transport-wide, not per-connection (see the
    // file's own top comment): the client needs at least one registered
    // handler to receive the server's reply on the connection it dialed,
    // even though that handler's own listen port is otherwise unrelated.
    var reply_capture = ChannelCapture{};
    const client_port = try listenAndGetPort(ct, reply_capture.handler(), alloc);
    defer ct.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, client_port), reply_capture.handler());

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    try ct.send(&dest, "ping");
    capture.latch.waitFor(1);

    try testing.expect(!capture.channel.isNone());

    // Reply on the exact channel "ping" arrived on, rather than dialing
    // the client's advertised locator (which vtSend would do, and which a
    // NATed peer might not even be reachable at).
    try st.sendOnChannel(capture.channel, &capture.src, "pong");
    reply_capture.latch.waitFor(1);

    try testing.expect(!reply_capture.channel.isNone());
}

test "tcp transport: openChannel dials a connection of the caller's own, which ordinary sends never use" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();
    var capture = ChannelCapture{};
    const port = try listenAndGetPort(st, capture.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), capture.handler());

    const client = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1", .reuse_connection_by_host = true });
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();
    var reply = ChannelCapture{};
    const client_port = try listenAndGetPort(ct, reply.handler(), alloc);
    defer ct.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, client_port), reply.handler());

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    try ct.send(&dest, "ordinary");
    capture.latch.waitFor(1);
    const ordinary = capture.channel;
    const ordinary_src = capture.src;

    // A second connection to the same server, even with reuse by host.
    const ch = try ct.openChannel(&dest, &dest);
    try ct.sendOnChannel(ch, &dest, "dedicated");
    capture.latch.waitFor(2);
    const dedicated = capture.channel;
    const dedicated_src = capture.src;
    try testing.expect(!std.meta.eql(ordinary, dedicated));
    {
        client.conn_mu.lock();
        defer client.conn_mu.unlock();
        try testing.expectEqual(@as(usize, 1), client.connections.count());
    }
    try ct.send(&dest, "ordinary again");
    capture.latch.waitFor(3);
    try testing.expectEqual(ordinary, capture.channel);

    // The reply on it reaches the client's handlers, on the channel opened.
    try st.sendOnChannel(dedicated, &dedicated_src, "pong");
    reply.latch.waitFor(1);
    try testing.expectEqual(ch, reply.channel);

    // Closing leaves ordinary connections alone, and the opened one fails.
    try st.sendOnChannel(ordinary, &ordinary_src, "pong");
    reply.latch.waitFor(2);
    const client_ordinary = reply.channel;
    ct.closeChannel(client_ordinary);
    try ct.sendOnChannel(client_ordinary, &dest, "still open");
    capture.latch.waitFor(4);
    ct.closeChannel(ch);
    try testing.expectError(error.ChannelClosed, ct.sendOnChannel(ch, &dest, "closed"));
    ct.closeChannel(ch); // stale: ignored

    try testing.expectError(error.UnsupportedLocator, ct.openChannel(&dest, &Locator.udp4(.{ 127, 0, 0, 1 }, port)));
    const unattached = try TcpTransport.init(alloc, .{});
    defer unattached.deinit();
    try testing.expectError(error.NoProgressBackend, unattached.transport().openChannel(&dest, &dest));
}

test "tcp transport: openChannel that runs out of memory leaves nothing behind" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    const t = try TcpTransport.init(failing.allocator(), .{ .bind_address = "127.0.0.1" });
    defer t.deinit();
    try t.transport().attachBackend(hp.backend());
    // Whether the dial is refused does not matter: it completes later.
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 9);
    var fails: usize = 0;
    while (true) : (fails += 1) {
        failing.fail_index = failing.alloc_index + fails;
        const ch = t.transport().openChannel(&dest, &dest) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        t.transport().closeChannel(ch);
        break;
    }
    // The connection, its channel slot and its place among the sources.
    try testing.expect(fails >= 3);
}

test "tcp transport: sendOnChannel returns ChannelClosed for Channel.none" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 1);
    try testing.expectError(error.ChannelClosed, t.sendOnChannel(iface.Channel.none, &dest, "x"));
}

test "tcp transport: sendOnChannel returns ChannelClosed for a stale generation" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var capture = ChannelCapture{};
    const port = try listenAndGetPort(st, capture.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), capture.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    try ct.send(&dest, "ping");
    capture.latch.waitFor(1);

    // Same connection (same token), wrong generation — must not silently
    // treat it as current.
    var stale = capture.channel;
    stale.generation +%= 1;
    try testing.expectError(error.ChannelClosed, st.sendOnChannel(stale, &capture.src, "x"));
}

test "tcp transport: sendOnChannel returns ChannelClosed after the connection closes, and on_channel_closed fires" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var lifecycle = ChannelLifecycle{};
    const port = try listenAndGetPort(st, lifecycle.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), lifecycle.handler());

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    try ct.send(&dest, "ping");
    lifecycle.recv_latch.waitFor(1);
    try testing.expect(!lifecycle.channel.isNone());

    // Peer-initiated close (the actual scenario closeConnFdOnce's fd_open
    // CAS + send_mu serialization exists for): the server's recvLoop
    // observes it, closes its side, and must notify on_channel_closed
    // before this test ever calls sendOnChannel.
    client.deinit();
    lifecycle.closed_latch.waitFor(1);
    try testing.expectEqual(lifecycle.channel.token, lifecycle.closed_channel.token);
    try testing.expectEqual(lifecycle.channel.generation, lifecycle.closed_channel.generation);

    try testing.expectError(error.ChannelClosed, st.sendOnChannel(lifecycle.channel, &lifecycle.src, "too late"));
}

/// A dial nothing accepts fails: at once (ConnectFailed); in the send, when
/// the backend finds the nonblocking connect refused and closes the
/// connection before the send queues its frame, and then again on the
/// re-dial (SendFailed); or after the send returns, when the backend closes
/// and frees the connection.
fn expectDialRefused(tr: *TcpTransport, dest: *const Locator) !void {
    tr.transport().send(dest, "hello") catch |err| switch (err) {
        error.ConnectFailed, error.SendFailed => return try waitLive(tr, 0),
        else => return err,
    };
    try waitLive(tr, 0);
}

/// Sends `data`, retrying while the connection still holds an earlier frame
/// (its dial may still be completing): sends never block on a backend.
fn sendEventually(t: iface.Transport, dest: *const Locator, data: []const u8) !void {
    const deadline = time_mod.nanoTimestamp() + 5 * std.time.ns_per_s;
    while (true) {
        t.send(dest, data) catch |err| switch (err) {
            error.WouldBlock => {
                if (time_mod.nanoTimestamp() >= deadline) return err;
                std.Thread.yield() catch {};
                continue;
            },
            else => return err,
        };
        return;
    }
}

/// Waits until `tr` holds `n` connections that are not yet freed: its
/// backend frees one once it finds it closed.
fn waitLive(tr: *TcpTransport, n: usize) !void {
    const deadline = time_mod.nanoTimestamp() + 5 * std.time.ns_per_s;
    while (tr.channels.liveCount() != n) {
        if (time_mod.nanoTimestamp() >= deadline) return error.ConnectionNeverFreed;
        std.Thread.yield() catch {};
    }
}

test "tcp transport: accepted connections that close are freed, and a stale channel after slot reuse fails" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var lifecycle = ChannelLifecycle{};
    const port = try listenAndGetPort(st, lifecycle.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), lifecycle.handler());
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);

    const rounds = 6;
    var seen: [rounds]iface.Channel = undefined;
    for (0..rounds) |i| {
        const client = try TcpTransport.init(alloc, .{});
        try client.transport().attachBackend(hp.backend());
        try client.transport().send(&dest, "ping");
        lifecycle.recv_latch.waitFor(i + 1);
        seen[i] = lifecycle.channel;
        client.deinit();
        lifecycle.closed_latch.waitFor(i + 1);
        try waitLive(server, 0);
    }

    // Each connection was freed once it closed, so one slot served every
    // round, with a new generation each time.
    try testing.expectEqual(@as(usize, 1), server.channels.slotCount());
    try testing.expectEqual(@as(usize, 0), server.channels.liveCount());
    for (seen[1..], seen[0 .. rounds - 1]) |ch, prev| {
        try testing.expectEqual(prev.token, ch.token);
        try testing.expect(prev.generation != ch.generation);
    }
    for (seen) |ch| {
        try testing.expectError(error.ChannelClosed, st.sendOnChannel(ch, &lifecycle.src, "stale"));
    }
}

test "tcp transport: dialed connections that close are freed" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    defer server.deinit();
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var latch = Latch{};
    var counter = LatchCounter{ .latch = &latch };
    const port = try listenAndGetPort(st, counter.handler(), alloc);
    defer st.unlisten(&Locator.tcp4(.{ 127, 0, 0, 1 }, port), counter.handler());
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    for (0..5) |i| {
        try ct.send(&dest, "ping");
        latch.waitFor(i + 1);
        // The server hangs up; the client's backend reads the end of the
        // stream and frees the connection.
        const deadline = time_mod.nanoTimestamp() + 5 * std.time.ns_per_s;
        while (true) {
            var hung_up = false;
            {
                server.conn_mu.lock();
                defer server.conn_mu.unlock();
                for (server.live_connections.items) |co| {
                    co.send_mu.lock();
                    defer co.send_mu.unlock();
                    if (co.fd_open.load(.acquire)) {
                        _ = std.c.shutdown(co.fd, 2); // SHUT_RDWR
                        hung_up = true;
                    }
                }
            }
            if (hung_up) break;
            if (time_mod.nanoTimestamp() >= deadline) return error.AcceptRegistrationNeverObserved;
            sleepMs(5);
        }
        try waitLive(client, 0);
    }

    // Each connection was freed once it closed, so one slot served every
    // round.
    try testing.expectEqual(@as(usize, 1), client.channels.slotCount());
    try testing.expectEqual(@as(usize, 0), client.channels.liveCount());
}

test "tcp transport: deinit fires on_channel_closed for every still-open channel" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;

    const server = try TcpTransport.init(alloc, .{ .bind_address = "127.0.0.1" });
    try server.transport().attachBackend(hp.backend());
    const st = server.transport();

    var lifecycle = ChannelLifecycle{};
    const port = try listenAndGetPort(st, lifecycle.handler(), alloc);

    sleepMs(20);

    const client = try TcpTransport.init(alloc, .{});
    defer client.deinit();
    try client.transport().attachBackend(hp.backend());
    const ct = client.transport();

    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, port);
    try ct.send(&dest, "ping");
    lifecycle.recv_latch.waitFor(1);

    // Tear down the server transport itself (not the peer) — deinit must
    // route the still-open accepted connection through the same
    // closeConnFdOnce path natural death uses, rather than a separate close
    // routine that silently skips the notification.
    server.deinit();
    lifecycle.closed_latch.waitFor(1);
    try testing.expectEqual(lifecycle.channel.token, lifecycle.closed_channel.token);
}

test "tcp transport: sendOnChannel rejects empty message" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 1);
    try testing.expectError(error.EmptyMessage, t.sendOnChannel(iface.Channel.none, &dest, &.{}));
}

test "tcp transport: sendOnChannel rejects message larger than MAX_MSG_LEN" {
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const alloc = testing.allocator;
    const tcp = try TcpTransport.init(alloc, .{});
    defer tcp.deinit();
    try tcp.transport().attachBackend(hp.backend());
    const t = tcp.transport();

    const ptr: [*]const u8 = @ptrFromInt(0x1000);
    const huge: []const u8 = ptr[0 .. 4 * 1024 * 1024 + 1];
    const dest = Locator.tcp4(.{ 127, 0, 0, 1 }, 1);
    try testing.expectError(error.MessageTooLarge, t.sendOnChannel(iface.Channel.none, &dest, huge));
}
