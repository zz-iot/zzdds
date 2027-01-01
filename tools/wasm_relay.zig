//! Dual-mode HTTP + WebSocket RTPS dev relay for `zzdds` WebAssembly apps.
//!
//! Serves static web assets from `--web-dir` on HTTP and upgrades `/rtps` to a
//! binary WebSocket carrying thin 7-byte datagram envelopes:
//!   - `0x01 [ip4:4][port:2 BE]`               (Relay -> Browser: assigned unicast locator)
//!   - `0x02 [ip4:4][port:2 BE][rtps_bytes...]` (Bidirectional datagram)
//!
//! Modes:
//!   - `--mode virtual-lan` (default): pure in-memory virtual LAN switch for
//!     browser-to-browser demos (assigns unique `10.0.0.N:7410`, fans out
//!     multicast, routes unicast by IP). Zero real UDP sockets needed.
//!   - `--mode lan-udp`: allocates an exclusive host RTPS `(meta_port, user_port)`
//!     UDP socket pair per browser tab plus a shared LAN multicast socket
//!     (`239.255.0.1:7400`), letting browser WASM participants interop
//!     transparently with unmodified native and MCU RTPS/UDP DDS peers.
//!
//! Security & resource limits:
//!   - Binds `127.0.0.1` by default (`--bind` to override explicitly).
//!   - Validates `Origin` against `Host` on `/rtps` WebSocket upgrades to block
//!     cross-site WebSocket hijacking.
//!   - In `--mode lan-udp`, only forwards valid RTPS payloads (`"RTPS"` header)
//!     to non-privileged UDP ports (`>= 1024`) and blocks loopback targets
//!     unless `--allow-loopback-udp` is set.
//!   - Enforces bounded RX/TX buffers and handshake timeouts; slow or stalled
//!     clients are disconnected instead of stalling the shared event loop.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;

const WIRE_ASSIGN_LOCATOR: u8 = 0x01;
const WIRE_DATAGRAM: u8 = 0x02;
const WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const SPDP_MCAST_IP: [4]u8 = .{ 239, 255, 0, 1 };
const SPDP_MCAST_PORT: u16 = 7400;
const MAX_CLIENTS: usize = 64;
const MAX_FRAME_LEN: usize = 65536;
const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const MAX_WS_RX_BYTES: usize = 256 * 1024;
const MAX_TX_BUF_BYTES: usize = 512 * 1024;
const HANDSHAKE_TIMEOUT_MS: i64 = 5_000;
const STATIC_STALL_TIMEOUT_MS: i64 = 10_000;

const MSG_NOSIGNAL: c_int = if (builtin.os.tag == .linux) 0x4000 else 0;
const IP_ADD_MEMBERSHIP: u32 = if (builtin.os.tag == .linux) 35 else 12;
const IP_MULTICAST_IF: u32 = if (builtin.os.tag == .linux) 32 else 9;

const Mode = enum {
    virtual_lan,
    lan_udp,
};

const Options = struct {
    mode: Mode = .virtual_lan,
    bind_ip: [4]u8 = .{ 127, 0, 0, 1 },
    port: u16 = 8080,
    web_dir: []const u8 = "zig-out/wasm-chat",
    lan_ip: [4]u8 = .{ 127, 0, 0, 1 },
    mcast_port: u16 = SPDP_MCAST_PORT,
    auth_token: []const u8 = "",
    allow_loopback_udp: bool = false,
    verbose: bool = false,
};

fn parseIpv4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, s, '.');
    for (&out) |*octet| {
        const part = it.next() orelse return null;
        octet.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (it.next() != null) return null;
    return out;
}

fn parseArgs(it: *std.process.Args.Iterator) Options {
    var opts: Options = .{};
    _ = it.skip();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode")) {
            if (it.next()) |m| {
                if (std.mem.eql(u8, m, "lan-udp")) {
                    opts.mode = .lan_udp;
                } else if (std.mem.eql(u8, m, "virtual-lan")) {
                    opts.mode = .virtual_lan;
                }
            }
        } else if (std.mem.eql(u8, arg, "--bind")) {
            if (it.next()) |v| {
                if (parseIpv4(v)) |ip| opts.bind_ip = ip;
            }
        } else if (std.mem.eql(u8, arg, "--port")) {
            if (it.next()) |v| opts.port = std.fmt.parseInt(u16, v, 10) catch 8080;
        } else if (std.mem.eql(u8, arg, "--web-dir")) {
            if (it.next()) |v| opts.web_dir = v;
        } else if (std.mem.eql(u8, arg, "--lan-ip")) {
            if (it.next()) |v| {
                if (parseIpv4(v)) |ip| opts.lan_ip = ip;
            }
        } else if (std.mem.eql(u8, arg, "--mcast-port")) {
            if (it.next()) |v| opts.mcast_port = std.fmt.parseInt(u16, v, 10) catch SPDP_MCAST_PORT;
        } else if (std.mem.eql(u8, arg, "--auth-token")) {
            if (it.next()) |v| opts.auth_token = v;
        } else if (std.mem.eql(u8, arg, "--allow-loopback-udp")) {
            opts.allow_loopback_udp = true;
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                \\Usage: zzdds-ws-relay [options]
                \\  --mode virtual-lan|lan-udp  Relay mode (default: virtual-lan)
                \\  --bind <a.b.c.d>            HTTP/WS bind address (default: 127.0.0.1)
                \\  --port <u16>                HTTP + WebSocket listen port (default: 8080)
                \\  --web-dir <path>            Directory of static web files (default: zig-out/wasm-chat)
                \\  --lan-ip <a.b.c.d>          Advertised host IPv4 in lan-udp mode (default: 127.0.0.1)
                \\  --mcast-port <u16>          SPDP multicast port in lan-udp mode (default: 7400)
                \\  --auth-token <token>        Require ?token=<token> or Authorization: Bearer on /rtps
                \\  --allow-loopback-udp        Allow lan-udp sends to 127.0.0.0/8 (disabled by default)
                \\  --verbose                   Log packet routing
                \\
            , .{});
            std.process.exit(0);
        }
    }
    return opts;
}

const ClientState = enum {
    http_handshake,
    http_closing,
    websocket,
};

const Client = struct {
    active: bool = false,
    fd: posix.fd_t = -1,
    udp_meta_fd: posix.fd_t = -1,
    udp_user_fd: posix.fd_t = -1,
    state: ClientState = .http_handshake,
    connected_ms: i64 = 0,
    last_tx_ms: i64 = 0,
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    port: u16 = 0,
    rx_buf: std.ArrayListUnmanaged(u8) = .empty,
    tx_buf: std.ArrayListUnmanaged(u8) = .empty,
    static_fd: posix.fd_t = -1,
    static_rem: u64 = 0,

    fn close(self: *Client, alloc: std.mem.Allocator) void {
        if (!self.active) return;
        if (self.fd >= 0) _ = c.close(self.fd);
        if (self.udp_meta_fd >= 0) _ = c.close(self.udp_meta_fd);
        if (self.udp_user_fd >= 0) _ = c.close(self.udp_user_fd);
        if (self.static_fd >= 0) _ = c.close(self.static_fd);
        self.rx_buf.deinit(alloc);
        self.tx_buf.deinit(alloc);
        self.* = .{};
    }

    fn hasPendingTx(self: *const Client) bool {
        return self.tx_buf.items.len > 0 or (self.static_fd >= 0 and self.static_rem > 0);
    }

    /// Queue bytes for nonblocking delivery; returns false if the client's TX
    /// buffer would exceed `MAX_TX_BUF_BYTES` or the socket errored.
    fn queueSend(self: *Client, alloc: std.mem.Allocator, data: []const u8) bool {
        if (data.len == 0) return true;
        var rem = data;
        if (self.tx_buf.items.len == 0) {
            const n = c.send(self.fd, rem.ptr, rem.len, MSG_NOSIGNAL);
            if (n > 0) {
                rem = rem[@intCast(n)..];
                if (rem.len == 0) return true;
            } else if (n < 0) {
                const err = posix.errno(n);
                if (err != .AGAIN and err != .INTR) return false;
            } else {
                return false;
            }
        }
        if (self.tx_buf.items.len + rem.len > MAX_TX_BUF_BYTES) return false;
        self.tx_buf.appendSlice(alloc, rem) catch return false;
        return true;
    }

    /// Flush queued TX bytes and stream any open static file in bounded 64 KiB
    /// chunks without holding the full file in RAM. Returns false on fatal error.
    fn flushTx(self: *Client, alloc: std.mem.Allocator, now_ms: i64) bool {
        while (true) {
            while (self.tx_buf.items.len > 0) {
                const n = c.send(self.fd, self.tx_buf.items.ptr, self.tx_buf.items.len, MSG_NOSIGNAL);
                if (n > 0) {
                    self.last_tx_ms = now_ms;
                    const sent: usize = @intCast(n);
                    const left = self.tx_buf.items.len - sent;
                    if (left > 0) std.mem.copyForwards(u8, self.tx_buf.items[0..left], self.tx_buf.items[sent..]);
                    self.tx_buf.items.len = left;
                } else if (n < 0) {
                    const err = posix.errno(n);
                    if (err == .AGAIN or err == .INTR) return true;
                    return false;
                } else {
                    return false;
                }
            }
            if (self.static_fd < 0 or self.static_rem == 0) {
                if (self.static_fd >= 0) {
                    _ = c.close(self.static_fd);
                    self.static_fd = -1;
                }
                return true;
            }
            var chunk: [65536]u8 = undefined;
            const want: usize = @intCast(@min(self.static_rem, chunk.len));
            const r = c.read(self.static_fd, &chunk, want);
            if (r <= 0) return false;
            const got: usize = @intCast(r);
            self.static_rem -= got;
            if (!self.queueSend(alloc, chunk[0..got])) return false;
            if (self.tx_buf.items.len > 0) return true;
            self.last_tx_ms = now_ms;
        }
    }
};

fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, 1_000_000));
}

fn setNonblocking(fd: posix.fd_t) void {
    const fl = c.fcntl(fd, c.F.GETFL);
    if (fl >= 0) {
        const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
        _ = c.fcntl(fd, c.F.SETFL, fl | nonblock);
    }
}

fn sendWsFrame(client: *Client, alloc: std.mem.Allocator, opcode: u8, payload: []const u8) bool {
    var hdr: [10]u8 = undefined;
    hdr[0] = 0x80 | (opcode & 0x0F);
    var hdr_len: usize = 2;
    if (payload.len < 126) {
        hdr[1] = @intCast(payload.len);
    } else if (payload.len <= 65535) {
        hdr[1] = 126;
        std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
        hdr_len = 4;
    } else {
        hdr[1] = 127;
        std.mem.writeInt(u64, hdr[2..10], payload.len, .big);
        hdr_len = 10;
    }
    if (!client.queueSend(alloc, hdr[0..hdr_len])) return false;
    if (payload.len > 0 and !client.queueSend(alloc, payload)) return false;
    return true;
}

fn sendAssignLocator(client: *Client, alloc: std.mem.Allocator, ip: [4]u8, port: u16) bool {
    var msg: [7]u8 = undefined;
    msg[0] = WIRE_ASSIGN_LOCATOR;
    @memcpy(msg[1..5], &ip);
    std.mem.writeInt(u16, msg[5..7], port, .big);
    return sendWsFrame(client, alloc, 0x02, &msg);
}

fn sendDatagramWs(client: *Client, alloc: std.mem.Allocator, src_ip: [4]u8, src_port: u16, payload: []const u8) bool {
    var frame_buf: [7 + MAX_FRAME_LEN]u8 = undefined;
    if (payload.len > MAX_FRAME_LEN) return true;
    frame_buf[0] = WIRE_DATAGRAM;
    @memcpy(frame_buf[1..5], &src_ip);
    std.mem.writeInt(u16, frame_buf[5..7], src_port, .big);
    @memcpy(frame_buf[7 .. 7 + payload.len], payload);
    return sendWsFrame(client, alloc, 0x02, frame_buf[0 .. 7 + payload.len]);
}

fn openTcpListener(bind_ip: [4]u8, port: u16) !posix.fd_t {
    const fd = c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    const one: c_int = 1;
    _ = c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));

    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast(bind_ip),
    };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) return error.BindFailed;
    if (c.listen(fd, 32) != 0) return error.ListenFailed;
    setNonblocking(fd);
    return fd;
}

/// Bind an exclusive per-browser UDP socket (no `SO_REUSEADDR` so two tabs
/// never share the same RTPS port pair).
fn openExclusiveUdpSocket(port: u16) !posix.fd_t {
    const fd = c.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = 0,
    };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) return error.BindFailed;
    setNonblocking(fd);
    return fd;
}

fn portInUseByClient(clients: *const [MAX_CLIENTS]Client, meta_port: u16) bool {
    for (clients) |*cl| {
        if (cl.active and cl.state == .websocket and cl.port == meta_port) return true;
    }
    return false;
}

/// Bind a standard RTPS (metatraffic, user_data) UDP port pair exclusively for one browser tab.
fn openClientUdpPair(clients: *const [MAX_CLIENTS]Client, lan_ip: [4]u8) !struct { meta_fd: posix.fd_t, user_fd: posix.fd_t, meta_port: u16 } {
    var p: u16 = 1;
    while (p < 120) : (p += 1) {
        const meta_port: u16 = 7410 + 2 * p;
        if (portInUseByClient(clients, meta_port)) continue;
        const user_port: u16 = meta_port + 1;
        const meta_fd = openExclusiveUdpSocket(meta_port) catch continue;
        const user_fd = openExclusiveUdpSocket(user_port) catch {
            _ = c.close(meta_fd);
            continue;
        };
        _ = c.setsockopt(meta_fd, posix.IPPROTO.IP, IP_MULTICAST_IF, @ptrCast(&lan_ip), @sizeOf([4]u8));
        return .{ .meta_fd = meta_fd, .user_fd = user_fd, .meta_port = meta_port };
    }
    return error.NoFreePortPair;
}

fn allocateVirtualIp(clients: *const [MAX_CLIENTS]Client, next_virt_id: *u8) ?[4]u8 {
    var attempts: usize = 0;
    while (attempts < 249) : (attempts += 1) {
        const id = next_virt_id.*;
        next_virt_id.* = if (id >= 250) 2 else id + 1;
        const candidate: [4]u8 = .{ 10, 0, 0, id };
        var in_use = false;
        for (clients) |*cl| {
            if (cl.active and cl.state == .websocket and std.mem.eql(u8, &cl.ip, &candidate)) {
                in_use = true;
                break;
            }
        }
        if (!in_use) return candidate;
    }
    return null;
}

fn openMulticastUdpSocket(mcast_port: u16, lan_ip: [4]u8) !posix.fd_t {
    const fd = c.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    const one: c_int = 1;
    _ = c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));
    if (comptime builtin.os.tag.isDarwin()) {
        _ = c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, @ptrCast(&one), @sizeOf(c_int));
    }

    var addr = posix.sockaddr.in{
        .family = posix.AF.INET,
        .port = std.mem.nativeToBig(u16, mcast_port),
        .addr = 0,
    };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) return error.BindFailed;

    const IpMreq = extern struct {
        imr_multiaddr: [4]u8,
        imr_interface: [4]u8,
    };
    const mreq = IpMreq{
        .imr_multiaddr = SPDP_MCAST_IP,
        .imr_interface = lan_ip,
    };
    _ = c.setsockopt(fd, posix.IPPROTO.IP, IP_ADD_MEMBERSHIP, @ptrCast(&mreq), @sizeOf(IpMreq));
    setNonblocking(fd);
    return fd;
}

fn contentTypeFor(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".json")) return "application/json";
    return "application/octet-stream";
}

fn serveStaticFile(io: std.Io, alloc: std.mem.Allocator, client: *Client, web_dir: []const u8, req_path: []const u8) bool {
    const clean = if (std.mem.eql(u8, req_path, "/")) "/index.html" else req_path;
    if (std.mem.indexOf(u8, clean, "..") != null or clean.len == 0 or clean[0] != '/') {
        _ = client.queueSend(alloc, "HTTP/1.1 400 Bad Request\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBad Request");
        client.state = .http_closing;
        client.last_tx_ms = nowMs(io);
        return client.hasPendingTx();
    }
    const rel = clean[1..];
    const full_path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ web_dir, rel }) catch {
        _ = client.queueSend(alloc, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        client.state = .http_closing;
        client.last_tx_ms = nowMs(io);
        return client.hasPendingTx();
    };
    defer alloc.free(full_path);

    const file = std.Io.Dir.cwd().openFile(io, full_path, .{}) catch {
        _ = client.queueSend(alloc, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
        client.state = .http_closing;
        client.last_tx_ms = nowMs(io);
        return client.hasPendingTx();
    };
    const st = file.stat(io) catch {
        file.close(io);
        _ = client.queueSend(alloc, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
        client.state = .http_closing;
        client.last_tx_ms = nowMs(io);
        return client.hasPendingTx();
    };
    if (st.kind != .file) {
        file.close(io);
        _ = client.queueSend(alloc, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
        client.state = .http_closing;
        client.last_tx_ms = nowMs(io);
        return client.hasPendingTx();
    }
    const file_fd: posix.fd_t = file.handle;
    const file_size: u64 = st.size;

    var hdr_buf: [512]u8 = undefined;
    const hdr = std.fmt.bufPrint(
        &hdr_buf,
        "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
        .{ contentTypeFor(clean), file_size },
    ) catch {
        _ = c.close(file_fd);
        return false;
    };
    if (!client.queueSend(alloc, hdr)) {
        _ = c.close(file_fd);
        return false;
    }
    const now = nowMs(io);
    client.static_fd = file_fd;
    client.static_rem = file_size;
    client.state = .http_closing;
    client.last_tx_ms = now;
    if (!client.flushTx(alloc, now)) return false;
    return client.hasPendingTx();
}

fn findHeaderValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(k, name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

/// Validate `Origin` against `Host` to prevent cross-site WebSocket hijacking.
/// In `--mode lan-udp` without `--auth-token`, `Origin` is required so local
/// unauthenticated scripts or cross-origin pages cannot reach host UDP.
fn isOriginAllowed(headers: []const u8, require_origin: bool) bool {
    const origin = findHeaderValue(headers, "Origin") orelse return !require_origin;
    const host = findHeaderValue(headers, "Host") orelse return false;
    const scheme_sep = std.mem.indexOf(u8, origin, "://") orelse return false;
    const scheme = origin[0..scheme_sep];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return false;
    const origin_host = origin[scheme_sep + 3 ..];
    return std.ascii.eqlIgnoreCase(origin_host, host);
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn percentDecode(input: []const u8, out: []u8) ?[]const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < input.len) {
        if (n >= out.len) return null;
        if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexVal(input[i + 1]) orelse return null;
            const lo = hexVal(input[i + 2]) orelse return null;
            out[n] = (hi << 4) | lo;
            n += 1;
            i += 3;
        } else {
            out[n] = input[i];
            n += 1;
            i += 1;
        }
    }
    return out[0..n];
}

fn hasValidAuthToken(headers: []const u8, raw_path: []const u8, expected: []const u8) bool {
    if (expected.len == 0) return true;
    if (findHeaderValue(headers, "Authorization")) |auth| {
        const prefix = "Bearer ";
        if (std.mem.startsWith(u8, auth, prefix) and std.mem.eql(u8, auth[prefix.len..], expected)) {
            return true;
        }
    }
    if (std.mem.indexOfScalar(u8, raw_path, '?')) |q| {
        var dec_buf: [512]u8 = undefined;
        var params = std.mem.splitScalar(u8, raw_path[q + 1 ..], '&');
        while (params.next()) |kv| {
            if (std.mem.startsWith(u8, kv, "token=")) {
                const decoded = percentDecode(kv["token=".len..], &dec_buf) orelse continue;
                if (std.mem.eql(u8, decoded, expected)) return true;
            }
        }
    }
    return false;
}

fn handleHttpRequest(
    io: std.Io,
    alloc: std.mem.Allocator,
    clients: *[MAX_CLIENTS]Client,
    idx: usize,
    opts: Options,
    next_virt_id: *u8,
) bool {
    const client = &clients[idx];
    const data = client.rx_buf.items;
    const end_idx = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return true;
    const header_block = data[0..end_idx];

    const first_crlf = std.mem.indexOf(u8, header_block, "\r\n") orelse return false;
    const req_line = header_block[0..first_crlf];
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse return false;
    const raw_path = parts.next() orelse return false;
    const req_path = if (std.mem.indexOfScalar(u8, raw_path, '?')) |q| raw_path[0..q] else raw_path;

    if (!std.mem.eql(u8, method, "GET")) {
        _ = client.queueSend(alloc, "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        client.state = .http_closing;
        client.last_tx_ms = nowMs(io);
        return client.hasPendingTx();
    }

    if (std.mem.eql(u8, req_path, "/rtps")) {
        const require_origin = opts.mode == .lan_udp and opts.auth_token.len == 0;
        if (!hasValidAuthToken(header_block, raw_path, opts.auth_token) or !isOriginAllowed(header_block, require_origin)) {
            _ = client.queueSend(alloc, "HTTP/1.1 403 Forbidden\r\nContent-Length: 9\r\nConnection: close\r\n\r\nForbidden");
            client.state = .http_closing;
            client.last_tx_ms = nowMs(io);
            return client.hasPendingTx();
        }
        const ws_key = findHeaderValue(header_block, "Sec-WebSocket-Key") orelse {
            _ = client.queueSend(alloc, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            client.state = .http_closing;
            client.last_tx_ms = nowMs(io);
            return client.hasPendingTx();
        };

        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(ws_key);
        sha.update(WS_MAGIC);
        var digest: [20]u8 = undefined;
        sha.final(&digest);

        var accept_buf: [64]u8 = undefined;
        const accept = std.base64.standard.Encoder.encode(&accept_buf, &digest);

        var resp_buf: [256]u8 = undefined;
        const resp = std.fmt.bufPrint(
            &resp_buf,
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
            .{accept},
        ) catch return false;
        if (!client.queueSend(alloc, resp)) return false;

        const consumed = end_idx + 4;
        const rem = data.len - consumed;
        if (rem > 0) std.mem.copyForwards(u8, client.rx_buf.items[0..rem], client.rx_buf.items[consumed..]);
        client.rx_buf.items.len = rem;

        switch (opts.mode) {
            .virtual_lan => {
                client.ip = allocateVirtualIp(clients, next_virt_id) orelse return false;
                client.port = 7410;
            },
            .lan_udp => {
                const pair = openClientUdpPair(clients, opts.lan_ip) catch return false;
                client.udp_meta_fd = pair.meta_fd;
                client.udp_user_fd = pair.user_fd;
                client.ip = opts.lan_ip;
                client.port = pair.meta_port;
            },
        }
        client.state = .websocket;

        if (!sendAssignLocator(client, alloc, client.ip, client.port)) return false;
        std.debug.print(
            "[relay] client connected -> locator {d}.{d}.{d}.{d}:{d}\n",
            .{ client.ip[0], client.ip[1], client.ip[2], client.ip[3], client.port },
        );
        return true;
    }

    return serveStaticFile(io, alloc, client, opts.web_dir, req_path);
}

fn isValidLanUdpTarget(dest_ip: [4]u8, dest_port: u16, payload: []const u8, opts: Options) bool {
    // Only forward RTPS datagrams (4-byte "RTPS" magic header) to non-privileged ports.
    if (payload.len < 4 or !std.mem.eql(u8, payload[0..4], "RTPS")) return false;
    if (dest_port < 1024) return false;
    if (!opts.allow_loopback_udp and dest_ip[0] == 127) return false;
    return true;
}

fn routeFromClient(
    alloc: std.mem.Allocator,
    clients: *[MAX_CLIENTS]Client,
    sender_idx: usize,
    dest_ip: [4]u8,
    dest_port: u16,
    payload: []const u8,
    opts: Options,
) void {
    const sender = &clients[sender_idx];
    if (opts.verbose) {
        std.debug.print(
            "[relay] WS {d}.{d}.{d}.{d}:{d} -> {d}.{d}.{d}.{d}:{d} ({d} B)\n",
            .{ sender.ip[0], sender.ip[1], sender.ip[2], sender.ip[3], sender.port, dest_ip[0], dest_ip[1], dest_ip[2], dest_ip[3], dest_port, payload.len },
        );
    }

    switch (opts.mode) {
        .virtual_lan => {
            const is_mcast = (dest_ip[0] & 0xF0) == 0xE0;
            for (clients, 0..) |*peer, i| {
                if (!peer.active or peer.state != .websocket) continue;
                if (is_mcast and i == sender_idx) continue;
                if (is_mcast or std.mem.eql(u8, &peer.ip, &dest_ip)) {
                    if (!sendDatagramWs(peer, alloc, sender.ip, sender.port, payload)) {
                        peer.close(alloc);
                    }
                }
            }
        },
        .lan_udp => {
            if (sender.udp_meta_fd < 0) return;
            if (!isValidLanUdpTarget(dest_ip, dest_port, payload, opts)) return;
            var dst = posix.sockaddr.in{
                .family = posix.AF.INET,
                .port = std.mem.nativeToBig(u16, dest_port),
                .addr = @bitCast(dest_ip),
            };
            _ = c.sendto(sender.udp_meta_fd, payload.ptr, payload.len, 0, @ptrCast(&dst), @sizeOf(posix.sockaddr.in));
        },
    }
}

fn processWsFrames(alloc: std.mem.Allocator, clients: *[MAX_CLIENTS]Client, idx: usize, opts: Options) bool {
    const client = &clients[idx];
    while (client.active and client.state == .websocket) {
        const buf = client.rx_buf.items;
        if (buf.len < 2) return true;

        const opcode = buf[0] & 0x0F;
        const masked = (buf[1] & 0x80) != 0;
        var payload_len: u64 = buf[1] & 0x7F;
        var off: usize = 2;

        if (payload_len == 126) {
            if (buf.len < 4) return true;
            payload_len = std.mem.readInt(u16, buf[2..4], .big);
            off = 4;
        } else if (payload_len == 127) {
            if (buf.len < 10) return true;
            payload_len = std.mem.readInt(u64, buf[2..10], .big);
            off = 10;
        }
        if (payload_len > MAX_FRAME_LEN + 7) return false;

        var mask: [4]u8 = .{ 0, 0, 0, 0 };
        if (masked) {
            if (buf.len < off + 4) return true;
            @memcpy(&mask, buf[off .. off + 4]);
            off += 4;
        }

        const total_len: usize = off + @as(usize, @intCast(payload_len));
        if (buf.len < total_len) return true;

        const payload = buf[off..total_len];
        if (masked) {
            for (payload, 0..) |*b, i| b.* ^= mask[i & 3];
        }

        switch (opcode) {
            0x02 => {
                if (payload.len >= 7 and payload[0] == WIRE_DATAGRAM) {
                    const dest_ip: [4]u8 = payload[1..5].*;
                    const dest_port = std.mem.readInt(u16, payload[5..7], .big);
                    routeFromClient(alloc, clients, idx, dest_ip, dest_port, payload[7..], opts);
                    if (!client.active) return false;
                }
            },
            0x08 => {
                _ = sendWsFrame(client, alloc, 0x08, &.{});
                return false;
            },
            0x09 => {
                if (!sendWsFrame(client, alloc, 0x0A, payload)) return false;
            },
            else => {},
        }

        const rem = client.rx_buf.items.len - total_len;
        if (rem > 0) std.mem.copyForwards(u8, client.rx_buf.items[0..rem], client.rx_buf.items[total_len..]);
        client.rx_buf.items.len = rem;
    }
    return client.active;
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    const opts = parseArgs(&args);

    if (opts.mode == .lan_udp and opts.bind_ip[0] != 127 and opts.auth_token.len == 0) {
        std.debug.print("Error: --mode lan-udp on non-loopback --bind requires --auth-token <token>\n", .{});
        std.process.exit(2);
    }

    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const listen_fd = try openTcpListener(opts.bind_ip, opts.port);
    defer _ = c.close(listen_fd);

    var mcast_fd: posix.fd_t = -1;
    if (opts.mode == .lan_udp) {
        mcast_fd = try openMulticastUdpSocket(opts.mcast_port, opts.lan_ip);
    }
    defer if (mcast_fd >= 0) {
        _ = c.close(mcast_fd);
    };

    std.debug.print(
        "zzdds-ws-relay listening on http://{d}.{d}.{d}.{d}:{d}/ (ws /rtps) mode={s} web-dir={s}\n",
        .{ opts.bind_ip[0], opts.bind_ip[1], opts.bind_ip[2], opts.bind_ip[3], opts.port, @tagName(opts.mode), opts.web_dir },
    );

    var clients: [MAX_CLIENTS]Client = @splat(.{});
    defer for (&clients) |*cl| cl.close(alloc);

    var next_virt_id: u8 = 2;
    var pollfds: [2 + MAX_CLIENTS * 3]posix.pollfd = undefined;
    var poll_map: [2 + MAX_CLIENTS * 3]struct { kind: enum { listen, mcast, ws, udp_meta, udp_user }, idx: usize } = undefined;
    var tmp_buf: [65536]u8 = undefined;

    while (true) {
        const now = nowMs(io);
        for (&clients) |*cl| {
            if (!cl.active) continue;
            if (cl.state == .http_handshake and now - cl.connected_ms > HANDSHAKE_TIMEOUT_MS) {
                cl.close(alloc);
            } else if (cl.state == .http_closing and now - cl.last_tx_ms > STATIC_STALL_TIMEOUT_MS) {
                cl.close(alloc);
            }
        }

        var nfds: usize = 0;
        pollfds[nfds] = .{ .fd = listen_fd, .events = posix.POLL.IN, .revents = 0 };
        poll_map[nfds] = .{ .kind = .listen, .idx = 0 };
        nfds += 1;

        if (mcast_fd >= 0) {
            pollfds[nfds] = .{ .fd = mcast_fd, .events = posix.POLL.IN, .revents = 0 };
            poll_map[nfds] = .{ .kind = .mcast, .idx = 0 };
            nfds += 1;
        }

        for (&clients, 0..) |*cl, i| {
            if (!cl.active) continue;
            var ev: i16 = if (cl.state == .http_closing) 0 else posix.POLL.IN;
            if (cl.hasPendingTx()) ev |= posix.POLL.OUT;
            pollfds[nfds] = .{ .fd = cl.fd, .events = ev, .revents = 0 };
            poll_map[nfds] = .{ .kind = .ws, .idx = i };
            nfds += 1;
            if (cl.udp_meta_fd >= 0) {
                pollfds[nfds] = .{ .fd = cl.udp_meta_fd, .events = posix.POLL.IN, .revents = 0 };
                poll_map[nfds] = .{ .kind = .udp_meta, .idx = i };
                nfds += 1;
            }
            if (cl.udp_user_fd >= 0) {
                pollfds[nfds] = .{ .fd = cl.udp_user_fd, .events = posix.POLL.IN, .revents = 0 };
                poll_map[nfds] = .{ .kind = .udp_user, .idx = i };
                nfds += 1;
            }
        }

        const rc = c.poll(&pollfds, @intCast(nfds), 100);
        if (rc <= 0) continue;

        for (0..nfds) |pi| {
            const revents = pollfds[pi].revents;
            if (revents == 0) continue;
            const entry = poll_map[pi];

            switch (entry.kind) {
                .listen => {
                    while (true) {
                        var peer_addr: posix.sockaddr.in = undefined;
                        var peer_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
                        const cfd = c.accept(listen_fd, @ptrCast(&peer_addr), &peer_len);
                        if (cfd < 0) break;
                        setNonblocking(cfd);
                        var placed = false;
                        for (&clients) |*cl| {
                            if (!cl.active) {
                                cl.* = .{ .active = true, .fd = cfd, .connected_ms = nowMs(io) };
                                placed = true;
                                break;
                            }
                        }
                        if (!placed) _ = c.close(cfd);
                    }
                },
                .mcast => {
                    while (true) {
                        var src_addr: posix.sockaddr.in = undefined;
                        var src_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
                        const n = c.recvfrom(mcast_fd, &tmp_buf, tmp_buf.len, 0, @ptrCast(&src_addr), &src_len);
                        if (n <= 0) break;
                        const src_ip: [4]u8 = @bitCast(src_addr.addr);
                        const src_port = std.mem.bigToNative(u16, src_addr.port);
                        const payload = tmp_buf[0..@intCast(n)];
                        for (&clients) |*cl| {
                            if (!cl.active or cl.state != .websocket) continue;
                            if (std.mem.eql(u8, &cl.ip, &src_ip) and cl.port == src_port) continue;
                            if (!sendDatagramWs(cl, alloc, src_ip, src_port, payload)) {
                                cl.close(alloc);
                            }
                        }
                    }
                },
                .udp_meta, .udp_user => {
                    const cl = &clients[entry.idx];
                    const ufd = if (entry.kind == .udp_meta) cl.udp_meta_fd else cl.udp_user_fd;
                    if (!cl.active or ufd < 0) continue;
                    while (true) {
                        var src_addr: posix.sockaddr.in = undefined;
                        var src_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
                        const n = c.recvfrom(ufd, &tmp_buf, tmp_buf.len, 0, @ptrCast(&src_addr), &src_len);
                        if (n <= 0) break;
                        const src_ip: [4]u8 = @bitCast(src_addr.addr);
                        const src_port = std.mem.bigToNative(u16, src_addr.port);
                        if (!sendDatagramWs(cl, alloc, src_ip, src_port, tmp_buf[0..@intCast(n)])) {
                            cl.close(alloc);
                            break;
                        }
                    }
                },
                .ws => {
                    const cl = &clients[entry.idx];
                    if (!cl.active) continue;
                    var alive = true;

                    if ((revents & posix.POLL.OUT) != 0) {
                        if (!cl.flushTx(alloc, nowMs(io))) alive = false;
                        if (alive and cl.state == .http_closing and !cl.hasPendingTx()) {
                            alive = false;
                        }
                    }

                    if (alive and cl.state != .http_closing and (revents & posix.POLL.IN) != 0) {
                        const rx_cap: usize = if (cl.state == .http_handshake) MAX_HTTP_HEADER_BYTES else MAX_WS_RX_BYTES;
                        while (true) {
                            const n = c.recv(cl.fd, &tmp_buf, tmp_buf.len, 0);
                            if (n > 0) {
                                const chunk = tmp_buf[0..@intCast(n)];
                                if (cl.rx_buf.items.len + chunk.len > rx_cap) {
                                    alive = false;
                                    break;
                                }
                                cl.rx_buf.appendSlice(alloc, chunk) catch {
                                    alive = false;
                                    break;
                                };
                            } else if (n == 0) {
                                alive = false;
                                break;
                            } else {
                                const err = posix.errno(n);
                                if (err == .AGAIN or err == .INTR) break;
                                alive = false;
                                break;
                            }
                        }
                        if (alive and cl.state == .http_handshake) {
                            alive = handleHttpRequest(io, alloc, &clients, entry.idx, opts, &next_virt_id);
                        }
                        if (alive and cl.state == .websocket) {
                            alive = processWsFrames(alloc, &clients, entry.idx, opts);
                        }
                    }

                    if ((revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0 and !cl.hasPendingTx()) {
                        alive = false;
                    }

                    if (!alive) {
                        if (cl.state == .websocket) {
                            std.debug.print(
                                "[relay] client disconnected ({d}.{d}.{d}.{d}:{d})\n",
                                .{ cl.ip[0], cl.ip[1], cl.ip[2], cl.ip[3], cl.port },
                            );
                        }
                        cl.close(alloc);
                    }
                },
            }
        }
    }
}
