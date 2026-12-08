//! Transport plugin interface.
//!
//! A Transport carries opaque byte buffers to and from Locators. It has zero
//! knowledge of RTPS message framing — that is the responsibility of the RTPS
//! protocol layer above it.
//!
//! Multiple Transport instances may be active simultaneously in a single
//! DomainParticipant. The RTPS layer selects the appropriate transport for a
//! given locator based on `can_reach`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const ProgressBackend = @import("../runtime/backend.zig").ProgressBackend;
const Runtime = @import("../runtime/core.zig").Runtime;

// ── LocatorKind ───────────────────────────────────────────────────────────────

/// RTPS locator kinds (RTPS 2.5 §9.3.2.4). Stored as i32 in the wire format
/// (LocatorWire) and in IfAddr.kind.
///
/// Beyond the spec's own, zzdds's kinds are vendor-specific: the spec reserves
/// 0x00000003 - 0x01ffffff for vendors, and every vendor picks its own there
/// (Connext's shared memory is 0x01000000, Fast DDS's 0x10). So they mean
/// zzdds's transports only on locators a zzdds participant announced; see
/// `LocatorWire.toLocatorFrom`. No OMG specification defines RTPS over TCP, so
/// TCP is zzdds's own too.
pub const LocatorKind = struct {
    pub const invalid: i32 = -1;
    pub const reserved: i32 = 0;
    pub const udp_v4: i32 = 1;
    pub const udp_v6: i32 = 2;
    /// A participant's shared-memory inbox (transport/shmem/transport.zig).
    pub const shmem: i32 = vendor | 1;
    /// TCP over IPv4 (transport/tcp.zig).
    pub const tcp_v4: i32 = vendor | 2;
    /// TCP over IPv6.
    pub const tcp_v6: i32 = vendor | 3;

    /// zzdds's vendor ID, 0x011B, in the upper half of each of its kinds,
    /// which keeps them clear of other vendors' and inside the vendor range.
    const vendor: i32 = 0x011B_0000;

    /// Whether `kind` is one of zzdds's vendor-specific kinds.
    pub fn isZzdds(kind: i32) bool {
        return kind == shmem or kind == tcp_v4 or kind == tcp_v6;
    }
};

// ── LocatorTier ───────────────────────────────────────────────────────────────

/// Reachability preference tier for locator selection ranking, best first.
/// See `Locator.tier()` and `transport/locator_selector.zig`.
pub const LocatorTier = enum(u2) {
    loopback = 0,
    link_local = 1,
    private = 2,
    public = 3,
};

// ── LocatorWire ───────────────────────────────────────────────────────────────

/// RTPS on-wire Locator_t (§9.3.2 Table 9.19, CDR layout).
/// Used ONLY at the RTPS message framing boundary (parser/builder).
/// All other Zenzen DDS code uses the richer `Locator` union.
///
/// kind=udp_v4:   address[12..16] = IPv4 address, bytes 0-11 zero.
/// kind=udp_v6:   address = full 128-bit IPv6 address.
/// kind=shmem:    address[0..8] = host token (little-endian u64),
///                address[8..12] = participant key (little-endian u32),
///                address[12..16] zero; port = inbox layout version.
pub const LocatorWire = extern struct {
    kind: i32,
    port: u32,
    address: [16]u8,

    pub const invalid: LocatorWire = .{
        .kind = LocatorKind.invalid,
        .port = 0,
        .address = std.mem.zeroes([16]u8),
    };

    /// A locator a participant announced: one of zzdds's vendor-specific
    /// kinds is its transport only from a zzdds participant (`zzdds`), and
    /// from another vendor stays `.custom`, that vendor's own.
    pub fn toLocatorFrom(self: LocatorWire, zzdds: bool) Locator {
        if (!zzdds and LocatorKind.isZzdds(self.kind)) return .{ .custom = .{
            .kind = self.kind,
            .port = self.port,
            .address = self.address,
        } };
        return self.toLocator();
    }

    /// Convert the wire representation to a rich Locator union, reading
    /// zzdds's vendor-specific kinds as its own: for a locator zzdds itself
    /// wrote. One another participant announced goes through
    /// `toLocatorFrom`.
    pub fn toLocator(self: LocatorWire) Locator {
        return switch (self.kind) {
            LocatorKind.invalid => .invalid,
            LocatorKind.udp_v4 => .{ .udp_v4 = .{
                .addr = self.address[12..16].*,
                .port = @as(u16, @truncate(self.port)),
            } },
            LocatorKind.udp_v6 => .{ .udp_v6 = .{
                .addr = self.address,
                .port = @as(u16, @truncate(self.port)),
            } },
            LocatorKind.shmem => .{ .shmem = .{
                .host = std.mem.readInt(u64, self.address[0..8], .little),
                .key = std.mem.readInt(u32, self.address[8..12], .little),
                .version = self.port,
            } },
            LocatorKind.tcp_v4 => .{ .tcp_v4 = .{
                .addr = self.address[12..16].*,
                .port = @as(u16, @truncate(self.port)),
            } },
            LocatorKind.tcp_v6 => .{ .tcp_v6 = .{
                .addr = self.address,
                .port = @as(u16, @truncate(self.port)),
            } },
            else => .{ .custom = .{
                .kind = self.kind,
                .port = self.port,
                .address = self.address,
            } },
        };
    }
};

// ── Locator ───────────────────────────────────────────────────────────────────

/// Rich internal representation of a Zenzen DDS transport endpoint.
/// The active tag identifies the transport type; the payload holds type-specific
/// addressing information.
///
/// Convert to/from `LocatorWire` only at the RTPS message framing boundary via
/// `toRtpsWire()` and `LocatorWire.toLocator()`.
pub const Locator = union(enum) {
    invalid,
    udp_v4: Udp4,
    udp_v6: Udp6,
    shmem: Shmem,
    tcp_v4: Tcp4,
    tcp_v6: Tcp6,
    custom: Custom,

    pub const Udp4 = struct { addr: [4]u8, port: u16 };
    pub const Udp6 = struct { addr: [16]u8, port: u16 };
    /// A participant's shared-memory inbox
    /// (docs/design/shmem-inbox-transport.md#locator).
    pub const Shmem = struct {
        /// The host token: equal exactly when two participants share the
        /// per-user directory.
        host: u64,
        /// The participant key, which names the inbox: unique among the
        /// participants that share the directory.
        key: u32,
        /// The inbox's layout version.
        version: u32,
    };
    pub const Tcp4 = struct { addr: [4]u8, port: u16 };
    pub const Tcp6 = struct { addr: [16]u8, port: u16 };
    pub const Custom = struct { kind: i32, port: u32, address: [16]u8 };

    /// Construct a UDP/IPv4 locator.
    pub fn udp4(addr: [4]u8, port: u16) Locator {
        return .{ .udp_v4 = .{ .addr = addr, .port = port } };
    }

    /// Construct a UDP/IPv6 locator.
    pub fn udp6(addr: [16]u8, port: u16) Locator {
        return .{ .udp_v6 = .{ .addr = addr, .port = port } };
    }

    /// Construct a TCP/IPv4 locator.
    pub fn tcp4(addr: [4]u8, port: u16) Locator {
        return .{ .tcp_v4 = .{ .addr = addr, .port = port } };
    }

    /// Construct a TCP/IPv6 locator.
    pub fn tcp6(addr: [16]u8, port: u16) Locator {
        return .{ .tcp_v6 = .{ .addr = addr, .port = port } };
    }

    /// True if this locator represents a multicast group address.
    pub fn isMulticast(self: Locator) bool {
        return switch (self) {
            .udp_v4 => |u| (u.addr[0] & 0xF0) == 0xE0,
            .udp_v6 => |u| u.addr[0] == 0xFF,
            else => false,
        };
    }

    /// Reachability preference tier for locator selection ranking (best/lowest
    /// ordinal first). Only meaningful for locators that already passed
    /// Transport.canReach() upstream (see discovery/interface.zig's
    /// filterReachableLocators) — this does NOT re-check address-family
    /// enablement, only address scope/reachability-likelihood.
    pub fn tier(self: Locator) LocatorTier {
        return switch (self) {
            .invalid => .public,
            .udp_v4 => |u| tierV4(u.addr),
            .udp_v6 => |u| tierV6(u.addr),
            .tcp_v4 => |t| tierV4(t.addr),
            .tcp_v6 => |t| tierV6(t.addr),
            // Shared memory is inherently same-host: best possible tier.
            .shmem => .loopback,
            .custom => .public,
        };
    }

    fn tierV4(addr: [4]u8) LocatorTier {
        if (addr[0] == 127) return .loopback; // 127.0.0.0/8
        if (addr[0] == 169 and addr[1] == 254) return .link_local; // 169.254.0.0/16
        if (addr[0] == 10) return .private; // 10.0.0.0/8
        if (addr[0] == 172 and addr[1] >= 16 and addr[1] <= 31) return .private; // 172.16.0.0/12
        if (addr[0] == 192 and addr[1] == 168) return .private; // 192.168.0.0/16
        return .public;
    }

    fn tierV6(addr: [16]u8) LocatorTier {
        const is_loopback = blk: {
            for (addr[0..15]) |b| {
                if (b != 0) break :blk false;
            }
            break :blk addr[15] == 1;
        };
        if (is_loopback) return .loopback; // ::1
        if (addr[0] == 0xFE and (addr[1] & 0xC0) == 0x80) return .link_local; // fe80::/10
        if ((addr[0] & 0xFE) == 0xFC) return .private; // fc00::/7 (ULA)
        return .public;
    }

    /// Structural equality (tag + all payload fields).
    pub fn eql(a: Locator, b: Locator) bool {
        return std.meta.eql(a, b);
    }

    /// Return the RTPS wire locator kind represented by this locator.
    pub fn wireKind(self: Locator) i32 {
        return switch (self) {
            .invalid => LocatorKind.invalid,
            .udp_v4 => LocatorKind.udp_v4,
            .udp_v6 => LocatorKind.udp_v6,
            .shmem => LocatorKind.shmem,
            .tcp_v4 => LocatorKind.tcp_v4,
            .tcp_v6 => LocatorKind.tcp_v6,
            .custom => |c| c.kind,
        };
    }

    /// Opaque custom locators are preserved only when an active transport
    /// explicitly claims them. Otherwise they are assumed to be foreign
    /// vendor-specific locators and are ignored.
    pub fn isOpaqueCustom(self: Locator) bool {
        return switch (self) {
            .custom => true,
            else => false,
        };
    }

    pub fn isInvalidOrReserved(self: Locator) bool {
        return switch (self) {
            .invalid => true,
            .custom => |c| c.kind == LocatorKind.reserved,
            else => false,
        };
    }

    /// Encode to the RTPS wire format. Call only at the RTPS message boundary.
    pub fn toRtpsWire(self: Locator) LocatorWire {
        return switch (self) {
            .invalid => LocatorWire.invalid,
            .udp_v4 => |u| blk: {
                var w = LocatorWire{
                    .kind = LocatorKind.udp_v4,
                    .port = @as(u32, u.port),
                    .address = std.mem.zeroes([16]u8),
                };
                w.address[12] = u.addr[0];
                w.address[13] = u.addr[1];
                w.address[14] = u.addr[2];
                w.address[15] = u.addr[3];
                break :blk w;
            },
            .udp_v6 => |u| .{
                .kind = LocatorKind.udp_v6,
                .port = @as(u32, u.port),
                .address = u.addr,
            },
            .shmem => |s| blk: {
                var w = LocatorWire{
                    .kind = LocatorKind.shmem,
                    .port = s.version,
                    .address = std.mem.zeroes([16]u8),
                };
                std.mem.writeInt(u64, w.address[0..8], s.host, .little);
                std.mem.writeInt(u32, w.address[8..12], s.key, .little);
                break :blk w;
            },
            .tcp_v4 => |t| blk: {
                var w = LocatorWire{
                    .kind = LocatorKind.tcp_v4,
                    .port = @as(u32, t.port),
                    .address = std.mem.zeroes([16]u8),
                };
                w.address[12] = t.addr[0];
                w.address[13] = t.addr[1];
                w.address[14] = t.addr[2];
                w.address[15] = t.addr[3];
                break :blk w;
            },
            .tcp_v6 => |t| .{
                .kind = LocatorKind.tcp_v6,
                .port = @as(u32, t.port),
                .address = t.addr,
            },
            .custom => |c| .{
                .kind = c.kind,
                .port = c.port,
                .address = c.address,
            },
        };
    }
};

// ── Capabilities ─────────────────────────────────────────────────────────────

/// Transport capability flags. Stored as a value field in Transport.Vtable
/// (not a function pointer) so callers can read it without going through vtable dispatch.
pub const Capabilities = packed struct {
    unicast: bool = false,
    multicast: bool = false,
    _pad: u30 = 0,
};

// ── Interface enumeration ─────────────────────────────────────────────────────

/// One IP address active on a network interface.
/// Returned by InterfaceMonitor; used by the UDP transport to manage sockets.
pub const IfAddr = struct {
    /// Interface name, null-terminated (e.g. "eth0\x00...").
    name: [16]u8,
    /// Address family: LocatorKind.udp_v4 or LocatorKind.udp_v6.
    kind: i32,
    /// For IPv4: bytes 12-15 hold the address, 0-11 are zero (Locator layout).
    /// For IPv6: all 16 bytes are the address.
    ip: [16]u8,
    /// Platform IFF_* flags (IFF_UP, IFF_MULTICAST, etc.).  0 if unknown.
    flags: u32,

    pub fn isUp(self: *const IfAddr) bool {
        return self.flags & 0x1 != 0;
    }
    pub fn isMulticast(self: *const IfAddr) bool {
        return self.flags & 0x1000 != 0;
    }

    pub fn ipv4(self: *const IfAddr) [4]u8 {
        return self.ip[12..16].*;
    }
};

// ── Interface monitor ─────────────────────────────────────────────────────────

/// Callback invoked by an InterfaceMonitor when the set of active interfaces changes.
/// The implementation should re-enumerate interfaces via the monitor and update sockets.
pub const IfChangeCallback = struct {
    ctx: *anyopaque,
    on_change: *const fn (ctx: *anyopaque) void,
};

/// Plugin interface for detecting network interface changes.
/// The default implementation polls with a configurable interval.
/// Platform-specific implementations (Linux netlink, macOS PF_ROUTE, Windows) are
/// compiled in and selected based on build options.
pub const InterfaceMonitor = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// Begin monitoring. `cb.on_change` is called whenever the interface set
        /// may have changed. The callback is called from the monitor's own thread;
        /// the caller must re-enumerate via `enumerate` to get the new list.
        start: *const fn (ctx: *anyopaque, cb: IfChangeCallback) anyerror!void,
        /// Stop monitoring. Blocks until the monitor thread has exited.
        stop: *const fn (ctx: *anyopaque) void,
        /// Enumerate current active interfaces into `out`. Caller provides allocator.
        /// Clears `out` before writing. Items are valid until the next call.
        enumerate: *const fn (ctx: *anyopaque, out: *std.ArrayListUnmanaged(IfAddr), alloc: std.mem.Allocator) anyerror!void,
        /// Release resources.
        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub fn start(self: InterfaceMonitor, cb: IfChangeCallback) anyerror!void {
        return self.vtable.start(self.ctx, cb);
    }
    pub fn stop(self: InterfaceMonitor) void {
        self.vtable.stop(self.ctx);
    }
    pub fn enumerate(self: InterfaceMonitor, out: *std.ArrayListUnmanaged(IfAddr), alloc: std.mem.Allocator) anyerror!void {
        return self.vtable.enumerate(self.ctx, out, alloc);
    }
    pub fn deinit(self: InterfaceMonitor) void {
        self.vtable.deinit(self.ctx);
    }
};

// ── Channel ───────────────────────────────────────────────────────────────────

/// A handle to the specific local socket/connection a message arrived on, or
/// was previously observed on. Meaningless outside the Transport instance
/// that produced it — never compared across transports, never put on the
/// wire, never persisted past that Transport's close().
///
/// See docs/design/transport-channel.md §4.1 for the full design.
pub const Channel = struct {
    /// Opaque, transport-private identity: one more than the index of the
    /// slot in the transport's channel table (channel_table.zig) holding
    /// the TCP connection (accepted or dialed — both are valid targets for
    /// a reply) or UDP socket this arrived on.
    token: u64,
    /// The slot's generation, which moves on when the slot is freed.
    /// Distinct from Transport.connectionGeneration(), which is keyed by
    /// Locator ("has this peer's connection been re-established") — this is
    /// keyed by Channel identity ("is this specific handle still the same
    /// underlying connection/socket, or has the slot been torn down and
    /// possibly reused").
    generation: u32,

    pub const none: Channel = .{ .token = 0, .generation = 0 };
    pub fn isNone(self: Channel) bool {
        return self.token == 0;
    }
};

// ── Output ────────────────────────────────────────────────────────────────────

/// One piece of a gather list. Matches POSIX `struct iovec` on hosted targets
/// so a list goes to `sendmsg` as is, and uses a portable layout on
/// freestanding targets (docs/design/platform-abstraction.md#posix-free-core-types).
pub const IoVec = if (builtin.os.tag == .freestanding) extern struct {
    base: [*]const u8,
    len: usize,
} else std.posix.iovec_const;

/// What a send submission did with its bytes
/// (docs/design/concurrency/transport-adapters.md#output-submission). A
/// rejected submission is an error return instead. A submission lends its
/// bytes for the call only: an adapter that needs them afterwards copies
/// them, so accepted-pending, which needs a lease on the caller's bytes, is
/// not offered until an adapter keeps them.
pub const SendOutcome = enum {
    /// The adapter has finished with the bytes. Not proof of receipt.
    completed,
    /// Nothing was sent: the socket's send buffer is full and the transport
    /// does not block. The caller keeps its data and may wait with
    /// `Transport.notifyWritable` to send it again; otherwise RTPS treats
    /// the message as lost, and a reliable writer repairs it as for any lost
    /// datagram.
    would_block,
    /// The adapter has finished with the bytes, and knows the message was
    /// lost at its receiver, as a datagram a full socket buffer drops: a
    /// full shared-memory lane, or a peer that has hung up. Every caller
    /// treats it as `completed`, except a send of a payload reference, which
    /// takes back what lending the payload took
    /// (docs/design/shmem-payload-segments.md, Sending a reference).
    dropped,
};

/// A producer waiting for a transport's sends to stop blocking
/// (docs/design/concurrency/transport-adapters.md#output-submission).
pub const WritableWaiter = struct {
    /// Runs once per `Transport.notifyWritable`, on whatever thread finds the
    /// output ready, possibly inside `notifyWritable` itself. Must not block
    /// or call into the transport; it hands the event to the producer's own
    /// context.
    on_writable: *const fn (waiter: *WritableWaiter) void,
    // The transport's, under its lock.
    next: ?*WritableWaiter = null,
    queued: bool = false,
    /// What the transport's count of drained outputs was when it last ran
    /// this waiter, for a transport whose outputs drain separately.
    drains_seen: u64 = 0,
};

// ── Transport callbacks ───────────────────────────────────────────────────────

/// Callback invoked by the transport on each received datagram.
pub const ReceiveHandler = struct {
    ctx: *anyopaque,
    /// Called from the transport's receive thread. Must not block.
    /// `channel` is Channel.none for a transport with no channel concept
    /// (memory, mock, lossy) or for any receive path that doesn't populate
    /// one.
    on_receive: *const fn (ctx: *anyopaque, data: []const u8, src: Locator, channel: Channel) void,
    /// Called from the transport's receive/monitor thread — same "must not
    /// block" contract as on_receive — when a channel on this handler's
    /// port/connection closes. Optional: leave null to ignore. Never called
    /// with Channel.none.
    ///
    /// Fan-out matches on_receive's: every handler currently registered on
    /// the same port (UDP) or connection (TCP) is notified, not only
    /// handlers that specifically observed this channel via on_receive — a
    /// handler that registers after a channel's last on_receive but before
    /// that channel closes will still be notified of a channel it was never
    /// handed. Callers that need precise per-channel recipient tracking
    /// must do it themselves (e.g. record token+generation from on_receive
    /// and ignore an on_channel_closed for one never seen). See
    /// docs/design/transport-channel.md §5.
    on_channel_closed: ?*const fn (ctx: *anyopaque, channel: Channel) void = null,
    /// Optional, for a stream transport on the shared runtime: as
    /// `on_receive`, but returns false, keeping nothing, when the handler
    /// has no room for `data` now. The transport then holds it, stops
    /// reading, and offers it again once `notify_room`'s waiter runs, so
    /// framing survives a full ingress
    /// (docs/design/concurrency/runtime.md#ingress). Data that could never
    /// fit is dropped and reported taken.
    try_receive: ?*const fn (ctx: *anyopaque, data: []const u8, src: Locator, channel: Channel) bool = null,
    /// With `try_receive`: runs `waiter` once there is room for `data`,
    /// which it refused, at once if there is already. A queued waiter is not
    /// queued again.
    notify_room: ?*const fn (ctx: *anyopaque, waiter: *RoomWaiter, data: []const u8, src: Locator) void = null,
    /// With `try_receive`: dequeues `waiter`. Once it returns, the waiter
    /// is not running and does not run.
    cancel_room: ?*const fn (ctx: *anyopaque, waiter: *RoomWaiter) void = null,
};

/// A transport connection waiting for its receive handler to have room
/// (`ReceiveHandler.notify_room`).
pub const RoomWaiter = struct {
    /// Runs once per `notify_room`, under the handler's lock, on whatever
    /// thread makes room. Must not block or call into the handler; it
    /// hands the event to the transport.
    on_room: *const fn (waiter: *RoomWaiter) void,
    // The handler's, set by `notify_room`: the data it waits room for.
    len: usize = 0,
    key: u64 = 0,
    // The handler's, under its lock.
    next: ?*RoomWaiter = null,
    queued: bool = false,
};

/// Callback invoked when the transport's set of reachable unicast locators changes
/// (e.g. an interface appeared or disappeared). The RTPS layer uses this to
/// trigger a fresh SPDP participant announcement.
pub const LocatorChangeHandler = struct {
    ctx: *anyopaque,
    on_change: *const fn (ctx: *anyopaque) void,
};

/// Maximum number of receive handlers supported by transports that snapshot
/// handlers into fixed stack storage before dispatch.
pub const MAX_RECEIVE_HANDLERS: usize = 64;

// ── Transport vtable ──────────────────────────────────────────────────────────

/// The Transport plugin vtable.
pub const Transport = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,

    pub const Vtable = struct {
        /// Static capability flags for this transport implementation.
        /// Read directly; does not go through a function call.
        capabilities: Capabilities,

        /// For a transport with sockets: from now on its sockets are sources
        /// of `backend`, which services them. Called for each participant
        /// before it listens. Fails while sockets are open on another
        /// backend, or if `backend` waits on no sources; with none open,
        /// `backend` replaces an earlier one, whose runtime may have retired. A failure fails the participant's creation. A transport
        /// with sockets must implement it and start no thread of its own:
        /// nothing else services them. A wrapper (lossy) forwards it. Null:
        /// the transport has no sockets (memory, mock)
        /// (docs/design/concurrency/transport-adapters.md#progress-backend).
        attach_backend: ?*const fn (ctx: *anyopaque, backend: ProgressBackend) anyerror!void = null,

        /// For a transport with timed work of its own, on the shared
        /// runtime: called after `attach_backend`, for each participant
        /// before it listens, with that participant's runtime, whose timers
        /// run the work from then on in place of a thread. Null: the
        /// transport has none
        /// (docs/design/concurrency/runtime.md#thread-mapping).
        attach_runtime: ?*const fn (ctx: *anyopaque, rt: *Runtime) void = null,

        /// Returns true if this transport can send to / receive from the given locator.
        can_reach: *const fn (ctx: *anyopaque, locator: *const Locator) bool,

        /// Send `data` to `locator`. Blocks briefly at most; on the shared
        /// runtime it does not block, and fails with error.WouldBlock when
        /// `send_gather` would return `would_block`.
        send: *const fn (ctx: *anyopaque, locator: *const Locator, data: []const u8) anyerror!void,

        /// Send the concatenation of `iovecs` to `locator` as one message,
        /// without flattening it first. On the shared runtime it never
        /// blocks: a full send buffer is `would_block`. Null: `sendGather`
        /// flattens the list and calls `send`.
        send_gather: ?*const fn (ctx: *anyopaque, locator: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome = null,

        /// Runs `waiter.on_writable` once a send that returned `would_block`
        /// could go ahead: when a socket that blocked can take output, or at
        /// once if none is blocked now. Queuing a queued waiter does
        /// nothing. Null: the transport cannot tell, and the caller treats
        /// a send that would block as lost.
        notify_writable: ?*const fn (ctx: *anyopaque, waiter: *WritableWaiter) void = null,

        /// Dequeues `waiter`, returning once its `on_writable` is not running.
        /// Required with `notify_writable`.
        cancel_writable: ?*const fn (ctx: *anyopaque, waiter: *WritableWaiter) void = null,

        /// Send `data` on the specific local socket/connection identified by
        /// `channel`, to `locator`, bypassing normal locator->connection
        /// resolution (LocatorSelector, dial-or-reuse, source-socket
        /// selection).
        ///   TCP: `channel` must identify the connection; `locator` is not
        ///   consulted to choose a route — a TCP channel already has
        ///   exactly one peer.
        ///   UDP: `channel` pins the local socket (and therefore the
        ///   reply's source address/interface); `locator` is the actual
        ///   destination, since one UDP socket serves many peers.
        /// Returns error.ChannelClosed if the channel is stale. Null (the
        /// default) means this transport has no channel concept (memory,
        /// mock, lossy).
        send_on_channel: ?*const fn (ctx: *anyopaque, channel: Channel, locator: *const Locator, data: []const u8) anyerror!void = null,

        /// A channel for sending to `remote` before anything has arrived,
        /// so that replies come back where this transport receives.
        ///   UDP: the unicast socket listening on `local`'s port that the
        ///   OS would use to reach `remote` (bound to the interface that
        ///   routes there, or a wildcard socket). It stays the transport's.
        ///   TCP: a newly dialed connection to `remote`, never shared with
        ///   ordinary sends; `local` is not consulted. Its replies reach
        ///   the handlers listening on the transport, and the caller closes
        ///   it with `close_channel`.
        /// Null: this transport cannot (error.ChannelUnsupported).
        open_channel: ?*const fn (ctx: *anyopaque, local: *const Locator, remote: *const Locator) anyerror!Channel = null,

        /// Closes a channel from `open_channel` that the caller owns (a
        /// dedicated TCP connection). Stale channels are ignored. Null: the
        /// transport's opened channels need no closing.
        close_channel: ?*const fn (ctx: *anyopaque, channel: Channel) void = null,

        /// Bind a receive callback to the port given by `locator`.
        /// Creates one socket per active interface address. The same handler is
        /// reused if interfaces change. Calling with the same port twice is an error.
        /// For UDP the address component of the locator is ignored (binds to all ifaces).
        listen: *const fn (ctx: *anyopaque, locator: *const Locator, handler: ReceiveHandler) anyerror!void,

        /// Join a multicast group. `group` is a multicast Locator (address + port).
        /// Must call `listen(port)` first. Joins on all active interfaces.
        /// When new interfaces appear the group is joined there automatically.
        join_multicast: *const fn (ctx: *anyopaque, group: *const Locator) anyerror!void,

        /// Leave a previously joined multicast group.
        leave_multicast: *const fn (ctx: *anyopaque, group: *const Locator) void,

        /// Stop receiving on the port of `locator` for `handler`. Blocks until no
        /// in-flight callbacks remain. If multiple handlers are registered on the
        /// same port, only this handler is removed; sockets stay until the last
        /// handler deregisters. Also leaves multicast groups when the last handler
        /// for a port deregisters.
        unlisten: *const fn (ctx: *anyopaque, locator: *const Locator, handler: ReceiveHandler) void,

        /// Write the current set of unicast locators into `out`.
        /// Caller provides the allocator and ArrayList (which is cleared first).
        unicast_locators: *const fn (ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void,

        /// Register a callback for locator list changes. Pass null to deregister.
        set_locator_change_handler: *const fn (ctx: *anyopaque, handler: ?LocatorChangeHandler) void,

        /// Release all resources. Must not be called while any listen is active.
        close: *const fn (ctx: *anyopaque) void,

        /// Returns a value that changes whenever connectivity to `locator` is
        /// freshly (re-)established after having been lost — e.g. a TCP
        /// reconnect. Null (the default) means this transport has no
        /// connection-lifecycle concept (UDP, and any transport that doesn't
        /// implement this): connectionGeneration() then always returns a
        /// constant, so RTPS code can check for a change unconditionally
        /// without needing to know which transport kind it's talking to.
        connection_generation: ?*const fn (ctx: *anyopaque, locator: *const Locator) u32 = null,

        /// Whether this transport reports its losses to `locator`: a message
        /// it accepts arrives, in order, unless a send says otherwise
        /// (`dropped`, an error, a new connection generation). A reliable
        /// writer then elides most HEARTBEATs to a reader reached only so
        /// (docs/design/reliability-over-reliable-transports.md). Null (the
        /// default) means no: a datagram transport, which loses silently.
        reports_loss: ?*const fn (ctx: *anyopaque, locator: *const Locator) bool = null,

        /// The largest message to send `locator` that both this transport and
        /// its receiver take, for a transport that reports its losses: a
        /// reliable writer sends a sample whole up to it, and fragments at no
        /// more than 64 KiB above it. Null (the default) means the writer's
        /// configured fragment size governs, as for UDP; so does 0, from a
        /// transport that forwards to one with no limit of its own.
        max_message: ?*const fn (ctx: *anyopaque, locator: *const Locator) usize = null,

        /// Whether a send to `locator` that the path has no room for yet
        /// returns `would_block`, rather than dropping it (a connection's
        /// socket buffer, not a datagram's or a lane's). A reliable writer
        /// then sends a loss-reporting reader every fragment of a sample at
        /// once, held back until there is room. Null (the default): no.
        blocks_when_full: ?*const fn (ctx: *anyopaque, locator: *const Locator) bool = null,
    };

    // ── Forwarding helpers ────────────────────────────────────────────────────

    pub fn capabilities(self: Transport) Capabilities {
        return self.vtable.capabilities;
    }
    pub fn attachBackend(self: Transport, backend: ProgressBackend) anyerror!void {
        if (self.vtable.attach_backend) |f| return f(self.ctx, backend);
    }
    pub fn attachRuntime(self: Transport, rt: *Runtime) void {
        if (self.vtable.attach_runtime) |f| f(self.ctx, rt);
    }
    pub fn canReach(self: Transport, locator: *const Locator) bool {
        return self.vtable.can_reach(self.ctx, locator);
    }
    pub fn send(self: Transport, locator: *const Locator, data: []const u8) anyerror!void {
        return self.vtable.send(self.ctx, locator, data);
    }
    /// Largest single message `sendGather` accepts over a transport implementing
    /// `send_gather`.
    pub const max_send_bytes: usize = 65536;
    /// Largest message `sendGather` flattens on the stack for a transport
    /// without `send_gather` (bounded on constrained/freestanding builds).
    pub const max_flattened_send: usize = build_options.max_flattened_send;

    /// Sends one message given as a gather list. Fails with
    /// error.MessageTooLarge past the transport's `maxMessage` for the
    /// locator, or `max_flattened_send` bytes for one without.
    pub fn sendGather(self: Transport, locator: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome {
        var total: usize = 0;
        for (iovecs) |iov| total += iov.len;
        if (total > self.maxMessage(locator) orelse max_flattened_send) return error.MessageTooLarge;
        if (self.vtable.send_gather) |f| return f(self.ctx, locator, iovecs);
        if (iovecs.len == 1) {
            self.vtable.send(self.ctx, locator, iovecs[0].base[0..iovecs[0].len]) catch |err| switch (err) {
                error.WouldBlock => return .would_block,
                else => return err,
            };
            return .completed;
        }
        if (total > max_flattened_send) return error.MessageTooLarge;
        var buf: [max_flattened_send]u8 = undefined;
        var pos: usize = 0;
        for (iovecs) |iov| {
            @memcpy(buf[pos..][0..iov.len], iov.base[0..iov.len]);
            pos += iov.len;
        }
        self.vtable.send(self.ctx, locator, buf[0..pos]) catch |err| switch (err) {
            error.WouldBlock => return .would_block,
            else => return err,
        };
        return .completed;
    }
    /// Whether `notifyWritable` can report when a blocked send could go ahead.
    pub fn canNotifyWritable(self: Transport) bool {
        return self.vtable.notify_writable != null;
    }
    pub fn notifyWritable(self: Transport, waiter: *WritableWaiter) void {
        self.vtable.notify_writable.?(self.ctx, waiter);
    }
    pub fn cancelWritable(self: Transport, waiter: *WritableWaiter) void {
        if (self.vtable.cancel_writable) |f| f(self.ctx, waiter);
    }
    /// Returns error.ChannelUnsupported if this transport has no channel
    /// concept (send_on_channel is null).
    pub fn sendOnChannel(self: Transport, channel: Channel, locator: *const Locator, data: []const u8) anyerror!void {
        if (self.vtable.send_on_channel) |f| return f(self.ctx, channel, locator, data);
        return error.ChannelUnsupported;
    }
    /// See `Vtable.open_channel`.
    pub fn openChannel(self: Transport, local: *const Locator, remote: *const Locator) anyerror!Channel {
        if (self.vtable.open_channel) |f| return f(self.ctx, local, remote);
        return error.ChannelUnsupported;
    }
    /// See `Vtable.close_channel`.
    pub fn closeChannel(self: Transport, channel: Channel) void {
        if (self.vtable.close_channel) |f| f(self.ctx, channel);
    }
    pub fn listen(self: Transport, locator: *const Locator, handler: ReceiveHandler) anyerror!void {
        return self.vtable.listen(self.ctx, locator, handler);
    }
    pub fn joinMulticast(self: Transport, group: *const Locator) anyerror!void {
        return self.vtable.join_multicast(self.ctx, group);
    }
    pub fn leaveMulticast(self: Transport, group: *const Locator) void {
        self.vtable.leave_multicast(self.ctx, group);
    }
    pub fn unlisten(self: Transport, locator: *const Locator, handler: ReceiveHandler) void {
        self.vtable.unlisten(self.ctx, locator, handler);
    }
    pub fn unicastLocators(self: Transport, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
        return self.vtable.unicast_locators(self.ctx, out, alloc);
    }
    pub fn setLocatorChangeHandler(self: Transport, handler: ?LocatorChangeHandler) void {
        self.vtable.set_locator_change_handler(self.ctx, handler);
    }
    pub fn close(self: Transport) void {
        self.vtable.close(self.ctx);
    }

    pub fn connectionGeneration(self: Transport, locator: *const Locator) u32 {
        if (self.vtable.connection_generation) |f| return f(self.ctx, locator);
        return 0;
    }

    pub fn reportsLoss(self: Transport, locator: *const Locator) bool {
        if (self.vtable.reports_loss) |f| return f(self.ctx, locator);
        return false;
    }

    pub fn blocksWhenFull(self: Transport, locator: *const Locator) bool {
        if (self.vtable.blocks_when_full) |f| return f(self.ctx, locator);
        return false;
    }

    pub fn maxMessage(self: Transport, locator: *const Locator) ?usize {
        if (self.vtable.max_message) |f| {
            const n = f(self.ctx, locator);
            return if (n == 0) null else n;
        }
        return null;
    }
};
