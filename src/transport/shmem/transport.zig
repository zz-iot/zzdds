//! The shared-memory transport (`docs/design/shmem-inbox-transport.md`):
//! RTPS messages to participants on the same host, through their inboxes.
//!
//! Each transport owns one inbox, which other participants write into, and
//! the doorbell socket they connect to. It reaches a peer by mapping the
//! peer's inbox, connecting to its doorbell, saying hello with its own key
//! and claiming a lane there.
//!
//! No threads (docs/design/concurrency/transport-adapters.md): on the
//! participant's progress backend, the doorbell's listening socket is the
//! inbox's source, each producer's connection to it is a source, and so is
//! each connection this transport made to a peer's doorbell. A send copies
//! into a lane and never blocks. A sweep on the runtime's timers removes
//! what crashed participants left behind.

const std = @import("std");
const posix = std.posix;
const iface = @import("../interface.zig");
const backend_mod = @import("../../runtime/backend.zig");
const runtime_mod = @import("../../runtime/core.zig");
const CloseLatch = @import("../../runtime/close_latch.zig").CloseLatch;
const poll_backend = @import("../../runtime/poll_backend.zig");
const Mutex = @import("../../util/mutex.zig").Mutex;
const log = @import("../../log.zig");
const platform = @import("platform.zig");
const inbox_mod = @import("inbox.zig");
const payloads_mod = @import("payloads.zig");
pub const Payloads = payloads_mod.Payloads;

const Locator = iface.Locator;
const Transport = iface.Transport;
const ReceiveHandler = iface.ReceiveHandler;
const LocatorChangeHandler = iface.LocatorChangeHandler;
const RoomWaiter = iface.RoomWaiter;
const IoVec = iface.IoVec;
const SendOutcome = iface.SendOutcome;
const ProgressBackend = backend_mod.ProgressBackend;
const Source = backend_mod.Source;
const Key = platform.Key;

pub const supported = platform.supported and poll_backend.supported;

pub const Options = struct {
    /// The per-user directory; empty for the platform default.
    directory: []const u8 = "",
    /// The most same-host producer participants the inbox takes at once.
    lanes: u32 = 32,
    /// Each lane's ring, in bytes.
    lane_bytes: u32 = 256 * 1024,
    /// How often to sweep up after crashed participants, and to forget
    /// refused peers that have since died. 0: only when created.
    sweep_interval_ms: u32 = 10_000,
    /// Payloads by reference (docs/design/shmem-payload-segments.md): taken
    /// as a reader, and lent from its own segment when `payloads.payloads`
    /// is set. Null: neither, and the transport carries messages only.
    payloads: ?payloads_mod.Options = null,
};

/// Records the inbox hands on per unit of its service's budget. A consumer
/// that stops with records left kicks itself, which costs a wake-up, so it
/// does that once per batch rather than once per record.
const batch = 32;

/// How long `can_reach` waits for a connect to a doorbell to complete
/// (Windows only: on POSIX it completes or fails at once).
const connect_wait_ms = 20;

/// Connections accepted per inbox service.
const accept_batch = 64;

pub const ShmemTransport = struct {
    alloc: std.mem.Allocator,
    dir: platform.Dir,
    host: u64,
    key: Key,
    lock: platform.LockFile,
    mapping: platform.Mapping,
    listener: platform.Listener,
    sweep_interval_ns: i64,
    /// Its own references and holds: counted, so it may outlive the
    /// transport, and with it the lock file.
    payloads: ?*payloads_mod.Payloads = null,

    /// Guards the fields that follow, up to `source`.
    mu: Mutex = .{},
    backend: ?ProgressBackend = null,
    /// Set while the inbox is a source of `backend`: from `listen` to
    /// `unlisten`. Read without `mu` by the inbox's service, which
    /// `unlisten` stops before it clears it.
    handler: ?ReceiveHandler = null,
    listening: bool = false,
    /// Producers' connections to the doorbell.
    incoming: std.ArrayListUnmanaged(*Incoming) = .empty,
    /// Producers whose connection closed: their lanes are freed once
    /// drained. Has room for every connection in `incoming`.
    departed: std.ArrayListUnmanaged(Key) = .empty,
    /// Producers whose lanes held something other than records, and that
    /// have not said hello yet: hung up on once they do.
    condemned: std.ArrayListUnmanaged(Key) = .empty,
    /// Peers this transport reaches: their inbox mapped, a lane claimed.
    peers: std.AutoHashMapUnmanaged(Key, *Peer) = .empty,
    /// Peers it found it can't reach: remembered until they die, so a
    /// peer's path never changes while it lives.
    refused: std.AutoHashMapUnmanaged(Key, void) = .empty,
    sweeper: ?*Sweeper = null,

    // The inbox's own, used by its service only (and by `unlisten` once
    // that is stopped).
    source: Source = undefined,
    consumer: inbox_mod.Consumer,
    room: RoomWaiter = .{ .on_room = onRoom },
    /// `room` was given to the handler, and may be queued.
    room_given: bool = false,
    /// Guards `holding`, so that a kick from any thread either resumes the
    /// inbox before its service pauses it or sees it paused.
    room_mu: Mutex = .{},
    /// The inbox is paused until the handler has room: set by its service,
    /// cleared by `onRoom`, which may run on another thread. A producer's
    /// ring or hang-up, or a sweep, meanwhile doesn't resume it.
    holding: bool = false,

    // For diagnostics and tests.
    /// Messages dropped on a peer's full lane.
    full: std.atomic.Value(u32) = .init(0),
    /// Doorbell rings sent.
    rings: std.atomic.Value(u32) = .init(0),
    /// Lanes of this inbox that held something other than records.
    corrupt: std.atomic.Value(u32) = .init(0),

    const Self = @This();

    /// Creates the participant's inbox and doorbell in the per-user
    /// directory, after sweeping up what crashed participants left there.
    pub fn init(alloc: std.mem.Allocator, options: Options) !*Self {
        if (comptime !supported) return error.Unsupported;
        const config: inbox_mod.Config = .{ .lanes = options.lanes, .lane_bytes = options.lane_bytes };
        if (!config.valid()) return error.InvalidConfig;
        var dir = try platform.Dir.open(options.directory);
        const host = try platform.hostToken(&dir);
        dir.token = host;
        _ = platform.sweep(&dir, 0);
        // The key and its lock file, in place before anything else it owns
        // (design: Liveness).
        const lock = try platform.takeKey(&dir);
        errdefer lock.release(&dir);
        const key = lock.key;
        const mapping = try platform.Mapping.create(&dir, key, .inbox, config.size());
        errdefer {
            platform.removeObject(&dir, key, .inbox);
            mapping.unmap();
        }
        const listener = try platform.Listener.open(&dir, key, @intCast(@min(config.lanes + 8, 4096)));
        errdefer listener.close(&dir);
        const payloads: ?*payloads_mod.Payloads = if (options.payloads) |o| try payloads_mod.Payloads.create(alloc, &dir, key, o) else null;
        errdefer if (payloads) |p| p.release();
        const self = try alloc.create(Self);
        self.* = .{
            .alloc = alloc,
            .dir = dir,
            .host = host,
            .key = key,
            .lock = lock,
            .mapping = mapping,
            .listener = listener,
            .sweep_interval_ns = @as(i64, options.sweep_interval_ms) * std.time.ns_per_ms,
            .payloads = payloads,
            .consumer = .init(inbox_mod.Inbox.format(mapping.bytes, config)),
        };
        return self;
    }

    /// Stops listening, hangs up on every producer and peer, and removes the
    /// inbox, the doorbell and the lock file. No send may be in progress.
    pub fn deinit(self: *Self) void {
        // Not under `mu`, which a sweep takes.
        if (self.sweeper) |s| s.stop();
        self.sweeper = null;
        self.stopListening();
        self.mu.lock();
        var incoming = self.incoming;
        self.incoming = .empty;
        var peers = self.peers;
        self.peers = .empty;
        self.mu.unlock();
        // Sources are unregistered without `mu`, which their services take.
        for (incoming.items) |inc| {
            self.backend.?.unregister(&inc.source);
            platform.closeSocket(inc.fd);
            self.alloc.destroy(inc);
        }
        incoming.deinit(self.alloc);
        var it = peers.valueIterator();
        while (it.next()) |p| {
            self.backend.?.unregister(&p.*.source);
            p.*.retire();
            p.*.release();
        }
        peers.deinit(self.alloc);
        self.departed.deinit(self.alloc);
        self.condemned.deinit(self.alloc);
        self.refused.deinit(self.alloc);
        self.listener.close(&self.dir);
        platform.removeObject(&self.dir, self.key, .inbox);
        self.mapping.unmap();
        // Last: a sweep that finds the lock gone finds nothing else either.
        // Payloads release it once nothing holds them.
        if (self.payloads) |p| p.close(self.lock) else self.lock.release(&self.dir);
        self.room_mu.deinit();
        self.mu.deinit();
        self.alloc.destroy(self);
    }

    pub fn transport(self: *Self) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// This participant's shared-memory locator.
    pub fn locator(self: *const Self) Locator {
        return .{ .shmem = .{ .host = self.host, .key = self.key, .version = inbox_mod.version } };
    }

    fn of(ctx: *anyopaque) *Self {
        return @ptrCast(@alignCast(ctx));
    }

    // ── Sending ──────────────────────────────────────────────────────────────

    fn vtCanReach(ctx: *anyopaque, loc: *const Locator) bool {
        const self = of(ctx);
        const s = switch (loc.*) {
            .shmem => |s| s,
            else => return false,
        };
        // Another host or user, another release's layout, or this
        // participant itself, whose messages to itself go as they always
        // have.
        if (s.host != self.host or s.version != inbox_mod.version or s.key == 0 or s.key == self.key) return false;
        self.mu.lock();
        defer self.mu.unlock();
        if (self.peers.contains(s.key)) return true;
        if (self.refused.contains(s.key)) return false;
        const b = self.backend orelse return false;
        // Room first: a peer reached must be kept, since dropping it again
        // would mean unregistering its source under `mu`.
        self.peers.ensureUnusedCapacity(self.alloc, 1) catch return false;
        self.refused.ensureUnusedCapacity(self.alloc, 1) catch return false;
        const peer = self.reach(b, s.key) orelse {
            self.refused.putAssumeCapacity(s.key, {});
            return false;
        };
        self.peers.putAssumeCapacity(s.key, peer);
        return true;
    }

    /// Maps `key`'s inbox, connects to its doorbell and says hello, then
    /// claims a lane: in that order, so the owner knows a connection's key
    /// before that key can hold a lane. Null on any failure. Under `mu`.
    fn reach(self: *Self, b: ProgressBackend, key: Key) ?*Peer {
        const mapping = platform.Mapping.open(&self.dir, key, .inbox) catch return null;
        var keep = false;
        defer if (!keep) mapping.unmap();
        const inbox = inbox_mod.Inbox.attach(mapping.bytes) catch return null;
        const fd = platform.connect(&self.dir, key, connect_wait_ms) catch return null;
        // Closing the connection frees a lane claimed below.
        defer if (!keep) platform.closeSocket(fd);
        var hello: [@sizeOf(Key)]u8 = undefined;
        std.mem.writeInt(Key, &hello, self.key, .little);
        const n = platform.write(fd, &hello) catch return null;
        if (n != hello.len) return null;
        const producer = inbox.claim(self.key) orelse return null;
        const peer = self.alloc.create(Peer) catch return null;
        peer.* = .{ .transport = self, .key = key, .mapping = mapping, .producer = producer, .fd = fd };
        peer.source = .{ .handle = fd, .ctx = peer, .service = servicePeer };
        b.register(&peer.source) catch {
            self.alloc.destroy(peer);
            return null;
        };
        keep = true;
        return peer;
    }

    fn vtSend(ctx: *anyopaque, loc: *const Locator, data: []const u8) anyerror!void {
        _ = try vtSendGather(ctx, loc, &.{.{ .base = data.ptr, .len = data.len }});
    }

    /// Copies the message into the peer's lane. A full lane drops it, as a
    /// full socket buffer at a UDP reader drops a datagram, and a reliable
    /// writer repairs it: it is never `would_block`. A message dropped so,
    /// or to a peer gone or never reached, is `dropped`.
    fn vtSendGather(ctx: *anyopaque, loc: *const Locator, iovecs: []const IoVec) anyerror!SendOutcome {
        const self = of(ctx);
        const s = switch (loc.*) {
            .shmem => |s| s,
            else => return error.UnsupportedLocatorKind,
        };
        const peer = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            const p = self.peers.get(s.key) orelse break :blk null;
            _ = p.refs.fetchAdd(1, .monotonic);
            break :blk p;
        } orelse {
            // Never reached, or its owner has hung up: lost, as a datagram
            // to a participant that is gone.
            return .dropped;
        };
        defer peer.release();
        peer.send_mu.lock();
        defer peer.send_mu.unlock();
        if (peer.gone) return .dropped;
        switch (try peer.producer.publish(iovecs)) {
            .published => {},
            .full => {
                _ = self.full.fetchAdd(1, .monotonic);
                return .dropped;
            },
            .ring => {
                _ = self.rings.fetchAdd(1, .monotonic);
                // A ring that would block isn't needed: bytes already wait
                // on the connection. A closed connection means the owner is
                // gone, as this connection's service will find.
                _ = platform.write(peer.fd, &.{1}) catch {};
            },
        }
        return .completed;
    }

    /// The owner of a peer's inbox hung up: it left or died. The peer is
    /// forgotten, and sends to it are lost from now on. On the servicing
    /// thread.
    ///
    /// Unregistered while still in `peers`, and freed under `mu`: a `deinit`
    /// on another thread either finds it there, and its unregister waits for
    /// this service, or finds it gone once this no longer touches the
    /// transport.
    fn peerHungUp(self: *Self, peer: *Peer) void {
        self.backend.?.unregister(&peer.source);
        // A reader that left or died, whose accounting in this
        // participant's segment is reset if it is dead. Without `mu`: it
        // probes the file system.
        if (self.payloads) |p| p.readerHungUp(peer.key);
        self.mu.lock();
        defer self.mu.unlock();
        const mine = if (self.peers.get(peer.key)) |p| p == peer else false;
        // Otherwise `deinit` has it.
        if (!mine) return;
        _ = self.peers.remove(peer.key);
        peer.retire();
        peer.release();
    }

    // ── Receiving ────────────────────────────────────────────────────────────

    /// The inbox becomes a source of the backend, handing what arrives to
    /// `handler`. A participant has one inbox: the locator is not consulted,
    /// and a second listen fails.
    fn vtListen(ctx: *anyopaque, _: *const Locator, handler: ReceiveHandler) anyerror!void {
        const self = of(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        const b = self.backend orelse return error.NoProgressBackend;
        if (self.listening) return error.AlreadyListening;
        self.handler = handler;
        self.source = .{ .handle = self.listener.fd, .ctx = self, .service = serviceInbox };
        b.register(&self.source) catch |err| {
            self.handler = null;
            return err;
        };
        self.listening = true;
        // What producers sent before: serviced at once.
        b.resumeInput(&self.source);
    }

    fn vtUnlisten(ctx: *anyopaque, _: *const Locator, handler: ReceiveHandler) void {
        const self = of(ctx);
        {
            self.mu.lock();
            defer self.mu.unlock();
            const h = self.handler orelse return;
            if (h.ctx != handler.ctx) return;
        }
        self.stopListening();
    }

    /// Takes the inbox off the backend, once its service is not running,
    /// and forgets the handler. Records wait in the lanes.
    fn stopListening(self: *Self) void {
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (!self.listening) return;
            self.listening = false;
        }
        self.backend.?.unregister(&self.source);
        const h = self.handler.?;
        // Once this returns, `onRoom` is not running and does not run.
        if (self.room_given) h.cancel_room.?(h.ctx, &self.room);
        self.room_given = false;
        {
            self.room_mu.lock();
            defer self.room_mu.unlock();
            self.holding = false;
        }
        self.mu.lock();
        defer self.mu.unlock();
        self.handler = null;
    }

    /// The inbox is serviced as soon as it can be: a producer rang or hung
    /// up, or a sweep found a dead producer's lane.
    fn kick(self: *Self) void {
        self.mu.lock();
        const listening = self.listening;
        self.mu.unlock();
        if (listening) self.resumeUnlessHolding();
    }

    /// Resumes the inbox, unless it waits for room, which `onRoom` ends.
    fn resumeUnlessHolding(self: *Self) void {
        self.room_mu.lock();
        defer self.room_mu.unlock();
        if (!self.holding) self.backend.?.resumeInput(&self.source);
    }

    const Delivered = enum {
        /// Every lane is empty.
        drained,
        /// A batch was handed on; there may be more.
        more,
        /// The handler had no room for a record, which stays in its lane.
        held,
    };

    /// Hands up to a batch of records to the handler, in place in their
    /// lanes, and takes each it accepts.
    fn deliver(self: *Self) Delivered {
        const h = self.handler.?;
        var k: u32 = 0;
        while (k < batch) : (k += 1) {
            switch (self.consumer.next()) {
                .empty => return .drained,
                .corrupt => |lane| self.condemn(lane),
                .record => |r| {
                    const src: Locator = .{ .shmem = .{
                        .host = self.host,
                        .key = self.consumer.holderOf(r.lane),
                        .version = inbox_mod.version,
                    } };
                    if (h.try_receive) |try_receive| {
                        if (!try_receive(h.ctx, r.message, src, .none)) {
                            self.waitForRoom(h, r.message, src);
                            return .held;
                        }
                    } else h.on_receive(h.ctx, r.message, src, .none);
                    self.consumer.take(r);
                },
            }
        }
        return .more;
    }

    /// The handler had no room for `message`: the inbox stops being
    /// serviced until it has, and records wait in shared memory meanwhile.
    fn waitForRoom(self: *Self, h: ReceiveHandler, message: []const u8, src: Locator) void {
        {
            self.room_mu.lock();
            defer self.room_mu.unlock();
            self.holding = true;
            self.backend.?.pauseInput(&self.source);
        }
        self.room_given = true;
        // Without `room_mu`: `onRoom` may run before this returns.
        h.notify_room.?(h.ctx, &self.room, message, src);
    }

    fn onRoom(w: *RoomWaiter) void {
        const self: *Self = @fieldParentPtr("room", w);
        self.room_mu.lock();
        defer self.room_mu.unlock();
        self.holding = false;
        self.backend.?.resumeInput(&self.source);
    }

    /// Lane `lane` held something other than records, and was discarded.
    /// Its producer is hung up on, and its lane stays held: freed, it could
    /// go to another producer while the broken one still writes into it.
    fn condemn(self: *Self, lane: u32) void {
        _ = self.corrupt.fetchAdd(1, .monotonic);
        const key = self.consumer.holderOf(lane);
        if (key == 0) return;
        log.transport.warn("shmem: a producer's lane held something other than messages; hanging up on it", .{});
        self.mu.lock();
        const inc = self.incomingOf(key);
        if (std.mem.indexOfScalar(Key, self.departed.items, key)) |i| {
            // It hung up already: its lane is no longer to be freed.
            _ = self.departed.swapRemove(i);
        } else if (inc == null and std.mem.indexOfScalar(Key, self.condemned.items, key) == null) {
            self.condemned.append(self.alloc, key) catch {};
        }
        self.mu.unlock();
        if (inc) |i| self.hangUp(i, .keep_lane);
    }

    /// Under `mu`: the connection of the producer `key`.
    fn incomingOf(self: *Self, key: Key) ?*Incoming {
        for (self.incoming.items) |i| if (i.key == key) return i;
        return null;
    }

    /// Frees the lanes of departed producers once they are drained.
    fn freeDeparted(self: *Self) void {
        self.mu.lock();
        defer self.mu.unlock();
        var i: usize = 0;
        while (i < self.departed.items.len) {
            const key = self.departed.items[i];
            if (self.incomingOf(key) == null) {
                if (self.consumer.laneOf(key)) |lane| {
                    if (self.consumer.pending(lane)) {
                        i += 1;
                        continue;
                    }
                    self.consumer.free(lane);
                }
            }
            _ = self.departed.swapRemove(i);
        }
    }

    /// Takes the connections waiting on the doorbell, each a source from
    /// then on.
    fn acceptPending(self: *Self) void {
        var k: u32 = 0;
        while (k < accept_batch) : (k += 1) {
            const fd = (self.listener.accept() catch return) orelse return;
            const inc = self.alloc.create(Incoming) catch {
                platform.closeSocket(fd);
                continue;
            };
            inc.* = .{ .transport = self, .fd = fd };
            inc.source = .{ .handle = fd, .ctx = inc, .service = serviceIncoming };
            self.mu.lock();
            defer self.mu.unlock();
            const kept = blk: {
                self.incoming.ensureUnusedCapacity(self.alloc, 1) catch break :blk false;
                // Its departure is recorded without allocating.
                self.departed.ensureTotalCapacity(self.alloc, self.departed.items.len + self.incoming.items.len + 1) catch break :blk false;
                self.backend.?.register(&inc.source) catch break :blk false;
                break :blk true;
            };
            if (!kept) {
                platform.closeSocket(fd);
                self.alloc.destroy(inc);
                continue;
            }
            self.incoming.appendAssumeCapacity(inc);
        }
    }

    /// A producer's whole hello: false to hang up on it.
    fn greet(self: *Self, inc: *Incoming, key: Key) bool {
        if (key == 0 or key == self.key) return false;
        self.mu.lock();
        defer self.mu.unlock();
        // A second connection with a key already connected.
        if (self.incomingOf(key) != null) return false;
        if (std.mem.indexOfScalar(Key, self.condemned.items, key)) |i| {
            _ = self.condemned.swapRemove(i);
            return false;
        }
        inc.key = key;
        return true;
    }

    const Lane = enum { free_lane, keep_lane };

    /// Closes a producer's connection: it hung up, or broke its lane. A
    /// lane freed is freed once drained. On the servicing thread.
    ///
    /// Unregistered while still in `incoming`, and freed under `mu`, as in
    /// `peerHungUp`.
    fn hangUp(self: *Self, inc: *Incoming, lane: Lane) void {
        self.backend.?.unregister(&inc.source);
        const listening = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            const i = std.mem.indexOfScalar(*Incoming, self.incoming.items, inc) orelse {
                // `deinit` has it.
                return;
            };
            _ = self.incoming.swapRemove(i);
            if (lane == .free_lane and inc.key != 0) self.departed.appendAssumeCapacity(inc.key);
            platform.closeSocket(inc.fd);
            self.alloc.destroy(inc);
            break :blk self.listening;
        };
        // What the lane still holds is read, then the lane freed. Only while
        // listening is the transport still there: `deinit` stops listening
        // first, which waits for this service to return.
        if (listening) self.resumeUnlessHolding();
    }

    // ── The rest of the vtable ───────────────────────────────────────────────

    fn vtAttachBackend(ctx: *anyopaque, backend: ProgressBackend) anyerror!void {
        const self = of(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        if (self.backend) |b| {
            if (b.ctx == backend.ctx) return;
            return error.AttachedElsewhere;
        }
        if (!backend.hasSources()) return error.BackendHasNoSources;
        self.backend = backend;
    }

    fn vtAttachRuntime(ctx: *anyopaque, rt: *runtime_mod.Runtime) void {
        const self = of(ctx);
        self.mu.lock();
        defer self.mu.unlock();
        if (self.sweeper != null or self.sweep_interval_ns == 0) return;
        self.sweeper = Sweeper.start(self, rt) catch {
            log.transport.warn("shmem: no periodic sweep: out of memory", .{});
            return;
        };
    }

    /// Removes what crashed participants left in the directory, frees the
    /// lanes of this inbox that dead producers hold, and forgets refused
    /// peers that have since died, so a key is not remembered forever.
    pub fn sweepNow(self: *Self) void {
        _ = platform.sweep(&self.dir, self.key);
        self.reclaimLanes();
        if (self.payloads) |p| p.sweep(Reached{ .t = self });
        const keys = blk: {
            self.mu.lock();
            defer self.mu.unlock();
            const keys = self.alloc.alloc(Key, self.refused.count()) catch return;
            var it = self.refused.keyIterator();
            var n: usize = 0;
            while (it.next()) |k| : (n += 1) keys[n] = k.*;
            break :blk keys;
        };
        defer self.alloc.free(keys);
        // Probed without `mu`: each is a few file system calls.
        for (keys) |*k| switch (platform.probe(&self.dir, k.*)) {
            .alive => k.* = 0,
            .gone => {},
            .dead => |r| r.reap(&self.dir),
        };
        self.mu.lock();
        defer self.mu.unlock();
        for (keys) |k| if (k != 0) {
            _ = self.refused.remove(k);
        };
    }

    /// Frees lanes held by producers that are dead, with no connection to
    /// say so: one whose connection was closed before its hello was read
    /// (accepting it failed), or that never connected. Lanes with a
    /// connection are freed at its hang-up.
    ///
    /// Each goes on `departed`, so the inbox's service frees it once drained:
    /// only the consumer frees lanes. A lane held from a producer that broke
    /// it is freed too, once that producer is dead and can no longer write.
    fn reclaimLanes(self: *Self) void {
        const lanes = self.consumer.inbox.lanes;
        const keys = self.alloc.alloc(Key, lanes) catch return;
        defer self.alloc.free(keys);
        var n: usize = 0;
        {
            self.mu.lock();
            defer self.mu.unlock();
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const k = self.consumer.holderOf(i);
                if (k == 0 or self.incomingOf(k) != null) continue;
                if (std.mem.indexOfScalar(Key, self.departed.items, k) != null) continue;
                keys[n] = k;
                n += 1;
            }
        }
        if (n == 0) return;
        // Probed without `mu`, as below.
        for (keys[0..n]) |*k| switch (platform.probe(&self.dir, k.*)) {
            .alive => k.* = 0,
            .gone => {},
            .dead => |r| r.reap(&self.dir),
        };
        var found = false;
        {
            self.mu.lock();
            defer self.mu.unlock();
            for (keys[0..n]) |k| {
                if (k == 0 or self.incomingOf(k) != null) continue;
                if (std.mem.indexOfScalar(Key, self.departed.items, k) != null) continue;
                // Room for every connection's departure, as `acceptPending`
                // keeps.
                self.departed.ensureTotalCapacity(self.alloc, self.departed.items.len + self.incoming.items.len + 1) catch return;
                self.departed.appendAssumeCapacity(k);
                // It will never say hello now.
                if (std.mem.indexOfScalar(Key, self.condemned.items, k)) |i| _ = self.condemned.swapRemove(i);
                found = true;
            }
        }
        if (found) self.kick();
    }

    fn vtJoinMulticast(_: *anyopaque, _: *const Locator) anyerror!void {
        return error.UnsupportedOperation;
    }

    fn vtLeaveMulticast(_: *anyopaque, _: *const Locator) void {}

    fn vtUnicastLocators(ctx: *anyopaque, out: *std.ArrayListUnmanaged(Locator), alloc: std.mem.Allocator) anyerror!void {
        out.clearRetainingCapacity();
        try out.append(alloc, of(ctx).locator());
    }

    /// The shared-memory locator never changes.
    fn vtSetLocatorChangeHandler(_: *anyopaque, _: ?LocatorChangeHandler) void {}

    fn vtClose(ctx: *anyopaque) void {
        of(ctx).deinit();
    }

    /// A message is in the peer's lane, read in order, unless the send
    /// returned `dropped`.
    fn vtReportsLoss(_: *anyopaque, loc: *const Locator) bool {
        return loc.* == .shmem;
    }

    /// A lane record's limit.
    fn vtMaxMessage(_: *anyopaque, _: *const Locator) usize {
        return inbox_mod.max_message;
    }
};

const vtable: Transport.Vtable = .{
    .capabilities = .{ .unicast = true },
    .attach_backend = ShmemTransport.vtAttachBackend,
    .attach_runtime = ShmemTransport.vtAttachRuntime,
    .can_reach = ShmemTransport.vtCanReach,
    .send = ShmemTransport.vtSend,
    .send_gather = ShmemTransport.vtSendGather,
    .listen = ShmemTransport.vtListen,
    .join_multicast = ShmemTransport.vtJoinMulticast,
    .leave_multicast = ShmemTransport.vtLeaveMulticast,
    .unlisten = ShmemTransport.vtUnlisten,
    .unicast_locators = ShmemTransport.vtUnicastLocators,
    .set_locator_change_handler = ShmemTransport.vtSetLocatorChangeHandler,
    .close = ShmemTransport.vtClose,
    .reports_loss = ShmemTransport.vtReportsLoss,
    .max_message = ShmemTransport.vtMaxMessage,
};

/// A producer's connection to this participant's doorbell.
/// Which reader participants a transport reaches, for its payloads' sweep.
const Reached = struct {
    t: *ShmemTransport,

    pub fn has(self: Reached, key: Key) bool {
        self.t.mu.lock();
        defer self.t.mu.unlock();
        return self.t.peers.contains(key);
    }
};

const Incoming = struct {
    transport: *ShmemTransport,
    fd: posix.socket_t,
    source: Source = undefined,
    /// The producer's key, once its hello is whole and accepted; 0 before.
    key: Key = 0,
    hello: [@sizeOf(Key)]u8 = undefined,
    hello_len: u8 = 0,
};

/// A peer whose inbox this transport reaches.
const Peer = struct {
    transport: *ShmemTransport,
    key: Key,
    mapping: platform.Mapping,
    producer: inbox_mod.Producer,
    /// The connection to the peer's doorbell.
    fd: posix.socket_t,
    source: Source = undefined,
    /// The transport's `peers` holds one, and each send in progress one.
    refs: std.atomic.Value(u32) = .init(1),
    /// Serializes sends into the lane, and `retire`.
    send_mu: Mutex = .{},
    /// Under `send_mu`: the inbox is unmapped and the connection closed.
    gone: bool = false,

    /// Unmaps the inbox and closes the connection, once no send is using
    /// them. Its source must be unregistered first.
    fn retire(self: *Peer) void {
        self.send_mu.lock();
        defer self.send_mu.unlock();
        if (self.gone) return;
        self.gone = true;
        self.mapping.unmap();
        platform.closeSocket(self.fd);
    }

    fn release(self: *Peer) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.send_mu.deinit();
        self.transport.alloc.destroy(self);
    }
};

// ── Sources ──────────────────────────────────────────────────────────────────

/// The inbox's service: takes waiting connections, then hands records to
/// the handler, a batch per unit of budget. Once every lane is empty it
/// says it is asleep, and producers ring from then on. Ingress with no room
/// pauses it with the record left in its lane.
fn serviceInbox(ctx: *anyopaque, budget: u32, _: *[backend_mod.service_scratch_len]u8) u32 {
    const self = ShmemTransport.of(ctx);
    self.acceptPending();
    self.consumer.wake();
    self.freeDeparted();
    var n: u32 = 0;
    while (n < budget) : (n += 1) {
        switch (self.deliver()) {
            .more => {},
            // Paused: 0 keeps the backend from calling it again in this
            // service, which would offer the same record again.
            .held => return 0,
            .drained => {
                self.freeDeparted();
                if (self.consumer.sleep()) return n;
                // A record arrived meanwhile: carry on.
            },
        }
    }
    // The budget ran out, maybe with records left: serviced again next time
    // whether or not anyone rings.
    self.backend.?.resumeInput(&self.source);
    return n;
}

/// A producer's connection: its hello, then ring bytes, which kick the
/// inbox. At its hang-up the producer's lane is freed once drained.
fn serviceIncoming(ctx: *anyopaque, _: u32, scratch: *[backend_mod.service_scratch_len]u8) u32 {
    const inc: *Incoming = @ptrCast(@alignCast(ctx));
    const self = inc.transport;
    const n = platform.read(inc.fd, scratch) catch |err| switch (err) {
        error.WouldBlock => return 0,
        error.Closed => {
            self.hangUp(inc, .free_lane);
            return 1;
        },
    };
    if (inc.key == 0) {
        const take = @min(inc.hello.len - inc.hello_len, n);
        @memcpy(inc.hello[inc.hello_len..][0..take], scratch[0..take]);
        inc.hello_len += @intCast(take);
        if (inc.hello_len == inc.hello.len and !self.greet(inc, std.mem.readInt(Key, &inc.hello, .little))) {
            self.hangUp(inc, .keep_lane);
            return 1;
        }
    }
    self.kick();
    return 1;
}

/// A connection to a peer's doorbell. Nothing comes back on it yet: its
/// hang-up says the peer's owner left or died.
fn servicePeer(ctx: *anyopaque, _: u32, scratch: *[backend_mod.service_scratch_len]u8) u32 {
    const peer: *Peer = @ptrCast(@alignCast(ctx));
    _ = platform.read(peer.fd, scratch) catch |err| switch (err) {
        error.WouldBlock => return 0,
        error.Closed => {
            peer.transport.peerHungUp(peer);
            return 1;
        },
    };
    return 1;
}

/// Sweeps on the participant's runtime, as a recurring timer in a context
/// of its own.
const Sweeper = struct {
    transport: *ShmemTransport,
    context: runtime_mod.Context,
    timer: runtime_mod.Timer,
    latch: CloseLatch = .{},
    /// Guards `stopping`: a fire either finds it set or re-arms before
    /// `stop` cancels the timer.
    mu: Mutex = .{},
    stopping: bool = false,

    fn start(t: *ShmemTransport, rt: *runtime_mod.Runtime) !*Sweeper {
        const s = try t.alloc.create(Sweeper);
        s.* = .{ .transport = t, .context = runtime_mod.Context.init(rt, 0), .timer = undefined };
        s.context.on_closed = s.latch.hook();
        s.timer = runtime_mod.Timer.init(&s.context, onTimer);
        _ = rt.armTimer(&s.timer, rt.clock.nowNs() + t.sweep_interval_ns);
        return s;
    }

    fn onTimer(timer: *runtime_mod.Timer, turn: *runtime_mod.Turn) void {
        const s: *Sweeper = @fieldParentPtr("timer", timer);
        s.transport.sweepNow();
        s.mu.lock();
        defer s.mu.unlock();
        if (!s.stopping) _ = turn.runtime.armTimer(timer, turn.now_ns + s.transport.sweep_interval_ns);
    }

    /// Stops and frees it, once a fire running elsewhere returns. Never from
    /// a fire.
    fn stop(s: *Sweeper) void {
        s.mu.lock();
        s.stopping = true;
        s.mu.unlock();
        s.context.runtime.cancelTimer(&s.timer);
        const closed = s.latch.close(&s.context, discardFire);
        std.debug.assert(closed);
        s.context.deinit();
        s.mu.deinit();
        s.transport.alloc.destroy(s);
    }

    /// A queued fire is the timer's own request: nothing to free.
    fn discardFire(_: *runtime_mod.Request) void {}
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
const ManualPoll = @import("../../runtime/testing.zig").ManualPoll;

/// Participants in one directory, on one manual runtime, which services
/// them only inside `driveUntil` and `settle`.
const Host = struct {
    dir: platform.TestDir,
    poll: ManualPoll,

    fn init(self: *Host) !void {
        self.dir = try platform.TestDir.init();
        errdefer self.dir.deinit();
        try self.poll.init(testing.allocator);
    }

    fn deinit(self: *Host) void {
        self.poll.deinit();
        self.dir.deinit();
    }

    /// A participant's transport, attached to the runtime. Deinitialize it
    /// before the host.
    fn participant(self: *Host, options: Options) !*ShmemTransport {
        var o = options;
        o.directory = self.dir.dir.path();
        const t = try ShmemTransport.init(testing.allocator, o);
        errdefer t.deinit();
        try t.transport().attachBackend(self.poll.backend());
        return t;
    }

    /// Services the participants until `done(ctx)`, for a few seconds at
    /// most.
    fn driveUntil(self: *Host, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
        var k: u32 = 0;
        while (!done(ctx)) : (k += 1) {
            if (k == 200) return error.Timeout;
            try self.poll.drive(20 * std.time.ns_per_ms);
        }
    }

    /// Services the participants for a while, to see that nothing more
    /// happens.
    fn settle(self: *Host) !void {
        for (0..5) |_| try self.poll.drive(10 * std.time.ns_per_ms);
    }
};

/// A handler that keeps what it receives. With `room` set, it takes that
/// many messages, then refuses until given more (ingress backpressure).
const Recorder = struct {
    messages: std.ArrayListUnmanaged([]u8) = .empty,
    sources: std.ArrayListUnmanaged(Locator) = .empty,
    room: ?usize = null,
    waiter: ?*RoomWaiter = null,
    /// Calls to `notify_room`.
    notified: usize = 0,

    fn deinit(self: *Recorder) void {
        for (self.messages.items) |m| testing.allocator.free(m);
        self.messages.deinit(testing.allocator);
        self.sources.deinit(testing.allocator);
    }

    fn handler(self: *Recorder) ReceiveHandler {
        return .{
            .ctx = self,
            .on_receive = onReceive,
            .try_receive = tryReceive,
            .notify_room = notifyRoom,
            .cancel_room = cancelRoom,
        };
    }

    fn count(self: *const Recorder) usize {
        return self.messages.items.len;
    }

    fn has(comptime n: usize) fn (*Recorder) bool {
        return struct {
            fn f(r: *Recorder) bool {
                return r.count() >= n;
            }
        }.f;
    }

    fn onReceive(ctx: *anyopaque, data: []const u8, src: Locator, ch: iface.Channel) void {
        _ = tryReceive(ctx, data, src, ch);
    }

    fn tryReceive(ctx: *anyopaque, data: []const u8, src: Locator, _: iface.Channel) bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (self.room) |r| {
            if (r == 0) return false;
            self.room = r - 1;
        }
        const copy = testing.allocator.dupe(u8, data) catch @panic("out of memory");
        self.messages.append(testing.allocator, copy) catch @panic("out of memory");
        self.sources.append(testing.allocator, src) catch @panic("out of memory");
        return true;
    }

    fn notifyRoom(ctx: *anyopaque, w: *RoomWaiter, _: []const u8, _: Locator) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.waiter = w;
        self.notified += 1;
    }

    fn cancelRoom(ctx: *anyopaque, w: *RoomWaiter) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (self.waiter == w) self.waiter = null;
    }

    /// Makes room for `n` more, and runs the waiter.
    fn give(self: *Recorder, n: usize) void {
        self.room = n;
        const w = self.waiter orelse return;
        self.waiter = null;
        w.on_room(w);
    }
};

fn piece(bytes: []const u8) IoVec {
    return .{ .base = bytes.ptr, .len = bytes.len };
}

fn listenOn(t: *ShmemTransport, r: *Recorder) !void {
    try t.transport().listen(&t.locator(), r.handler());
}

fn sendTo(from: *ShmemTransport, to: *ShmemTransport, bytes: []const u8) !void {
    try testing.expectEqual(SendOutcome.completed, try from.transport().sendGather(&to.locator(), &.{piece(bytes)}));
}

fn peerCount(t: *ShmemTransport) usize {
    t.mu.lock();
    defer t.mu.unlock();
    return t.peers.count();
}

fn noPeers(t: *ShmemTransport) bool {
    return peerCount(t) == 0;
}

test "a message reaches its peer's handler whole, with the sender's locator" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{});
    defer a.deinit();
    const b = try host.participant(.{});
    defer b.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);

    try testing.expect(b.transport().canReach(&a.locator()));
    try testing.expectEqual(SendOutcome.completed, try b.transport().sendGather(&a.locator(), &.{ piece("RTPS"), piece("-hello") }));
    try b.transport().send(&a.locator(), "second");
    try host.driveUntil(&r, Recorder.has(2));
    try testing.expectEqualSlices(u8, "RTPS-hello", r.messages.items[0]);
    try testing.expectEqualSlices(u8, "second", r.messages.items[1]);
    try testing.expect(r.sources.items[0].eql(b.locator()));

    var locs: std.ArrayListUnmanaged(Locator) = .empty;
    defer locs.deinit(testing.allocator);
    try a.transport().unicastLocators(&locs, testing.allocator);
    try testing.expectEqualSlices(Locator, &.{a.locator()}, locs.items);
}

test "only a live inbox in the same directory, with this layout, is reachable" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{});
    defer a.deinit();
    const b = try host.participant(.{});
    defer b.deinit();
    const t = b.transport();
    const at = a.locator().shmem;
    try testing.expect(!t.canReach(&.{ .shmem = .{ .host = at.host +% 1, .key = at.key, .version = at.version } }));
    try testing.expect(!t.canReach(&.{ .shmem = .{ .host = at.host, .key = at.key, .version = at.version + 1 } }));
    try testing.expect(!t.canReach(&b.locator()));
    try testing.expect(!t.canReach(&Locator.udp4(.{ 127, 0, 0, 1 }, 7400)));
    // No inbox by that key: refused, and remembered.
    const nobody: Locator = .{ .shmem = .{ .host = at.host, .key = platform.randomKey(), .version = at.version } };
    try testing.expect(!t.canReach(&nobody));
    try testing.expect(b.refused.contains(nobody.shmem.key));
    try testing.expect(t.canReach(&a.locator()));
    try testing.expectEqual(@as(usize, 1), peerCount(b));
}

test "a producer rings only once the consumer sleeps" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{});
    defer a.deinit();
    const b = try host.participant(.{});
    defer b.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    try testing.expect(b.transport().canReach(&a.locator()));
    // Before the consumer has looked, a send publishes without ringing; the
    // consumer finds it, then sleeps.
    try sendTo(b, a, "one");
    try host.driveUntil(&r, Recorder.has(1));
    try host.settle();
    try testing.expectEqual(@as(u32, 0), b.rings.load(.monotonic));
    // Asleep now: the next send rings, and the ring wakes it.
    try sendTo(b, a, "two");
    try testing.expectEqual(@as(u32, 1), b.rings.load(.monotonic));
    try host.driveUntil(&r, Recorder.has(2));
}

test "a full lane drops what doesn't fit, and the send still completes" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{});
    defer a.deinit();
    const b = try host.participant(.{});
    defer b.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    try testing.expect(b.transport().canReach(&a.locator()));
    // Three of the largest messages fit in the smallest lane; the consumer
    // isn't serviced meanwhile.
    var big: [inbox_mod.max_message]u8 = undefined;
    for (0..5) |i| {
        @memset(&big, @intCast(i));
        const outcome = try b.transport().sendGather(&a.locator(), &.{piece(&big)});
        try testing.expectEqual(if (i < 3) SendOutcome.completed else SendOutcome.dropped, outcome);
    }
    try testing.expectEqual(@as(u32, 2), b.full.load(.monotonic));
    try host.driveUntil(&r, Recorder.has(3));
    try host.settle();
    try testing.expectEqual(@as(usize, 3), r.count());
    for (r.messages.items, 0..) |m, i| try testing.expectEqual(@as(u8, @intCast(i)), m[0]);
}

test "with no room in ingress, records wait in their lane until there is" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{});
    defer a.deinit();
    const b = try host.participant(.{});
    defer b.deinit();
    var r: Recorder = .{ .room = 1 };
    defer r.deinit();
    try listenOn(a, &r);
    try testing.expect(b.transport().canReach(&a.locator()));
    try sendTo(b, a, "1");
    try sendTo(b, a, "2");
    try sendTo(b, a, "3");
    try host.driveUntil(&r, Recorder.has(1));
    try host.settle();
    try testing.expectEqual(@as(usize, 1), r.count());
    try testing.expect(r.waiter != null);
    // Offered once, not again on every pass of one service.
    try testing.expectEqual(@as(usize, 1), r.notified);
    r.give(10);
    try host.driveUntil(&r, Recorder.has(3));
    try testing.expectEqualSlices(u8, "3", r.messages.items[2]);
}

test "a producer that leaves has its last records delivered and its lane freed, and a refusal is remembered" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{ .lanes = 1 });
    defer a.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    const b = try host.participant(.{});
    try testing.expect(b.transport().canReach(&a.locator()));
    const c = try host.participant(.{});
    defer c.deinit();
    // The one lane is b's.
    try testing.expect(!c.transport().canReach(&a.locator()));
    try sendTo(b, a, "last words");
    b.deinit();
    try host.driveUntil(&r, Recorder.has(1));
    try testing.expectEqualSlices(u8, "last words", r.messages.items[0]);
    // Once its hang-up is seen, the lane is free for a newcomer...
    const Free = struct {
        fn f(t: *ShmemTransport) bool {
            return t.consumer.holderOf(0) == 0;
        }
    };
    try host.driveUntil(a, Free.f);
    const d = try host.participant(.{});
    defer d.deinit();
    try testing.expect(d.transport().canReach(&a.locator()));
    // ...but not for c, which keeps its answer while a lives.
    try testing.expect(!c.transport().canReach(&a.locator()));
}

test "a consumer that leaves is forgotten, and sends to it are lost" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{});
    const b = try host.participant(.{});
    defer b.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    const to_a = a.locator();
    try testing.expect(b.transport().canReach(&to_a));
    a.deinit();
    try host.driveUntil(b, noPeers);
    try testing.expectEqual(SendOutcome.dropped, try b.transport().sendGather(&to_a, &.{piece("anyone?")}));
    try testing.expectEqual(@as(u32, 0), b.full.load(.monotonic));
    try testing.expect(!b.transport().canReach(&to_a));
}

test "a lane holding something other than records gets its producer hung up on, and is kept from others" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{ .lanes = 1 });
    defer a.deinit();
    const b = try host.participant(.{});
    defer b.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    try testing.expect(b.transport().canReach(&a.locator()));
    {
        // b breaks its lane: a tail far beyond anything published.
        const p = b.peers.get(a.key).?;
        p.producer.tail = 1 << 30;
        p.producer.head = 1 << 30;
    }
    try sendTo(b, a, "garbage");
    try host.driveUntil(b, noPeers);
    try testing.expectEqual(@as(u32, 1), a.corrupt.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), r.count());
    try testing.expectEqual(b.key, a.consumer.holderOf(0));
    const c = try host.participant(.{});
    defer c.deinit();
    try testing.expect(!c.transport().canReach(&a.locator()));
}

test "a lane holding something other than records stays held, though its producer hung up before it was read" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{ .lanes = 1 });
    defer a.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    const b = try host.participant(.{});
    try testing.expect(b.transport().canReach(&a.locator()));
    const Greeted = struct {
        fn f(t: *ShmemTransport) bool {
            t.mu.lock();
            defer t.mu.unlock();
            return t.incoming.items.len == 1 and t.incoming.items[0].key != 0;
        }
    };
    try host.driveUntil(a, Greeted.f);
    // Not reading lanes meanwhile: b's hang-up is seen first.
    a.transport().unlisten(&a.locator(), r.handler());
    {
        const p = b.peers.get(a.key).?;
        p.producer.tail = 1 << 30;
        p.producer.head = 1 << 30;
    }
    try sendTo(b, a, "garbage");
    const b_key = b.key;
    b.deinit();
    const HungUp = struct {
        fn f(t: *ShmemTransport) bool {
            t.mu.lock();
            defer t.mu.unlock();
            return t.incoming.items.len == 0;
        }
    };
    try host.driveUntil(a, HungUp.f);
    try listenOn(a, &r);
    const Read = struct {
        fn f(t: *ShmemTransport) bool {
            return t.corrupt.load(.monotonic) == 1;
        }
    };
    try host.driveUntil(a, Read.f);
    try host.settle();
    try testing.expectEqual(b_key, a.consumer.holderOf(0));
    const c = try host.participant(.{});
    defer c.deinit();
    try testing.expect(!c.transport().canReach(&a.locator()));
}

test "a sweep frees lanes that dead producers hold without a connection, and keeps a live one's" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const a = try host.participant(.{ .lanes = 2 });
    defer a.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try listenOn(a, &r);
    const b = try host.participant(.{});
    defer b.deinit();
    // Lanes claimed with no connection, as when accepting one failed: one
    // by a key with no lock file (dead), one by b's (alive).
    const inbox = try inbox_mod.Inbox.attach(a.mapping.bytes);
    const dead = platform.randomKey();
    var p = inbox.claim(dead).?;
    _ = try p.publish(&.{piece("from the dead")});
    _ = inbox.claim(b.key).?;
    a.sweepNow();
    const Freed = struct {
        fn f(t: *ShmemTransport) bool {
            // The dead key claimed lane 0, the first free.
            return t.consumer.holderOf(0) == 0;
        }
    };
    try host.driveUntil(a, Freed.f);
    try host.settle();
    // What the dead producer published is delivered first.
    try testing.expectEqual(@as(usize, 1), r.count());
    try testing.expectEqual(@as(?u32, null), a.consumer.laneOf(dead));
    try testing.expect(a.consumer.laneOf(b.key) != null);
    const c = try host.participant(.{});
    defer c.deinit();
    try testing.expect(c.transport().canReach(&a.locator()));
}

test "the sweep forgets refused peers once they are gone, on the runtime's timers" {
    if (!supported) return error.SkipZigTest;
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const b = try host.participant(.{ .sweep_interval_ms = 10 });
    defer b.deinit();
    b.transport().attachRuntime(&host.poll.runtime);
    const nobody: Locator = .{ .shmem = .{ .host = b.host, .key = platform.randomKey(), .version = inbox_mod.version } };
    try testing.expect(!b.transport().canReach(&nobody));
    const Forgot = struct {
        fn f(t: *ShmemTransport) bool {
            t.mu.lock();
            defer t.mu.unlock();
            return t.refused.count() == 0;
        }
    };
    try host.driveUntil(b, Forgot.f);
}

test "listening needs a backend, and happens once at a time" {
    if (!supported) return error.SkipZigTest;
    var dir = try platform.TestDir.init();
    defer dir.deinit();
    var poll: ManualPoll = undefined;
    try poll.init(testing.allocator);
    defer poll.deinit();
    const t = try ShmemTransport.init(testing.allocator, .{ .directory = dir.dir.path() });
    defer t.deinit();
    var r: Recorder = .{};
    try testing.expectError(error.NoProgressBackend, listenOn(t, &r));
    try t.transport().attachBackend(poll.backend());
    try listenOn(t, &r);
    try testing.expectError(error.AlreadyListening, listenOn(t, &r));
    t.transport().unlisten(&t.locator(), r.handler());
    try listenOn(t, &r);
    try testing.expectError(error.InvalidConfig, ShmemTransport.init(testing.allocator, .{ .directory = dir.dir.path(), .lanes = 0 }));
}

test "with a runtime's thread servicing the inbox, a stream from two senders arrives whole and in order" {
    if (!supported) return error.SkipZigTest;
    const HostedPoll = @import("../../runtime/testing.zig").HostedPoll;
    const CondMutex = @import("../../util/mutex.zig").Mutex;
    const Condvar = @import("../../util/condvar.zig").Condvar;
    var dir = try platform.TestDir.init();
    defer dir.deinit();
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    // Enough to wrap each lane many times, and fill it now and then.
    const per_sender = 20_000;
    // Counts what the handler, on the runtime's thread, receives from each
    // sender, checking each arrives in order.
    const Counter = struct {
        mu: CondMutex = .{},
        cv: Condvar = .{},
        next: [2]u32 = .{ 0, 0 },
        senders: [2]Key = .{ 0, 0 },
        bad: bool = false,

        fn onReceive(ctx: *anyopaque, data: []const u8, src: Locator, _: iface.Channel) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mu.lock();
            defer self.mu.unlock();
            const i: usize = if (src.shmem.key == self.senders[0]) 0 else 1;
            if (data.len != 64 or std.mem.readInt(u32, data[0..4], .little) != self.next[i]) self.bad = true;
            self.next[i] += 1;
            self.cv.broadcast();
        }

        fn waitAll(self: *@This()) !void {
            self.mu.lock();
            defer self.mu.unlock();
            while (self.next[0] < per_sender or self.next[1] < per_sender) {
                self.cv.timedWaitNs(&self.mu, 10 * std.time.ns_per_s) catch return error.Timeout;
            }
        }
    };
    var counter: Counter = .{};
    const opts: Options = .{ .directory = dir.dir.path() };
    const a = try ShmemTransport.init(testing.allocator, opts);
    defer a.deinit();
    try a.transport().attachBackend(hp.backend());
    try a.transport().listen(&a.locator(), .{ .ctx = &counter, .on_receive = Counter.onReceive });
    var senders: [2]*ShmemTransport = undefined;
    for (&senders, 0..) |*s, i| {
        s.* = try ShmemTransport.init(testing.allocator, opts);
        counter.senders[i] = s.*.key;
        try s.*.transport().attachBackend(hp.backend());
        try testing.expect(s.*.transport().canReach(&a.locator()));
    }
    defer for (senders) |s| s.deinit();
    const Send = struct {
        /// Sends each message until its lane takes it, or the test fails.
        fn run(from: *ShmemTransport, to: Locator, stop: *const std.atomic.Value(bool)) void {
            var msg: [64]u8 = @splat(0xab);
            var n: u32 = 0;
            while (n < per_sender and !stop.load(.monotonic)) {
                std.mem.writeInt(u32, msg[0..4], n, .little);
                const full = from.full.load(.monotonic);
                _ = from.transport().sendGather(&to, &.{piece(&msg)}) catch unreachable;
                if (from.full.load(.monotonic) == full) n += 1 else std.Thread.yield() catch {};
            }
        }
    };
    var threads: [2]std.Thread = undefined;
    var started: usize = 0;
    var stop: std.atomic.Value(bool) = .init(false);
    defer for (threads[0..started]) |th| th.join();
    errdefer stop.store(true, .monotonic);
    for (&threads, senders) |*th, s| {
        th.* = try std.Thread.spawn(.{}, Send.run, .{ s, a.locator(), &stop });
        started += 1;
    }
    try counter.waitAll();
    try testing.expect(!counter.bad);
}

test "a transport deinitialized while a runtime's thread handles its peer's hang-up waits for it" {
    if (!supported) return error.SkipZigTest;
    const HostedPoll = @import("../../runtime/testing.zig").HostedPoll;
    var dir = try platform.TestDir.init();
    defer dir.deinit();
    var hp: HostedPoll = undefined;
    try hp.init(testing.allocator);
    defer hp.deinit();
    const opts: Options = .{ .directory = dir.dir.path(), .lanes = 1, .lane_bytes = inbox_mod.Config.min_lane_bytes };
    for (0..50) |k| {
        const a = try ShmemTransport.init(testing.allocator, opts);
        const b = ShmemTransport.init(testing.allocator, opts) catch |err| {
            a.deinit();
            return err;
        };
        defer b.deinit();
        try b.transport().attachBackend(hp.backend());
        try testing.expect(b.transport().canReach(&a.locator()));
        // b's thread sees the hang-up while, or before, this one tears b
        // down: by turns, at once and a moment later.
        a.deinit();
        if (k % 2 == 1) std.Thread.yield() catch {};
    }
}
