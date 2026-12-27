//! TCP transport implementation (IPv4 + IPv6).
//!
//! Threading model: no threads. The transport is attached to its runtime's
//! progress backend (vtAttachBackend) before it listens or sends: the listen
//! socket and every connection are sources of that backend, which accepts,
//! reads frames and completes nonblocking dials as each becomes ready, and
//! sends never block (docs/design/concurrency/transport-adapters.md).
//!
//! Framing: RTPS-over-TCP §9.4 — each RTPS message is prefixed by a 4-byte
//! big-endian length field: [length: u32 BE][RTPS message bytes × length].
//!
//! Connection pool: keyed by (remote_ip, remote_port). A single listen port
//! handles both discovery and user data — no meta/data port distinction at
//! the transport level.
//!
//! Connection reuse: when reuse_connection_by_host is set, vtSend
//! to a remote (host, port_B) reuses an existing connection to (host, port_A)
//! rather than opening a second TCP stream. Useful when the discovery locator
//! and the data locator resolve to the same physical host.
//!
//! Shutdown: deinit takes the listen socket and every connection off the
//! backend and closes them. A connection that closes earlier is freed by the
//! service that finds it closed (TcpTransport.closeOnBackend).

const std = @import("std");
const WideValue = @import("../util/wide_value.zig").WideValue;
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;
const log = @import("../log.zig");
const mutex_mod = @import("../util/mutex.zig");
const Mutex = mutex_mod.Mutex;
const Condvar = @import("../util/condvar.zig").Condvar;

const iface = @import("interface.zig");
const ChannelTable = @import("channel_table.zig").ChannelTable;
const schema = @import("../config/schema.zig");
const backend_mod = @import("../runtime/backend.zig");
const ProgressBackend = backend_mod.ProgressBackend;
const Source = backend_mod.Source;
const poll_backend = @import("../runtime/poll_backend.zig");
const sock = @import("../util/sock.zig");

pub const Locator = iface.Locator;
pub const LocatorKind = iface.LocatorKind;
pub const Transport = iface.Transport;
pub const ReceiveHandler = iface.ReceiveHandler;
pub const LocatorChangeHandler = iface.LocatorChangeHandler;
pub const Channel = iface.Channel;
const IoVec = iface.IoVec;
const SendOutcome = iface.SendOutcome;
const WritableWaiter = iface.WritableWaiter;
const RoomWaiter = iface.RoomWaiter;
const MAX_RECEIVE_HANDLERS = iface.MAX_RECEIVE_HANDLERS;

// ── Constants ─────────────────────────────────────────────────────────────────

const MAX_MSG_LEN: u32 = 4 * 1024 * 1024; // 4 MiB sanity cap
/// Most pieces in one gather-list send, after the length prefix.
const MAX_GATHER: usize = 128;

// SHUT_RDWR: used to interrupt blocking accept()/recv() during shutdown.
const SHUT_RDWR: c_int = 2;

// MSG_NOSIGNAL: Linux-specific flag to suppress SIGPIPE on send(). On macOS/BSD
// we set SO_NOSIGPIPE on the socket instead (see setSockNoSigPipe). On Windows
// there is no SIGPIPE, so neither mechanism is needed.
const MSG_NOSIGNAL: c_int = if (builtin.os.tag == .linux) 0x4000 else 0;

// SO_NOSIGPIPE: macOS/BSD per-socket equivalent of MSG_NOSIGNAL. 0 on other platforms.
const SO_NOSIGPIPE: u32 = switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => 0x1022,
    else => 0,
};

const INVALID_SOCKET: posix.socket_t = sock.invalid;

// ── Socket helpers (cross-platform) ──────────────────────────────────────────

fn socketCreate(family: u32, sock_type: u32) !posix.socket_t {
    return sock.open(family, sock_type);
}

fn socketClose(fd: posix.socket_t) void {
    sock.close(fd);
}

test "socketClose releases a bound TCP port" {
    const fd = try socketCreate(posix.AF.INET, posix.SOCK.STREAM);
    var open = true;
    defer if (open) socketClose(fd);
    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    try std.testing.expectEqual(@as(c_int, 0), c.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))));
    var len: posix.socklen_t = @sizeOf(@TypeOf(addr));
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(fd, @ptrCast(&addr), &len));
    socketClose(fd);
    open = false;

    const replacement = try socketCreate(posix.AF.INET, posix.SOCK.STREAM);
    defer socketClose(replacement);
    try std.testing.expectEqual(@as(c_int, 0), c.bind(replacement, @ptrCast(&addr), len));
}

fn socketShutdown(fd: posix.socket_t, how: c_int) void {
    _ = c.shutdown(fd, how);
}

/// Accept an incoming connection. Returns null on any error (caller should check
/// stopping flag to distinguish shutdown from real errors).
fn socketAccept(fd: posix.socket_t, addr: *posix.sockaddr.storage, len: *posix.socklen_t) ?posix.socket_t {
    const conn = c.accept(fd, @ptrCast(addr), len);
    if (conn < 0) return null;
    return sock.handle(conn);
}

/// IPPROTO_TCP and TCP_NODELAY: the same on Linux, Windows, macOS and the
/// BSDs.
const IPPROTO_TCP: i32 = 6;
const TCP_NODELAY: u32 = 1;

/// Sets TCP_NODELAY on `fd` when `config` asks (TcpConfig.no_delay). Set on
/// a listener too, though an accepted connection is set itself: not every
/// OS passes it on.
fn setNoDelay(fd: posix.socket_t, config: schema.TcpConfig) void {
    if (!config.no_delay) return;
    var one: c_int = 1;
    if (c.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, @ptrCast(&one), @sizeOf(c_int)) != 0)
        log.transport.debug("tcp: TCP_NODELAY refused", .{});
}

/// Set SO_NOSIGPIPE on newly created sockets on macOS/BSD so that writes to a
/// closed remote connection return EPIPE instead of raising SIGPIPE.
fn setSockNoSigPipe(fd: posix.socket_t) void {
    if (comptime SO_NOSIGPIPE != 0) {
        var opt: i32 = 1;
        _ = std.c.setsockopt(fd, posix.SOL.SOCKET, SO_NOSIGPIPE, &opt, @sizeOf(i32));
    }
}

/// Sockets on a backend never block.
fn setNonblocking(fd: posix.socket_t) error{SocketSetupFailed}!void {
    if (comptime !poll_backend.supported) unreachable;
    return sock.setNonblocking(fd);
}

/// Writes what a nonblocking socket takes of `parts` (at most 1 +
/// MAX_GATHER) in one call; null if it takes nothing now.
fn sendParts(fd: posix.socket_t, parts: []const IoVec) error{SendFailed}!?usize {
    if (comptime builtin.os.tag == .windows) {
        // WSASend is Winsock's sendmsg; a WSABUF puts the length first.
        var bufs: [1 + MAX_GATHER]sock.ws.WSABUF = undefined;
        for (parts, bufs[0..parts.len]) |iov, *b| b.* = .{ .len = @intCast(iov.len), .buf = iov.base };
        var sent: u32 = 0;
        while (sock.ws.WSASend(fd, &bufs, @intCast(parts.len), &sent, 0, null, null) != 0) switch (sock.lastError()) {
            .interrupted => continue,
            .would_block => return null,
            else => return error.SendFailed,
        };
        return sent;
    }
    const msg: c.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = parts.ptr,
        .iovlen = @intCast(parts.len),
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    while (true) {
        const n = c.sendmsg(fd, &msg, @intCast(MSG_NOSIGNAL));
        if (n >= 0) return @intCast(n);
        switch (sock.lastError()) {
            .interrupted => continue,
            .would_block => return null,
            else => return error.SendFailed,
        }
    }
}

/// The socket's pending error (SO_ERROR), clearing it: how a nonblocking
/// dial reports its result. -1 if it cannot be read.
fn socketError(fd: posix.socket_t) c_int {
    var err: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&err), &len) != 0) return -1;
    return err;
}

// ── IP address parsing ────────────────────────────────────────────────────────

fn parseIpv4(s: []const u8) ![4]u8 {
    return (try std.Io.net.Ip4Address.parse(s, 0)).bytes;
}

fn parseIpv6(s: []const u8) ![16]u8 {
    return (try std.Io.net.Ip6Address.parse(s, 0)).bytes;
}

fn isZeroV4(addr: [4]u8) bool {
    return std.mem.eql(u8, &addr, &@as([4]u8, @splat(0)));
}

fn isZeroV6(addr: [16]u8) bool {
    return std.mem.eql(u8, &addr, &@as([16]u8, @splat(0)));
}

// ── RemoteKey ─────────────────────────────────────────────────────────────────

/// Hash-map key: identifies a remote TCP endpoint.
/// IPv4: addr[0..4] holds the address; bytes 4..15 are zero.
/// IPv6: addr[0..16] holds the full address.
pub const AddrFamily = enum(u8) { v4, v6 };

pub const RemoteKey = struct {
    addr: [16]u8,
    port: u16,
    family: AddrFamily,
};

fn locatorToRemoteKey(loc: *const Locator) ?RemoteKey {
    switch (loc.*) {
        .tcp_v4 => |l| {
            var key = RemoteKey{ .addr = std.mem.zeroes([16]u8), .port = l.port, .family = .v4 };
            @memcpy(key.addr[0..4], &l.addr);
            return key;
        },
        .tcp_v6 => |l| return RemoteKey{ .addr = l.addr, .port = l.port, .family = .v6 },
        else => return null,
    }
}

fn remoteKeyToLocator(key: *const RemoteKey) Locator {
    return switch (key.family) {
        .v4 => .{ .tcp_v4 = .{ .addr = key.addr[0..4].*, .port = key.port } },
        .v6 => .{ .tcp_v6 = .{ .addr = key.addr, .port = key.port } },
    };
}

fn sockaddrToRemoteKey(addr: *const posix.sockaddr) ?RemoteKey {
    switch (addr.family) {
        posix.AF.INET => {
            const sa: *const posix.sockaddr.in = @ptrCast(@alignCast(addr));
            var key = RemoteKey{ .addr = std.mem.zeroes([16]u8), .port = std.mem.bigToNative(u16, sa.port), .family = .v4 };
            const ip: [4]u8 = @bitCast(sa.addr);
            @memcpy(key.addr[0..4], &ip);
            return key;
        },
        posix.AF.INET6 => {
            const sa: *const posix.sockaddr.in6 = @ptrCast(@alignCast(addr));
            return RemoteKey{ .addr = sa.addr, .port = std.mem.bigToNative(u16, sa.port), .family = .v6 };
        },
        else => return null,
    }
}

// ── TcpConnection ─────────────────────────────────────────────────────────────

pub const TcpConnection = struct {
    alloc: std.mem.Allocator,
    fd: posix.socket_t,
    /// Guards exactly-once close of `fd`: the connection's service (end of
    /// stream, failed dial or write) and deinit (forced shutdown) may both try
    /// to close; the CAS ensures only one succeeds and prevents double-close /
    /// fd-reuse hazards.
    fd_open: std.atomic.Value(bool),
    remote: RemoteKey,
    send_mu: Mutex,
    owner: *TcpTransport,
    /// This connection's slot in TcpTransport.channels, set before it is a
    /// source and handed to every on_receive. Its generation is the
    /// slot's, so it identifies this connection object, not the remote's
    /// latest connection (TcpTransport.connection_generations).
    channel: Channel = Channel.none,
    /// Set under conn_mu by whoever creates the connection once it is in
    /// live_connections; until then the creator closes and frees it itself.
    registered: bool = false,
    /// Opened for a caller (vtOpenChannel): never in the connection map, so
    /// ordinary sends do not use it, and closed by vtCloseChannel.
    dedicated: bool = false,

    /// The connection as a source of the backend, registered along with
    /// `registered` until the connection closes.
    source: Source = undefined,
    /// Set under conn_mu by whoever closes the connection.
    closing: bool = false,
    /// Under send_mu: a nonblocking dial has not completed.
    connecting: bool = false,
    /// Under send_mu: the unwritten rest of a frame, owned. A send leaves
    /// it when the socket takes part of a frame, and a send while dialing
    /// leaves the whole frame. Nothing else is written until it is.
    tail: []u8 = &.{},
    tail_off: usize = 0,
    /// Under the transport's writable_mu: a send would have blocked since
    /// the stream last drained.
    blocked: bool = false,
    // The source's service's: the length prefix or frame being read.
    hdr: [4]u8 = undefined,
    hdr_len: u8 = 0,
    frame: []u8 = &.{},
    frame_off: usize = 0,
    /// The source's service's: a whole frame a handler had no room for,
    /// owned. Input is paused until it is offered again and taken, before
    /// anything else (docs/design/concurrency/runtime.md#ingress).
    held: []u8 = &.{},
    /// The handlers that took `held` before one had no room, by `ctx`,
    /// owned: they are not offered it again.
    held_taken: []*anyopaque = &.{},
    /// The source's service's: the bytes read after `held`, owned, which
    /// are parsed once it is taken.
    backlog: []u8 = &.{},
    /// Queued with `room_handler` while that has no room for `held`.
    room: RoomWaiter = .{ .on_room = onRoom },
    /// Under the transport's `room_mu`: the handler `room` was given to,
    /// until `held` is taken, or the handler is unlistened.
    room_handler: ?ReceiveHandler = null,
    /// `room` ran since `held` was last refused: offer it again.
    room_made: std.atomic.Value(bool) = .init(false),

    const Fed = enum { ok, held, bad };

    /// Takes `bytes` read from the stream: dispatches each frame they
    /// complete and keeps a partial prefix or frame. `.held` once a frame
    /// is held, with what follows it in `backlog`; `.bad` on a length out
    /// of range, or no memory to keep a frame.
    fn feed(conn: *TcpConnection, bytes: []const u8) Fed {
        var rest = bytes;
        while (rest.len > 0) {
            if (conn.frame.len > 0) {
                const take = @min(rest.len, conn.frame.len - conn.frame_off);
                @memcpy(conn.frame[conn.frame_off..][0..take], rest[0..take]);
                rest = rest[take..];
                if (!conn.frameRead(take)) return conn.keepBacklog(rest);
                continue;
            }
            const take = @min(4 - conn.hdr_len, rest.len);
            @memcpy(conn.hdr[conn.hdr_len..][0..take], rest[0..take]);
            conn.hdr_len += @intCast(take);
            rest = rest[take..];
            if (conn.hdr_len < 4) break;
            conn.hdr_len = 0;
            const len = std.mem.readInt(u32, &conn.hdr, .big);
            if (len == 0 or len > MAX_MSG_LEN) return .bad;
            if (rest.len >= len) {
                // Whole here: dispatched in place.
                const frame = rest[0..len];
                rest = rest[len..];
                if (!conn.offer(frame)) {
                    conn.held = conn.alloc.dupe(u8, frame) catch return .bad;
                    return conn.keepBacklog(rest);
                }
                continue;
            }
            conn.frame = conn.alloc.alloc(u8, len) catch return .bad;
            conn.frame_off = 0;
        }
        return .ok;
    }

    fn keepBacklog(conn: *TcpConnection, rest: []const u8) Fed {
        if (rest.len > 0) conn.backlog = conn.alloc.dupe(u8, rest) catch return .bad;
        return .held;
    }

    /// `n` more bytes of the partly read frame have arrived. False when the
    /// frame, complete, is held.
    fn frameRead(conn: *TcpConnection, n: usize) bool {
        conn.frame_off += n;
        if (conn.frame_off < conn.frame.len) return true;
        const frame = conn.frame;
        conn.frame = &.{};
        if (!conn.offer(frame)) {
            conn.held = frame;
            return false;
        }
        conn.alloc.free(frame);
        return true;
    }

    /// Offers `held` again, once its handler may have room, then parses
    /// the backlog. `.held` while it is still held.
    fn retryHeld(conn: *TcpConnection) Fed {
        if (!conn.room_made.swap(false, .seq_cst)) return .held;
        if (!conn.offer(conn.held)) return .held;
        conn.releaseRoom();
        conn.alloc.free(conn.held);
        conn.held = &.{};
        const backlog = conn.backlog;
        conn.backlog = &.{};
        defer conn.alloc.free(backlog);
        return conn.feed(backlog);
    }

    /// Hands `frame` to the transport's handlers, but those in
    /// `held_taken`. False when one has no room: the caller holds the
    /// frame, and input pauses until that handler has room.
    fn offer(conn: *TcpConnection, frame: []const u8) bool {
        const self = conn.owner;
        var snap: [MAX_RECEIVE_HANDLERS]ReceiveHandler = undefined;
        const count = self.beginDispatch(&snap);
        var dframe: DispatchFrame = .{ .owner = self, .prev = dispatch_stack };
        dispatch_stack = &dframe;
        defer {
            dispatch_stack = dframe.prev;
            self.endDispatch();
        }
        const src = remoteKeyToLocator(&conn.remote);
        var took: [MAX_RECEIVE_HANDLERS]*anyopaque = undefined;
        var n: usize = 0;
        for (snap[0..count]) |h| {
            if (std.mem.indexOfScalar(*anyopaque, conn.held_taken, h.ctx) != null) continue;
            if (h.try_receive) |try_receive| {
                if (!try_receive(h.ctx, frame, src, conn.channel)) {
                    // Without memory to remember who took it, those who
                    // have not lose it, as a full ingress loses a datagram.
                    conn.addTaken(took[0..n]) catch {
                        conn.clearTaken();
                        return true;
                    };
                    conn.waitForRoom(h, frame, src);
                    return false;
                }
            } else h.on_receive(h.ctx, frame, src, conn.channel);
            took[n] = h.ctx;
            n += 1;
        }
        conn.clearTaken();
        return true;
    }

    fn addTaken(conn: *TcpConnection, more: []const *anyopaque) !void {
        if (more.len == 0) return;
        const all = try conn.alloc.alloc(*anyopaque, conn.held_taken.len + more.len);
        @memcpy(all[0..conn.held_taken.len], conn.held_taken);
        @memcpy(all[conn.held_taken.len..], more);
        conn.clearTaken();
        conn.held_taken = all;
    }

    fn clearTaken(conn: *TcpConnection) void {
        if (conn.held_taken.len > 0) conn.alloc.free(conn.held_taken);
        conn.held_taken = &.{};
    }

    fn waitForRoom(conn: *TcpConnection, h: ReceiveHandler, frame: []const u8, src: Locator) void {
        const self = conn.owner;
        self.backend.?.pauseInput(&conn.source);
        self.room_mu.lock();
        defer self.room_mu.unlock();
        if (conn.room_handler) |prev| {
            if (prev.ctx != h.ctx) prev.cancel_room.?(prev.ctx, &conn.room);
        }
        if (!self.hasHandler(h.ctx)) {
            // Unlistened since the offer began: offered again without it.
            conn.room_handler = null;
            conn.room_made.store(true, .seq_cst);
            self.backend.?.resumeInput(&conn.source);
            return;
        }
        conn.room_handler = h;
        h.notify_room.?(h.ctx, &conn.room, frame, src);
    }

    /// `held` was taken, or the connection closes: its waiter, if queued,
    /// is cancelled, and its handler forgotten.
    fn releaseRoom(conn: *TcpConnection) void {
        const self = conn.owner;
        self.room_mu.lock();
        defer self.room_mu.unlock();
        const h = conn.room_handler orelse return;
        h.cancel_room.?(h.ctx, &conn.room);
        conn.room_handler = null;
    }

    fn onRoom(w: *RoomWaiter) void {
        const conn: *TcpConnection = @fieldParentPtr("room", w);
        conn.room_made.store(true, .seq_cst);
        conn.owner.backend.?.resumeInput(&conn.source);
    }
};

/// The listen socket as a source of a backend.
const Listener = struct {
    transport: *TcpTransport,
    fd: posix.socket_t,
    source: Source,
};

/// Shut down and close `conn.fd` exactly once. Safe to call from the
/// connection's close (finishClose), from deinit, and on a dial that was
/// never registered (discardUnsourced). Shutdown on a bad fd is a
/// silently-ignored error, not a crash.
///
/// The winning caller also notifies any ReceiveHandler.on_channel_closed
/// registrant — this is the single choke point every death path (natural
/// death, forced teardown) funnels through, so it is the one place a
/// Channel's closure needs to be announced from.
///
/// The close is serialized against vtSendOnChannel via send_mu: without
/// this, vtSendOnChannel's re-check of fd_open under send_mu is meaningless,
/// since closeConnFdOnce could still close (and the OS could reuse) the fd
/// between that check and the actual writes. Released before the
/// on_channel_closed notification, not held across it — a handler's
/// callback re-entering vtSendOnChannel on this same connection must not
/// deadlock against this function still holding the lock.
fn closeConnFdOnce(conn: *TcpConnection) void {
    conn.send_mu.lock();
    const won = conn.fd_open.cmpxchgStrong(true, false, .acq_rel, .acquire) == null;
    if (won) {
        socketShutdown(conn.fd, SHUT_RDWR);
        socketClose(conn.fd);
    }
    conn.send_mu.unlock();
    if (won) {
        conn.owner.dispatchChannelClosed(conn.channel);
    }
}

// ── TcpTransport ──────────────────────────────────────────────────────────────

/// One frame per TcpTransport dispatch running on this thread, so that an
/// unlisten() from inside a handler does not wait for the dispatch that
/// called it.
const DispatchFrame = struct { owner: *const TcpTransport, prev: ?*DispatchFrame };
threadlocal var dispatch_stack: ?*DispatchFrame = null;

pub const TcpTransport = struct {
    alloc: std.mem.Allocator,
    config: schema.TcpConfig,

    /// Guards connections, live_connections, reaping, listen_fd,
    /// listen_port, listen_* state, listener.
    conn_mu: Mutex,
    /// Active connections keyed by remote endpoint (for vtSend lookup).
    connections: std.AutoHashMapUnmanaged(RemoteKey, *TcpConnection),
    /// Registered connections not yet closed. Each holds its slot's owner
    /// reference.
    live_connections: std.ArrayListUnmanaged(*TcpConnection),
    /// closeOnBackend calls between taking a connection and freeing it;
    /// deinit waits for them on reap_cond.
    reaping: u32 = 0,
    reap_cond: Condvar = .{},
    /// Every connection's channel slot. A send holds a reference while it
    /// uses a connection outside conn_mu, so a reaped connection is freed
    /// once the last such send returns.
    channels: ChannelTable(TcpConnection) = .{},
    /// Per-remote connection generation, incremented each time a *new*
    /// TcpConnection is registered for a RemoteKey (first connect or a
    /// reconnect after a drop). Deliberately never removed when a connection
    /// drops — a later reconnect needs to see a higher value than whatever
    /// the RTPS layer last observed, not start over from zero. Exposed via
    /// vtConnectionGeneration so StatefulWriter can detect "this proxy's
    /// connection was re-established" without the transport knowing anything
    /// about proxies. Guarded by conn_mu.
    connection_generations: std.AutoHashMapUnmanaged(RemoteKey, u32),

    /// Guards handlers list. Separate from conn_mu to avoid deadlock:
    /// services call dispatchToHandlers without holding conn_mu.
    handler_mu: Mutex,
    handlers: std.ArrayListUnmanaged(ReceiveHandler),
    /// Handler calls running now, each from a snapshot of `handlers` that
    /// may hold a handler unlisten() has since removed. unlisten() waits
    /// for them, those on its own thread aside (`DispatchFrame`), before it
    /// returns and its caller frees the handler's ctx. Guarded by
    /// handler_mu; signaled via dispatch_cond.
    dispatching: usize = 0,
    dispatch_cond: Condvar = .{},

    listen_fd: ?posix.socket_t,
    listen_port: u16,
    /// Address family of the listen socket, determined by the locator passed to vtListen.
    listen_family: AddrFamily,
    /// Resolved bind address for locator advertisement.
    /// IPv4: bytes [0..4]; IPv6: all 16 bytes. Set in vtListen from bind_address or defaults.
    listen_addr: [16]u8,
    /// Incremented whenever the listen socket lifecycle changes.
    listen_generation: u64,

    stopping: std.atomic.Value(bool),

    lch_mu: Mutex,
    locator_change_handler: ?LocatorChangeHandler,

    /// The progress backend that services the listen socket and the
    /// connections. Set (attach_backend) before the first listen or send.
    backend: ?ProgressBackend = null,
    /// The listen socket as a source of `backend`.
    listener: ?*Listener = null,
    /// Guards writable_waiters, blocked_count and each connection's
    /// `blocked`. Waiters run under it.
    writable_mu: Mutex = .{},
    writable_waiters: ?*WritableWaiter = null,
    /// Guards each connection's `room_handler`. Taken after `conn_mu`, and
    /// before `handler_mu` and a handler's own lock.
    room_mu: Mutex = .{},
    /// Connections whose `blocked` is set.
    blocked_count: usize = 0,
    /// Times a blocked connection drained or closed.
    drains: u64 = 0,
    /// Sends that returned `would_block`, for diagnostics and tests.
    sends_would_block: WideValue(u64) = .init(0),

    const Self = @This();

    pub fn init(alloc: std.mem.Allocator, config: schema.TcpConfig) !*Self {
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .config = config,
            .conn_mu = .{},
            .connections = .empty,
            .live_connections = .empty,
            .connection_generations = .empty,
            .handler_mu = .{},
            .handlers = .empty,
            .listen_fd = null,
            .listen_port = 0,
            .listen_family = .v4,
            .listen_addr = std.mem.zeroes([16]u8),
            .listen_generation = 0,
            .stopping = std.atomic.Value(bool).init(false),
            .lch_mu = .{},
            .locator_change_handler = null,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.stopping.store(true, .release);

        // The connections are closed after conn_mu is released:
        // closeConnFdOnce must not run under it, since a handler's
        // on_channel_closed callback re-entering a transport operation that
        // needs conn_mu (listen/unlisten/send) would deadlock against it.
        var listener: ClosedListener = .{};
        {
            self.conn_mu.lock();
            defer self.conn_mu.unlock();
            listener = self.closeListenerLocked();
        }

        // Nothing accepts once this returns.
        listener.finish(self);
        {
            self.conn_mu.lock();
            defer self.conn_mu.unlock();
            // A close that started before frees what it took. The rest are
            // ours to close below; a dial does not register while stopping.
            while (self.reaping > 0) self.reap_cond.wait(&self.conn_mu);
            for (self.live_connections.items) |conn| conn.closing = true;
        }

        // Nothing registers or closes a connection once `stopping` is set
        // and the closes above have finished, so live_connections is stable.
        for (self.live_connections.items) |conn| self.finishClose(conn);

        self.live_connections.deinit(self.alloc);
        self.channels.deinit(self.alloc);
        self.connections.deinit(self.alloc);
        self.connection_generations.deinit(self.alloc);
        self.handlers.deinit(self.alloc);
        self.writable_mu.deinit();
        self.room_mu.deinit();
        self.alloc.destroy(self);
    }

    /// Record that a new (first or reconnected) connection now exists for `key`,
    /// and return the new generation value. Caller must hold conn_mu. OOM is
    /// silently ignored (returns 0) — worst case a reconnect isn't detected
    /// and the writer falls back to its normal heartbeat-driven resync timing
    /// (RELIABLE) or just doesn't replay (BEST_EFFORT, same as today), not a
    /// correctness break.
    fn bumpGenerationLocked(self: *Self, key: RemoteKey) u32 {
        const gop = self.connection_generations.getOrPut(self.alloc, key) catch return 0;
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* +% 1 else 1;
        return gop.value_ptr.*;
    }

    /// Drops the owner's reference to `conn`'s slot, and frees it unless a
    /// send still holds it.
    fn freeConn(self: *Self, conn: *TcpConnection) void {
        if (self.channels.close(conn.channel)) |freed| self.alloc.destroy(freed);
    }

    /// Drops a reference from lookupLocked, ensureConnection or
    /// vtSendOnChannel.
    fn releaseConn(self: *Self, conn: *TcpConnection) void {
        if (self.channels.release(conn.channel)) |freed| self.alloc.destroy(freed);
    }

    /// Gives a new connection an owner: the connection map. The caller has
    /// reserved room. Under conn_mu.
    fn registerLocked(self: *Self, conn: *TcpConnection) void {
        conn.registered = true;
        self.live_connections.appendAssumeCapacity(conn);
        if (!conn.dedicated) self.connections.putAssumeCapacity(conn.remote, conn);
    }

    /// Room for registerLocked. Under conn_mu.
    fn reserveLocked(self: *Self) !void {
        try self.live_connections.ensureUnusedCapacity(self.alloc, 1);
        try self.connections.ensureUnusedCapacity(self.alloc, 1);
    }

    /// The connection a send to `key` uses, with a reference, or null.
    /// Under conn_mu.
    fn lookupLocked(self: *Self, key: RemoteKey) ?*TcpConnection {
        const conn = self.connections.get(key) orelse
            (if (self.config.reuse_connection_by_host) self.findConnectionByHostLocked(key.addr, key.family) else null) orelse
            return null;
        return self.channels.acquire(conn.channel);
    }

    pub fn transport(self: *Self) Transport {
        return .{ .ctx = self, .vtable = &tcp_vtable };
    }

    // ── Internal helpers ──────────────────────────────────────────────────────

    fn dispatchToHandlers(self: *Self, data: []const u8, src: Locator, channel: Channel) void {
        var snap: [MAX_RECEIVE_HANDLERS]ReceiveHandler = undefined;
        const count = self.beginDispatch(&snap);
        var frame: DispatchFrame = .{ .owner = self, .prev = dispatch_stack };
        dispatch_stack = &frame;
        defer {
            dispatch_stack = frame.prev;
            self.endDispatch();
        }
        for (snap[0..count]) |h| h.on_receive(h.ctx, data, src, channel);
    }

    /// Snapshots `handlers` into `snap` and counts a dispatch running from
    /// it, until `endDispatch`.
    fn beginDispatch(self: *Self, snap: *[MAX_RECEIVE_HANDLERS]ReceiveHandler) usize {
        self.handler_mu.lock();
        defer self.handler_mu.unlock();
        std.debug.assert(self.handlers.items.len <= snap.len);
        for (self.handlers.items, 0..) |h, i| snap[i] = h;
        self.dispatching += 1;
        return self.handlers.items.len;
    }

    fn endDispatch(self: *Self) void {
        self.handler_mu.lock();
        defer self.handler_mu.unlock();
        self.dispatching -= 1;
        // Not only at zero: an unlisten from inside a dispatch waits for
        // the count to fall to its own.
        self.dispatch_cond.broadcast();
    }

    /// Waits until the only dispatches left are this thread's own, which
    /// can finish only after the caller returns.
    fn waitDispatchesDrained(self: *Self) void {
        var own: usize = 0;
        var f = dispatch_stack;
        while (f) |frame| : (f = frame.prev) {
            if (frame.owner == self) own += 1;
        }
        self.handler_mu.lock();
        defer self.handler_mu.unlock();
        while (self.dispatching > own) self.dispatch_cond.wait(&self.handler_mu);
    }

    /// Notify every registered handler's on_channel_closed, if set, that
    /// `channel` has closed. Same snapshot-then-call shape as
    /// dispatchToHandlers, for the same lock-discipline reasons.
    fn dispatchChannelClosed(self: *Self, channel: Channel) void {
        var snap: [MAX_RECEIVE_HANDLERS]ReceiveHandler = undefined;
        const count = self.beginDispatch(&snap);
        var frame: DispatchFrame = .{ .owner = self, .prev = dispatch_stack };
        dispatch_stack = &frame;
        defer {
            dispatch_stack = frame.prev;
            self.endDispatch();
        }
        for (snap[0..count]) |h| if (h.on_channel_closed) |cb| cb(h.ctx, channel);
    }

    /// With `conn_mu` held, `handler` just unlistened: a connection holding
    /// a frame for it stops waiting on it, and offers the frame again to
    /// the handlers left, so that nothing calls into `handler` afterwards.
    fn forgetRoomHandlerLocked(self: *Self, handler: ReceiveHandler) void {
        const b = self.backend orelse return;
        self.room_mu.lock();
        defer self.room_mu.unlock();
        for (self.live_connections.items) |conn| {
            const h = conn.room_handler orelse continue;
            if (h.ctx != handler.ctx) continue;
            h.cancel_room.?(h.ctx, &conn.room);
            conn.room_handler = null;
            conn.room_made.store(true, .seq_cst);
            b.resumeInput(&conn.source);
        }
    }

    fn hasHandler(self: *Self, ctx: *anyopaque) bool {
        self.handler_mu.lock();
        defer self.handler_mu.unlock();
        for (self.handlers.items) |h| {
            if (h.ctx == ctx) return true;
        }
        return false;
    }

    fn removeHandlerFromListLocked(self: *Self, handler: ReceiveHandler) void {
        for (self.handlers.items, 0..) |h, i| {
            if (h.ctx == handler.ctx) {
                _ = self.handlers.swapRemove(i);
                break;
            }
        }
    }

    /// Remove `handler` from the handlers list. Used by vtListen error paths.
    /// May be called with or without conn_mu held; it only takes handler_mu.
    fn rollbackHandler(self: *Self, handler: ReceiveHandler) void {
        self.handler_mu.lock();
        defer self.handler_mu.unlock();
        self.removeHandlerFromListLocked(handler);
    }

    fn appendHandlerLocked(self: *Self, handler: ReceiveHandler) !void {
        self.handler_mu.lock();
        defer self.handler_mu.unlock();
        if (self.handlers.items.len >= MAX_RECEIVE_HANDLERS) return error.TooManyHandlers;
        try self.handlers.append(self.alloc, handler);
    }

    /// Stops listening. The caller finishes the result without conn_mu.
    fn closeListenerLocked(self: *Self) ClosedListener {
        const listener = self.listener;
        self.listener = null;
        if (self.listen_fd) |fd| {
            // A source's fd is closed once it is off the backend.
            if (listener == null) socketClose(fd);
            self.listen_fd = null;
        }
        self.listen_port = 0;
        self.listen_family = .v4;
        self.listen_addr = std.mem.zeroes([16]u8);
        self.listen_generation +%= 1;
        return .{ .listener = listener };
    }

    /// What closeListenerLocked leaves to do without conn_mu.
    const ClosedListener = struct {
        listener: ?*Listener = null,

        fn finish(self: ClosedListener, t: *TcpTransport) void {
            if (self.listener) |l| {
                t.backend.?.unregister(&l.source);
                socketClose(l.fd);
                t.alloc.destroy(l);
            }
        }
    };

    fn removeConnection(self: *Self, conn: *TcpConnection) void {
        self.conn_mu.lock();
        defer self.conn_mu.unlock();
        // Only remove the entry if the map still points to this exact connection.
        // A replacement may have been inserted at the same key before this call
        // (e.g. the old connection closes after vtSend already re-dialed) — in
        // that case we must not evict the new connection.
        if (self.connections.get(conn.remote)) |stored| {
            if (stored == conn) _ = self.connections.remove(conn.remote);
        }
    }

    /// Return an existing connection for `key` (or a same-host connection when
    /// reuse_connection_by_host is set), dialing a new one if none exists.
    /// The caller releases the returned connection with releaseConn.
    ///
    /// The nonblocking `connect()` is made WITHOUT holding conn_mu. A TOCTOU
    /// race (two threads both see no connection and both dial) is resolved
    /// by a re-check under the lock after dialing (registerDialed): the loser
    /// closes its socket and returns the winner's connection.
    fn ensureConnection(self: *Self, key: RemoteKey) !*TcpConnection {
        // Fast path: connection already exists.
        {
            self.conn_mu.lock();
            defer self.conn_mu.unlock();
            if (self.stopping.load(.acquire)) return error.TransportClosed;
            if (self.backend == null) return error.NoProgressBackend;
            if (self.lookupLocked(key)) |conn| return conn;
        }

        // Slow path: dial without holding conn_mu.
        const new_conn = try dialConnection(self.alloc, key, self.config);
        new_conn.owner = self;
        new_conn.channel = self.channels.insert(self.alloc, new_conn) catch |err| {
            socketClose(new_conn.fd);
            self.alloc.destroy(new_conn);
            return err;
        };

        // Bumping here, before knowing whether this dial wins or loses the
        // TOCTOU race in registerDialed, is deliberate: connection_generations
        // is already documented as monotonic and not required to correspond
        // 1:1 to surviving connections (bumpGenerationLocked's own doc
        // comment), so a spurious extra bump from a losing racer is harmless
        // — it still leaves every live TcpConnection object with its own
        // distinct generation, which is all Channel identity needs.
        {
            self.conn_mu.lock();
            defer self.conn_mu.unlock();
            _ = self.bumpGenerationLocked(key);
        }
        return self.registerDialed(new_conn, key);
    }

    // ── On the backend ────────────────────────────────────────────────────────

    /// Registers a connection dialed on the backend, with a reference for the
    /// caller, unless another dial to the remote won meanwhile or the
    /// transport is closing.
    fn registerDialed(self: *Self, conn: *TcpConnection, key: RemoteKey) !*TcpConnection {
        self.conn_mu.lock();
        const refused: ?anyerror = if (self.stopping.load(.acquire)) error.TransportClosed else null;
        const winner = if (refused == null) self.lookupLocked(key) else null;
        if (refused != null or winner != null or !self.sourceLocked(conn)) {
            self.conn_mu.unlock();
            self.discardUnsourced(conn);
            if (winner) |w| return w;
            return refused orelse error.OutOfMemory;
        }
        _ = self.channels.acquire(conn.channel).?;
        // The dial completes, or fails, on output readiness.
        if (conn.connecting) self.backend.?.armOutput(&conn.source);
        self.conn_mu.unlock();
        return conn;
    }

    /// Registers a new connection on a backend: in the connection map and
    /// live_connections, and as a source, so it is read from now on. False
    /// without room. Under conn_mu.
    fn sourceLocked(self: *Self, conn: *TcpConnection) bool {
        self.reserveLocked() catch return false;
        conn.source = .{ .handle = conn.fd, .ctx = conn, .service = serviceConn, .writable = onConnWritable };
        self.backend.?.register(&conn.source) catch return false;
        self.registerLocked(conn);
        return true;
    }

    /// Closes and frees a connection that never became a source.
    fn discardUnsourced(self: *Self, conn: *TcpConnection) void {
        closeConnFdOnce(conn);
        self.freeConn(conn);
    }

    /// Takes a connection accepted on a backend.
    fn adoptAccepted(self: *Self, fd: posix.socket_t, addr: *const posix.sockaddr.storage) void {
        setSockNoSigPipe(fd);
        setNoDelay(fd, self.config);
        const remote = sockaddrToRemoteKey(@ptrCast(addr)) orelse return socketClose(fd);
        setNonblocking(fd) catch return socketClose(fd);
        const conn = self.alloc.create(TcpConnection) catch return socketClose(fd);
        conn.* = .{
            .alloc = self.alloc,
            .fd = fd,
            .fd_open = std.atomic.Value(bool).init(true),
            .remote = remote,
            .send_mu = .{},
            .owner = self,
        };
        conn.channel = self.channels.insert(self.alloc, conn) catch {
            socketClose(fd);
            self.alloc.destroy(conn);
            return;
        };
        self.conn_mu.lock();
        _ = self.bumpGenerationLocked(remote);
        const kept = self.sourceLocked(conn);
        self.conn_mu.unlock();
        if (!kept) self.discardUnsourced(conn);
    }

    /// Closes a connection on a backend, unless someone else is: from its
    /// service (at the end of its stream, or on a failed dial or write).
    fn closeOnBackend(self: *Self, conn: *TcpConnection) void {
        {
            self.conn_mu.lock();
            defer self.conn_mu.unlock();
            if (conn.closing) return;
            conn.closing = true;
            for (self.live_connections.items, 0..) |live, i| {
                if (live == conn) {
                    _ = self.live_connections.swapRemove(i);
                    break;
                }
            }
            // While unlisten still finds it: its handler is not called
            // once unlisten returns.
            conn.releaseRoom();
            self.reaping += 1;
        }
        self.finishClose(conn);
        self.conn_mu.lock();
        defer self.conn_mu.unlock();
        self.reaping -= 1;
        if (self.reaping == 0) self.reap_cond.broadcast();
    }

    /// Closes a connection on a backend that the caller has claimed
    /// (`closing`): takes it off the backend, closes its fd and drops the
    /// owner's reference.
    fn finishClose(self: *Self, conn: *TcpConnection) void {
        self.backend.?.unregister(&conn.source);
        // Its handler no longer wakes it.
        conn.releaseRoom();
        self.removeConnection(conn);
        closeConnFdOnce(conn);
        conn.send_mu.lock();
        self.dropTailLocked(conn);
        conn.send_mu.unlock();
        // Its waiting senders try again, and fail or dial anew.
        self.unblock(conn);
        if (conn.frame.len > 0) self.alloc.free(conn.frame);
        conn.frame = &.{};
        if (conn.held.len > 0) self.alloc.free(conn.held);
        conn.held = &.{};
        conn.clearTaken();
        if (conn.backlog.len > 0) self.alloc.free(conn.backlog);
        conn.backlog = &.{};
        self.freeConn(conn);
    }

    fn dropTailLocked(self: *Self, conn: *TcpConnection) void {
        if (conn.tail.len > 0) self.alloc.free(conn.tail);
        conn.tail = &.{};
        conn.tail_off = 0;
    }

    /// Keeps the bytes of the frame `hdr` ++ `iovecs` past the first `sent`
    /// as `conn`'s tail. Under send_mu.
    fn keepTailLocked(self: *Self, conn: *TcpConnection, hdr: *const [4]u8, iovecs: []const IoVec, sent: usize) error{OutOfMemory}!void {
        var total: usize = hdr.len;
        for (iovecs) |iov| total += iov.len;
        const tail = try self.alloc.alloc(u8, total - sent);
        var skip = sent;
        var pos: usize = 0;
        const head = [_]IoVec{.{ .base = hdr, .len = hdr.len }};
        for ([_][]const IoVec{ &head, iovecs }) |list| {
            for (list) |iov| {
                const bytes = iov.base[0..iov.len];
                const from = @min(skip, bytes.len);
                skip -= from;
                @memcpy(tail[pos..][0 .. bytes.len - from], bytes[from..]);
                pos += bytes.len - from;
            }
        }
        conn.tail = tail;
        conn.tail_off = 0;
    }

    const Flush = enum { done, again, failed };

    /// Writes what the socket takes of `conn`'s tail, arming output for
    /// the rest. Under send_mu.
    fn flushTailLocked(self: *Self, conn: *TcpConnection) Flush {
        if (comptime !poll_backend.supported) unreachable;
        while (conn.tail_off < conn.tail.len) {
            const rest = conn.tail[conn.tail_off..];
            const n = c.send(conn.fd, rest.ptr, rest.len, @intCast(MSG_NOSIGNAL));
            if (n < 0) switch (sock.lastError()) {
                .interrupted => continue,
                .would_block => {
                    self.backend.?.armOutput(&conn.source);
                    return .again;
                },
                else => return .failed,
            };
            conn.tail_off += @intCast(n);
        }
        self.dropTailLocked(conn);
        return .done;
    }

    /// Writes one frame, `hdr` then `iovecs`, on a connection on a backend
    /// without blocking. Under send_mu, its fd open.
    fn sendFrameNonblockingLocked(self: *Self, conn: *TcpConnection, hdr: *const [4]u8, iovecs: []const IoVec) !SendOutcome {
        if (comptime !poll_backend.supported) unreachable;
        if (conn.tail.len > 0) return self.wouldBlockLocked(conn);
        if (conn.connecting) {
            // Written once the dial completes; output is armed for it.
            try self.keepTailLocked(conn, hdr, iovecs, 0);
            return .completed;
        }
        var parts: [1 + MAX_GATHER]IoVec = undefined;
        parts[0] = .{ .base = hdr, .len = hdr.len };
        @memcpy(parts[1..][0..iovecs.len], iovecs);
        var total: usize = 0;
        for (parts[0 .. 1 + iovecs.len]) |iov| total += iov.len;
        const sent = try sendParts(conn.fd, parts[0 .. 1 + iovecs.len]) orelse {
            self.backend.?.armOutput(&conn.source);
            return self.wouldBlockLocked(conn);
        };
        if (sent == total) return .completed;
        self.keepTailLocked(conn, hdr, iovecs, sent) catch {
            // Mid-frame, the stream can carry nothing else.
            socketShutdown(conn.fd, SHUT_RDWR);
            return error.OutOfMemory;
        };
        self.backend.?.armOutput(&conn.source);
        return .completed;
    }

    fn wouldBlockLocked(self: *Self, conn: *TcpConnection) SendOutcome {
        _ = self.sends_would_block.fetchAdd(1, .monotonic);
        self.markBlocked(conn);
        return .would_block;
    }

    /// A send on `conn` would block. Under its send_mu.
    fn markBlocked(self: *Self, conn: *TcpConnection) void {
        self.writable_mu.lock();
        defer self.writable_mu.unlock();
        if (conn.blocked) return;
        conn.blocked = true;
        self.blocked_count += 1;
    }

    /// `conn` drained, or closed: every waiter tries again.
    fn unblock(self: *Self, conn: *TcpConnection) void {
        self.writable_mu.lock();
        defer self.writable_mu.unlock();
        if (!conn.blocked) return;
        conn.blocked = false;
        self.blocked_count -= 1;
        self.drains += 1;
        self.runWritableLocked();
    }

    /// Runs and dequeues every waiter.
    fn runWritableLocked(self: *Self) void {
        var it = self.writable_waiters;
        self.writable_waiters = null;
        while (it) |w| {
            it = w.next;
            w.next = null;
            w.queued = false;
            w.drains_seen = self.drains;
            w.on_writable(w);
        }
    }

    /// Queues `waiter` until a connection that blocked drains or closes,
    /// or runs it now if none is blocked, or if one drained or closed since
    /// it last ran: the connection that blocked its send may be that one,
    /// with no waiter to run then, while another stays blocked.
    fn vtNotifyWritable(ctx: *anyopaque, waiter: *WritableWaiter) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writable_mu.lock();
        defer self.writable_mu.unlock();
        if (waiter.drains_seen != self.drains) {
            self.cancelWritableLocked(waiter);
            waiter.drains_seen = self.drains;
            waiter.on_writable(waiter);
            return;
        }
        if (!waiter.queued) {
            waiter.next = self.writable_waiters;
            self.writable_waiters = waiter;
            waiter.queued = true;
        }
        if (self.blocked_count == 0) self.runWritableLocked();
    }

    fn vtCancelWritable(ctx: *anyopaque, waiter: *WritableWaiter) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writable_mu.lock();
        defer self.writable_mu.unlock();
        self.cancelWritableLocked(waiter);
    }

    fn cancelWritableLocked(self: *Self, waiter: *WritableWaiter) void {
        if (!waiter.queued) return;
        var link = &self.writable_waiters;
        while (link.*) |w| : (link = &w.next) {
            if (w == waiter) {
                link.* = w.next;
                break;
            }
        }
        waiter.next = null;
        waiter.queued = false;
    }

    fn vtAttachBackend(ctx: *anyopaque, backend: ProgressBackend) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.conn_mu.lock();
        defer self.conn_mu.unlock();
        if (self.backend) |b| {
            if (b.ctx == backend.ctx) return;
            return error.AttachedElsewhere;
        }
        if (!backend.hasSources()) return error.BackendHasNoSources;
        self.backend = backend;
    }

    fn findConnectionByHostLocked(self: *Self, addr: [16]u8, family: AddrFamily) ?*TcpConnection {
        var it = self.connections.valueIterator();
        while (it.next()) |conn_ptr| {
            const conn = conn_ptr.*;
            if (conn.remote.family != family) continue;
            const n: usize = if (family == .v4) 4 else 16;
            if (std.mem.eql(u8, conn.remote.addr[0..n], addr[0..n])) return conn;
        }
        return null;
    }

    // ── Vtable implementations ────────────────────────────────────────────────

    fn vtCanReach(_: *anyopaque, loc: *const Locator) bool {
        return switch (loc.*) {
            .tcp_v4, .tcp_v6 => true,
            else => false,
        };
    }

    fn vtSend(ctx: *anyopaque, loc: *const Locator, data: []const u8) anyerror!void {
        const iov = [_]IoVec{.{ .base = data.ptr, .len = data.len }};
        switch (try vtSendGather(ctx, loc, &iov)) {
            .completed, .dropped => {},
            .would_block => return error.WouldBlock,
        }
    }

    /// The length of the frame `iovecs` makes, checked.
    fn frameLen(iovecs: []const IoVec) !u32 {
        if (iovecs.len > MAX_GATHER) return error.MessageTooLarge;
        var total: usize = 0;
        for (iovecs) |iov| total += iov.len;
        if (total == 0) return error.EmptyMessage; // a 0-length prefix is a fatal framing error for the receiver
        if (total > MAX_MSG_LEN) return error.MessageTooLarge;
        return @intCast(total);
    }

    /// Writes one frame on `conn`, never blocking. error.ChannelClosed once
    /// its fd is closed.
    fn sendFrame(self: *Self, conn: *TcpConnection, iovecs: []const IoVec) !SendOutcome {
        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, try frameLen(iovecs), .big);
        conn.send_mu.lock();
        defer conn.send_mu.unlock();
        // Checked under send_mu: closeConnFdOnce also takes send_mu around
        // its close, so a close cannot interleave with the writes below, and
        // a closed fd is never written to (on POSIX the fd number can
        // otherwise be reused by the OS for an unrelated socket).
        if (!conn.fd_open.load(.acquire)) return error.ChannelClosed;
        return self.sendFrameNonblockingLocked(conn, &hdr, iovecs);
    }

    /// After a write on `conn` failed: shuts it down, so its service reads
    /// the end of the stream and closes it.
    fn abandonConnection(conn: *TcpConnection) void {
        conn.send_mu.lock();
        defer conn.send_mu.unlock();
        if (conn.fd_open.load(.acquire)) socketShutdown(conn.fd, SHUT_RDWR);
    }

    fn vtSendGather(ctx: *anyopaque, loc: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome {
        const self: *Self = @ptrCast(@alignCast(ctx));
        _ = try frameLen(iovecs);
        const key = locatorToRemoteKey(loc) orelse return error.UnsupportedLocator;

        const conn = try self.ensureConnection(key);
        defer self.releaseConn(conn);

        // Try to send. If the write fails (stale connection), remove and re-dial once.
        if (self.sendFrame(conn, iovecs)) |outcome| return outcome else |err| switch (err) {
            error.SendFailed, error.ChannelClosed => {},
            else => return err,
        }

        // Write failed — remove the dead connection and re-dial once.
        // Use conn.remote (the actual stored key) rather than `key`: when the
        // connection was obtained via reuse_connection_by_host, it is stored
        // under the original key (e.g. port_A), not the requested key (port_B).
        // Removing by `key` would be a no-op, leaving the dead entry in the map
        // and causing ensureConnection to return the same dead connection again.
        self.removeConnection(conn);
        // Shut the old connection down before re-dialing: its service reads
        // the end of the stream and closes it.
        abandonConnection(conn);
        const new_conn = try self.ensureConnection(key);
        defer self.releaseConn(new_conn);
        return self.sendFrame(new_conn, iovecs) catch |err| switch (err) {
            error.ChannelClosed => error.SendFailed,
            else => err,
        };
    }

    /// Send on the exact connection `channel` identifies, bypassing
    /// ensureConnection's dial-or-reuse resolution entirely. Unlike vtSend,
    /// never redials on failure — a stale/closed channel is the caller's own
    /// state transition to handle, not something to paper over by silently
    /// reconnecting to a different socket than the one explicitly asked for.
    fn vtSendOnChannel(ctx: *anyopaque, channel: Channel, locator: *const Locator, data: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const iov = [_]IoVec{.{ .base = data.ptr, .len = data.len }};
        _ = try frameLen(&iov);

        const conn = self.channels.acquire(channel) orelse return error.ChannelClosed;
        defer self.releaseConn(conn);

        // A TCP channel already has exactly one peer; locator is accepted
        // for signature uniformity with UDP (§4.4) but not consulted to pick
        // a route. Debug-only: catches a caller passing the wrong locator
        // back alongside a channel, which would silently do the right thing
        // here but signals a bug in the caller.
        if (locatorToRemoteKey(locator)) |want| {
            std.debug.assert(std.meta.eql(want, conn.remote));
        }

        switch (try self.sendFrame(conn, &iov)) {
            .completed, .dropped => {},
            .would_block => return error.WouldBlock,
        }
    }

    /// A new connection to `remote` of the caller's own, dialed even when
    /// one exists: replies on it reach the listening handlers, ordinary
    /// sends never use it, and vtCloseChannel closes it.
    fn vtOpenChannel(ctx: *anyopaque, local: *const Locator, remote: *const Locator) anyerror!Channel {
        _ = local;
        const self: *Self = @ptrCast(@alignCast(ctx));
        const key = locatorToRemoteKey(remote) orelse return error.UnsupportedLocator;
        {
            self.conn_mu.lock();
            defer self.conn_mu.unlock();
            if (self.stopping.load(.acquire)) return error.TransportClosed;
            if (self.backend == null) return error.NoProgressBackend;
        }
        const conn = try dialConnection(self.alloc, key, self.config);
        conn.owner = self;
        conn.dedicated = true;
        // Returned from this copy: once conn_mu is released below, the
        // backend may close and free the connection.
        const channel = self.channels.insert(self.alloc, conn) catch |err| {
            socketClose(conn.fd);
            self.alloc.destroy(conn);
            return err;
        };
        conn.channel = channel;
        self.conn_mu.lock();
        if (self.stopping.load(.acquire) or !self.sourceLocked(conn)) {
            const err: anyerror = if (self.stopping.load(.acquire)) error.TransportClosed else error.OutOfMemory;
            self.conn_mu.unlock();
            self.discardUnsourced(conn);
            return err;
        }
        // The dial completes, or fails, on output readiness.
        if (conn.connecting) self.backend.?.armOutput(&conn.source);
        self.conn_mu.unlock();
        return channel;
    }

    /// Closes a connection from vtOpenChannel; other and stale channels
    /// are left alone.
    fn vtCloseChannel(ctx: *anyopaque, channel: Channel) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const conn = self.channels.acquire(channel) orelse return;
        defer self.releaseConn(conn);
        if (conn.dedicated) self.closeOnBackend(conn);
    }

    fn vtListen(ctx: *anyopaque, locator: *const Locator, handler: ReceiveHandler) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const family: AddrFamily = switch (locator.*) {
            .tcp_v4 => .v4,
            .tcp_v6 => .v6,
            else => return error.UnsupportedLocator,
        };
        const port: u16 = switch (locator.*) {
            .tcp_v4 => |l| l.port,
            .tcp_v6 => |l| l.port,
            else => unreachable,
        };

        self.conn_mu.lock();

        // The listen socket and its connections are serviced only as
        // sources on a backend.
        if (self.backend == null) {
            self.conn_mu.unlock();
            return error.NoProgressBackend;
        }

        if (self.listen_fd != null) {
            if (self.listen_family != family) {
                self.conn_mu.unlock();
                return error.PortConflict;
            }
            if (port != 0 and self.listen_port != port) {
                self.conn_mu.unlock();
                return error.PortConflict;
            }
            self.appendHandlerLocked(handler) catch |err| {
                self.conn_mu.unlock();
                return err;
            };
            self.conn_mu.unlock();
            return; // already listening; handler added above
        }

        const advertise_addr = resolveAdvertiseAddress(self.config.bind_address, locator, family) catch |err| {
            self.conn_mu.unlock();
            return err;
        };

        self.appendHandlerLocked(handler) catch |err| {
            self.conn_mu.unlock();
            return err;
        };

        const fd = bindListenTcp(self.config, port, family) catch |err| {
            self.rollbackHandler(handler);
            self.conn_mu.unlock();
            return err;
        };

        // When port=0, read back the OS-assigned port via getsockname.
        var actual_port = port;
        if (port == 0) {
            switch (family) {
                .v4 => {
                    var sa: posix.sockaddr.in = undefined;
                    var sa_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
                    if (c.getsockname(fd, @ptrCast(&sa), &sa_len) == 0)
                        actual_port = std.mem.bigToNative(u16, sa.port);
                },
                .v6 => {
                    var sa: posix.sockaddr.in6 = undefined;
                    var sa_len: posix.socklen_t = @sizeOf(posix.sockaddr.in6);
                    if (c.getsockname(fd, @ptrCast(&sa), &sa_len) == 0)
                        actual_port = std.mem.bigToNative(u16, sa.port);
                },
            }
        }
        self.listen_fd = fd;
        self.listen_port = actual_port;
        self.listen_family = family;
        self.listen_addr = advertise_addr;
        self.listen_generation +%= 1;

        self.listenOnBackend(self.backend.?, fd) catch |err| {
            // Not yet a source, so closed here.
            _ = self.closeListenerLocked();
            self.rollbackHandler(handler);
            self.conn_mu.unlock();
            return err;
        };
        self.conn_mu.unlock();
    }

    /// Makes the listen socket a source of `b`. Under conn_mu.
    fn listenOnBackend(self: *Self, b: ProgressBackend, fd: posix.socket_t) !void {
        try setNonblocking(fd);
        const l = try self.alloc.create(Listener);
        errdefer self.alloc.destroy(l);
        l.* = .{ .transport = self, .fd = fd, .source = .{ .handle = fd, .ctx = l, .service = serviceListener } };
        try b.register(&l.source);
        self.listener = l;
    }

    fn vtJoinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {
        return error.UnsupportedOperation;
    }

    fn vtLeaveMulticast(_: *anyopaque, _: *const Locator) void {}

    fn vtUnlisten(ctx: *anyopaque, _: *const Locator, handler: ReceiveHandler) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var listener: ClosedListener = .{};
        self.conn_mu.lock();
        self.handler_mu.lock();
        self.removeHandlerFromListLocked(handler);
        const no_handlers = self.handlers.items.len == 0;
        self.handler_mu.unlock();
        self.forgetRoomHandlerLocked(handler);

        if (!self.stopping.load(.acquire)) {
            if (no_handlers) listener = self.closeListenerLocked();
        }
        self.conn_mu.unlock();

        listener.finish(self);
        // A dispatch may still call `handler` from its snapshot: the
        // caller frees its ctx once this returns.
        self.waitDispatchesDrained();
    }

    fn vtUnicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        out.clearRetainingCapacity();
        self.conn_mu.lock();
        defer self.conn_mu.unlock();
        if (self.listen_fd == null) return;
        try out.append(alloc, switch (self.listen_family) {
            .v4 => Locator.tcp4(self.listen_addr[0..4].*, self.listen_port),
            .v6 => Locator.tcp6(self.listen_addr, self.listen_port),
        });
    }

    fn vtSetLocatorChangeHandler(ctx: *anyopaque, handler: ?LocatorChangeHandler) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.lch_mu.lock();
        defer self.lch_mu.unlock();
        self.locator_change_handler = handler;
    }

    fn vtClose(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    fn vtConnectionGeneration(ctx: *anyopaque, loc: *const Locator) u32 {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const key = locatorToRemoteKey(loc) orelse return 0;
        self.conn_mu.lock();
        defer self.conn_mu.unlock();
        return self.connection_generations.get(key) orelse 0;
    }

    /// A connection delivers in order what it accepts; a send that fails
    /// says so, and one broken connection gives way to the next generation.
    fn vtReportsLoss(_: *anyopaque, loc: *const Locator) bool {
        return locatorToRemoteKey(loc) != null;
    }

    /// A full socket buffer is `would_block`.
    fn vtBlocksWhenFull(_: *anyopaque, loc: *const Locator) bool {
        return locatorToRemoteKey(loc) != null;
    }

    /// The largest message a reliable writer sends whole over TCP. Well under
    /// both MAX_MSG_LEN and what a receiving participant's ingress takes
    /// from one peer, which drops anything larger on every retry
    /// (DomainParticipantImpl asserts it). Raising it waits until every
    /// zzdds release a writer could meet takes the larger messages.
    pub const max_message: usize = 1024 * 1024;

    fn vtMaxMessage(_: *anyopaque, _: *const Locator) usize {
        return max_message;
    }
};

// ── Vtable singleton ──────────────────────────────────────────────────────────

const tcp_vtable = Transport.Vtable{
    .capabilities = .{ .unicast = true, .multicast = false },
    .attach_backend = TcpTransport.vtAttachBackend,
    .can_reach = TcpTransport.vtCanReach,
    .send = TcpTransport.vtSend,
    .send_gather = TcpTransport.vtSendGather,
    .notify_writable = TcpTransport.vtNotifyWritable,
    .cancel_writable = TcpTransport.vtCancelWritable,
    .send_on_channel = TcpTransport.vtSendOnChannel,
    .open_channel = TcpTransport.vtOpenChannel,
    .close_channel = TcpTransport.vtCloseChannel,
    .listen = TcpTransport.vtListen,
    .join_multicast = TcpTransport.vtJoinMulticast,
    .leave_multicast = TcpTransport.vtLeaveMulticast,
    .unlisten = TcpTransport.vtUnlisten,
    .unicast_locators = TcpTransport.vtUnicastLocators,
    .set_locator_change_handler = TcpTransport.vtSetLocatorChangeHandler,
    .close = TcpTransport.vtClose,
    .connection_generation = TcpTransport.vtConnectionGeneration,
    .reports_loss = TcpTransport.vtReportsLoss,
    .blocks_when_full = TcpTransport.vtBlocksWhenFull,
    .max_message = TcpTransport.vtMaxMessage,
};

// ── On a backend ──────────────────────────────────────────────────────────────

/// Source.service for the listen socket on a backend: accepts the
/// connections pending now, each a source from then on.
fn serviceListener(ctx: *anyopaque, budget: u32, _: *[backend_mod.service_scratch_len]u8) u32 {
    if (comptime !poll_backend.supported) unreachable;
    const l: *Listener = @ptrCast(@alignCast(ctx));
    var handled: u32 = 0;
    while (handled < budget) {
        var addr: posix.sockaddr.storage = undefined;
        var len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        const rc = c.accept(l.fd, @ptrCast(&addr), &len);
        if (rc < 0) switch (sock.lastError()) {
            .would_block => break,
            .interrupted => continue,
            .connection_aborted => {
                handled += 1;
                continue;
            },
            else => |err| {
                // Tried again when next ready.
                log.transport.warn("tcp: transient accept error: {t}", .{err});
                break;
            },
        };
        handled += 1;
        l.transport.adoptAccepted(sock.handle(rc), &addr);
    }
    return handled;
}

/// Source.service for a connection on a backend: reads what is queued now
/// and dispatches each complete frame to the handlers, keeping a partial
/// one for the next read. A frame a handler has no room for is held, and
/// reading stops until it is taken. Closes the connection at the end of its
/// stream or on a bad frame.
fn serviceConn(ctx: *anyopaque, budget: u32, scratch: *[backend_mod.service_scratch_len]u8) u32 {
    if (comptime !poll_backend.supported) unreachable;
    const conn: *TcpConnection = @ptrCast(@alignCast(ctx));
    if (conn.held.len > 0) switch (conn.retryHeld()) {
        .ok => {},
        .held => return 0,
        .bad => {
            conn.owner.closeOnBackend(conn);
            return 1;
        },
    };
    // With no frame partly read, a read takes a chunk that may hold
    // several frames into the backend's scratch.
    const buf: []u8 = scratch;
    var handled: u32 = 0;
    while (handled < budget) {
        // A partly read frame takes the bytes in place.
        const into: []u8 = if (conn.frame.len > 0) conn.frame[conn.frame_off..] else buf;
        const n = c.recv(conn.fd, into.ptr, into.len, 0);
        if (n < 0) switch (sock.lastError()) {
            .would_block => break,
            .interrupted => continue,
            else => {
                conn.owner.closeOnBackend(conn);
                return handled + 1;
            },
        };
        handled += 1;
        const read: usize = @intCast(n);
        const fed: TcpConnection.Fed = if (read == 0)
            .bad
        else if (conn.frame.len > 0)
            (if (conn.frameRead(read)) .ok else .held)
        else
            conn.feed(buf[0..read]);
        switch (fed) {
            .ok => {},
            .held => return handled,
            .bad => {
                conn.owner.closeOnBackend(conn);
                return handled;
            },
        }
    }
    return handled;
}

/// Source.writable for a connection on a backend: its dial completed or
/// failed, or its socket can take more of a tail, or more after a send
/// would have blocked.
fn onConnWritable(ctx: *anyopaque) void {
    if (comptime !poll_backend.supported) unreachable;
    const conn: *TcpConnection = @ptrCast(@alignCast(ctx));
    const self = conn.owner;
    conn.send_mu.lock();
    var failed = !conn.fd_open.load(.acquire);
    if (!failed and conn.connecting) {
        if (socketError(conn.fd) != 0) failed = true else conn.connecting = false;
    }
    const drained = !failed and switch (self.flushTailLocked(conn)) {
        .done => true,
        .again => false,
        .failed => blk: {
            failed = true;
            break :blk false;
        },
    };
    conn.send_mu.unlock();
    if (failed) return self.closeOnBackend(conn);
    if (drained) self.unblock(conn);
}

// ── Socket helpers ────────────────────────────────────────────────────────────

fn resolveAdvertiseAddress(bind_address: []const u8, locator: *const Locator, family: AddrFamily) ![16]u8 {
    var out = std.mem.zeroes([16]u8);
    switch (family) {
        .v4 => {
            const ip: [4]u8 = if (bind_address.len > 0)
                try parseIpv4(bind_address)
            else switch (locator.*) {
                .tcp_v4 => |l| l.addr,
                else => unreachable,
            };
            if (isZeroV4(ip)) return error.WildcardAdvertiseAddress;
            @memcpy(out[0..4], &ip);
        },
        .v6 => {
            out = if (bind_address.len > 0)
                try parseIpv6(bind_address)
            else switch (locator.*) {
                .tcp_v6 => |l| l.addr,
                else => unreachable,
            };
            if (isZeroV6(out)) return error.WildcardAdvertiseAddress;
        },
    }
    return out;
}

/// Requests `config`'s buffer sizes on `fd`, before it listens or connects:
/// TCP fixes its window scale then, and an accepted connection takes its
/// listener's sizes.
fn requestBuffers(fd: posix.socket_t, config: schema.TcpConfig, kind: []const u8, port: u16) void {
    var buf: [40]u8 = undefined;
    const what = std.fmt.bufPrint(&buf, "tcp: {s} port {d}", .{ kind, port }) catch "tcp";
    sock.requestBufferSize(fd, .receive, config.recv_buffer_size, what);
    sock.requestBufferSize(fd, .send, config.send_buffer_size, what);
}

fn bindListenTcp(config: schema.TcpConfig, port: u16, family: AddrFamily) !posix.socket_t {
    const bind_address = config.bind_address;
    const af: u32 = if (family == .v4) posix.AF.INET else posix.AF.INET6;
    const fd = try socketCreate(af, posix.SOCK.STREAM);
    errdefer socketClose(fd);

    var opt: i32 = 1;
    _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &opt, @sizeOf(i32));
    setSockNoSigPipe(fd);
    setNoDelay(fd, config);
    requestBuffers(fd, config, "listener", port);

    switch (family) {
        .v4 => {
            const bind_ip: u32 = if (bind_address.len > 0)
                @bitCast(try parseIpv4(bind_address))
            else
                0; // INADDR_ANY
            const addr = posix.sockaddr.in{
                .family = posix.AF.INET,
                .port = std.mem.nativeToBig(u16, port),
                .addr = bind_ip,
            };
            if (c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0)
                return error.BindFailed;
        },
        .v6 => {
            const bind_ip: [16]u8 = if (bind_address.len > 0)
                try parseIpv6(bind_address)
            else
                std.mem.zeroes([16]u8); // IN6ADDR_ANY
            const addr = posix.sockaddr.in6{
                .family = posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, port),
                .flowinfo = 0,
                .addr = bind_ip,
                .scope_id = 0,
            };
            if (c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in6)) != 0)
                return error.BindFailed;
        },
    }

    if (c.listen(fd, 16) != 0) return error.ListenFailed;
    return fd;
}

/// Dials `key`. A `nonblocking` dial may return a connection whose dial is
/// still in progress (`connecting`).
fn dialConnection(alloc: std.mem.Allocator, key: RemoteKey, config: schema.TcpConfig) !*TcpConnection {
    const af: u32 = if (key.family == .v4) posix.AF.INET else posix.AF.INET6;
    const fd = try socketCreate(af, posix.SOCK.STREAM);
    errdefer socketClose(fd);

    setSockNoSigPipe(fd);
    setNoDelay(fd, config);
    requestBuffers(fd, config, "dial to", key.port);
    try setNonblocking(fd);

    const rc = switch (key.family) {
        .v4 => blk: {
            const addr = posix.sockaddr.in{
                .family = posix.AF.INET,
                .port = std.mem.nativeToBig(u16, key.port),
                .addr = @bitCast(key.addr[0..4].*),
            };
            break :blk c.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
        },
        .v6 => blk: {
            const addr = posix.sockaddr.in6{
                .family = posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, key.port),
                .flowinfo = 0,
                .addr = key.addr,
                .scope_id = 0,
            };
            break :blk c.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in6));
        },
    };
    var connecting = false;
    if (rc != 0) {
        if (comptime !poll_backend.supported) return error.ConnectFailed;
        if (!sock.connectPending(sock.lastError())) return error.ConnectFailed;
        connecting = true;
    }

    const conn = try alloc.create(TcpConnection);
    conn.* = .{
        .alloc = alloc,
        .fd = fd,
        .fd_open = std.atomic.Value(bool).init(true),
        .remote = key,
        .send_mu = .{},
        .owner = undefined,
        .connecting = connecting,
    };
    return conn;
}

// ── Tests ─────────────────────────────────────────────────────────────────────

/// A size every OS accepts; Linux reports it doubled.
fn expectBufferSize(fd: posix.socket_t, buffer: sock.Buffer, size: u32) !void {
    const got = sock.bufferSize(fd, buffer).?;
    if (got != size and got != 2 * size) {
        std.debug.print("{t} buffer: expected {d}, got {d}\n", .{ buffer, size, got });
        return error.TestUnexpectedResult;
    }
}

test "the configured buffer sizes reach the listener, a dialed connection and an accepted one" {
    const config: schema.TcpConfig = .{ .recv_buffer_size = 40960, .send_buffer_size = 24576 };
    const listener = try bindListenTcp(config, 0, .v4);
    defer socketClose(listener);
    try expectBufferSize(listener, .receive, 40960);
    try expectBufferSize(listener, .send, 24576);

    var addr: posix.sockaddr.in = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
    var key: RemoteKey = .{ .addr = std.mem.zeroes([16]u8), .port = std.mem.bigToNative(u16, addr.port), .family = .v4 };
    key.addr[0..4].* = .{ 127, 0, 0, 1 };
    const conn = try dialConnection(std.testing.allocator, key, config);
    defer {
        socketClose(conn.fd);
        std.testing.allocator.destroy(conn);
    }
    const accepted = c.accept(listener, null, null);
    try std.testing.expect(accepted >= 0);
    const accepted_fd = sock.handle(accepted);
    defer socketClose(accepted_fd);

    // Once connected, macOS sizes the buffers itself, in whole segments.
    if (comptime builtin.os.tag.isDarwin()) return;
    try expectBufferSize(conn.fd, .receive, 40960);
    try expectBufferSize(conn.fd, .send, 24576);
    try expectBufferSize(accepted_fd, .receive, 40960);
    try expectBufferSize(accepted_fd, .send, 24576);
}

fn noDelayOf(fd: posix.socket_t) !bool {
    var v: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockopt(fd, IPPROTO_TCP, TCP_NODELAY, @ptrCast(&v), &len));
    return v != 0;
}

test "no_delay sets TCP_NODELAY on a dialed connection and an accepted one, by default" {
    for ([_]bool{ true, false }) |on| {
        const config: schema.TcpConfig = .{ .no_delay = on };
        const listener = try bindListenTcp(config, 0, .v4);
        defer socketClose(listener);
        var addr: posix.sockaddr.in = undefined;
        var len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
        try std.testing.expectEqual(@as(c_int, 0), c.getsockname(listener, @ptrCast(&addr), &len));
        var key: RemoteKey = .{ .addr = std.mem.zeroes([16]u8), .port = std.mem.bigToNative(u16, addr.port), .family = .v4 };
        key.addr[0..4].* = .{ 127, 0, 0, 1 };
        const conn = try dialConnection(std.testing.allocator, key, config);
        defer {
            socketClose(conn.fd);
            std.testing.allocator.destroy(conn);
        }
        const accepted = c.accept(listener, null, null);
        try std.testing.expect(accepted >= 0);
        const accepted_fd = sock.handle(accepted);
        defer socketClose(accepted_fd);
        // As adoptAccepted sets it.
        setNoDelay(accepted_fd, config);
        try std.testing.expectEqual(on, try noDelayOf(conn.fd));
        try std.testing.expectEqual(on, try noDelayOf(accepted_fd));
    }
    try std.testing.expect((schema.TcpConfig{}).no_delay);
}

test "locatorToRemoteKey round-trip" {
    const loc = Locator.tcp4(.{ 192, 168, 1, 1 }, 9001);
    const key = locatorToRemoteKey(&loc).?;
    try std.testing.expectEqual(AddrFamily.v4, key.family);
    try std.testing.expectEqual(@as(u16, 9001), key.port);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 192, 168, 1, 1 }, key.addr[0..4]);

    const back = remoteKeyToLocator(&key);
    try std.testing.expect(back.eql(loc));
}

test "locatorToRemoteKey returns null for non-TCP locator" {
    const loc = Locator.udp4(.{ 127, 0, 0, 1 }, 7400);
    try std.testing.expectEqual(@as(?RemoteKey, null), locatorToRemoteKey(&loc));
}
