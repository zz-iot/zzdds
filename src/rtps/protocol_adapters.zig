//! ProtocolWriter / ProtocolReader adapters.
//!
//! Bridge the RTPS StatefulWriter/StatefulReader to the ProtocolWriter/Reader
//! vtable interfaces that the DCPS layer uses.  Each adapter is heap-allocated
//! and owns its RTPS state machine.
//!
//! Lifecycle:
//!   - `RtpsProtocolWriter.init(alloc, guid, transport, cache_depth, peer_reader_eid)`
//!     creates a StatefulWriter and wraps it.
//!   - `RtpsProtocolReader.init(alloc, guid, transport, reliable)`
//!     creates a StatefulReader and wraps it.
//!   - `deinit()` via the vtable frees both the state machine and the adapter.

const std = @import("std");
const protocol = @import("../protocol/interface.zig");
const writer_sm = @import("writer_sm.zig");
const reader_sm = @import("reader_sm.zig");
const history_mod = @import("history.zig");
const guid_mod = @import("guid.zig");
const trace_mod = @import("../trace.zig");
const time_mod = @import("../util/time.zig");
const runtime_mod = @import("../runtime/core.zig");
const submsg_mod = @import("message/submessage.zig");
const msg_builder = @import("message/builder.zig");
const sn_mod = @import("sequence_number.zig");
const EntityQuiesce = @import("../util/entity_quiesce.zig").EntityQuiesce;

pub const StatefulWriter = writer_sm.StatefulWriter;
pub const StatefulReader = reader_sm.StatefulReader;
pub const ReaderProxy = writer_sm.ReaderProxy;
pub const WriterProxy = reader_sm.WriterProxy;
pub const Guid = guid_mod.Guid;
pub const EntityId = guid_mod.EntityId;
pub const HistoryKind = history_mod.HistoryKind;
pub const ProtocolWriter = protocol.ProtocolWriter;
pub const ProtocolReader = protocol.ProtocolReader;
pub const MatchedReaderInfo = protocol.MatchedReaderInfo;
pub const MatchedWriterInfo = protocol.MatchedWriterInfo;

// ── RtpsProtocolWriter ────────────────────────────────────────────────────────

/// ProtocolWriter backed by a StatefulWriter.
pub const RtpsProtocolWriter = struct {
    alloc: std.mem.Allocator,
    writer: *StatefulWriter,

    /// Lets a caller keep this adapter (and the StatefulWriter it owns)
    /// alive across a window where participant.mu is unlocked around
    /// add_matched_reader's initial send -- see quiesce_acquire/release on
    /// protocol/interface.zig's Vtable and util/entity_quiesce.zig.
    quiesce: EntityQuiesce = .{},

    /// Set by `vtSetProtocolReadyCallback` when the registered callback's
    /// `ctx` (the owning DataWriterImpl) supplies quiesce hooks -- pins
    /// `ctx` alive until `reallyDeinit` below, so a receive-thread dispatch
    /// that resolved this adapter (protected by `quiesce` above) can also
    /// safely resolve `ctx` even after participant.mu has been released.
    /// See protocol/interface.zig's ProtocolReadyCallback doc comment.
    ready_pin: ?struct { ctx: *anyopaque, release: *const fn (*anyopaque) void } = null,

    /// Set once by `vtSetReaderMatchCallback`, before any reader can match;
    /// guarded by `self.writer.mu`, as RtpsProtocolReader's writer_match_cb.
    reader_match_cb: ?protocol.ReaderMatchCallback = null,

    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        guid: Guid,
        transport: writer_sm.Transport,
        cache_kind: HistoryKind,
        cache_depth: u32,
        peer_reader_eid: EntityId,
        frag_size: u16,
        replay_on_match: bool,
    ) !*Self {
        const w = try StatefulWriter.init(alloc, guid, transport, cache_kind, cache_depth, peer_reader_eid, frag_size, replay_on_match);
        errdefer w.deinit();
        const self = try alloc.create(Self);
        self.* = .{ .alloc = alloc, .writer = w };
        return self;
    }

    pub fn deinit(self: *Self) void {
        // Before anything removes its readers, which would look like their
        // acknowledgments to a wait on them.
        self.writer.closeAckWaits();
        self.writer.closeWrites();
        // Now, while the owner's runtime and transport are alive: an
        // outstanding write loan can hold this writer past its participant,
        // and the teardown below then touches neither.
        self.writer.stopHeartbeat();
        self.quiesce.beginTeardown(self, reallyDeinit);
    }

    fn reallyDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.deinit();
        if (self.ready_pin) |pin| pin.release(pin.ctx);
        self.alloc.destroy(self);
    }

    fn vtQuiesceAcquire(ctx: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.quiesce.acquire();
    }

    fn vtQuiesceRelease(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.quiesce.release(self, reallyDeinit);
    }

    pub fn setTracer(self: *Self, t: trace_mod.Tracer) void {
        self.writer.setTracer(t);
    }

    pub fn setLifespan(self: *Self, ls: ?time_mod.RtpsDuration) void {
        self.writer.setLifespan(ls);
    }

    /// See `StatefulWriter.setLender`. Call before any write or match.
    pub fn setLender(self: *Self, l: history_mod.Lender) void {
        self.writer.setLender(l);
    }

    /// See `StatefulWriter.drop_acked`. Call before any reader matches.
    pub fn setDropAcked(self: *Self, drop: bool) void {
        self.writer.drop_acked = drop;
    }

    pub fn attachRuntime(self: *Self, rt: *runtime_mod.Runtime) void {
        self.writer.attachRuntime(rt);
    }

    pub fn setKeyed(self: *Self, keyed: bool) void {
        self.writer.setKeyed(keyed);
    }

    pub fn toProtocolWriter(self: *Self) ProtocolWriter {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ProtocolWriter.Vtable{
        .write = vtWrite,
        .add_matched_reader = vtAddMatchedReader,
        .remove_matched_reader = vtRemoveMatchedReader,
        .remove_matched_reader_deferred = vtRemoveMatchedReaderDeferred,
        .matched_reader_count = vtMatchedReaderCount,
        .list_matched_readers = vtListMatchedReaders,
        .handle_ack_nack = vtHandleAckNack,
        .handle_nack_frag = vtHandleNackFrag,
        .all_acked = vtAllAcked,
        .begin_ack_wait = vtBeginAckWait,
        .end_ack_wait = vtEndAckWait,
        .cache_len = vtCacheLen,
        .set_write_limits = vtSetWriteLimits,
        .admit_write = vtAdmitWrite,
        .write_admitted = vtWriteAdmitted,
        .loan_payload = vtLoanPayload,
        .return_payload = vtReturnPayload,
        .release_admission = vtReleaseAdmission,
        .begin_coherent_set = vtBeginCoherentSet,
        .coherent_window_count = vtCoherentWindowCount,
        .end_coherent_set = vtEndCoherentSet,
        .take_eoc_proxy_infos = vtTakeEOCProxyInfos,
        .send_combined_eoc_data = vtSendCombinedEOCData,
        .flush_group_eoc_hb_only = vtFlushGroupEOCHBOnly,
        .deinit = vtDeinit,
        .set_protocol_ready_callback = vtSetProtocolReadyCallback,
        .set_reader_match_callback = vtSetReaderMatchCallback,
        .quiesce_acquire = vtQuiesceAcquire,
        .quiesce_release = vtQuiesceRelease,
        .send_liveliness_heartbeat = vtSendLivelinessHeartbeat,
    };

    fn vtSendLivelinessHeartbeat(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.sendLivelinessHeartbeat();
    }

    fn vtWrite(
        ctx: *anyopaque,
        kind: history_mod.ChangeKind,
        source_timestamp: history_mod.RtpsTimestamp,
        instance_handle: history_mod.InstanceHandle,
        key_hash: [16]u8,
        data: []const u8,
    ) anyerror!history_mod.SequenceNumber {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.write(kind, source_timestamp, instance_handle, key_hash, data);
    }

    fn vtAddMatchedReader(ctx: *anyopaque, info: *const MatchedReaderInfo) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var proxy = try ReaderProxy.init(
            self.alloc,
            info.guid,
            info.unicast_locators,
            info.multicast_locators,
            info.expects_inline_qos,
            info.reliability == .reliable,
        );
        errdefer proxy.deinit(self.alloc);
        proxy.wants_replay = info.durability_kind != 0;
        proxy.needs_pid_coherent_set_marker = info.needs_pid_coherent_set_marker;
        self.writer.mu.lock();
        const cb = self.reader_match_cb;
        self.writer.mu.unlock();
        var commit: ReaderCommit = .{ .info = info, .cb = cb };
        const result = try self.writer.addOrRefreshMatchedReaderWith(proxy, .{
            .ctx = &commit,
            .is_current = ReaderCommit.isCurrent,
            .install = ReaderCommit.install,
        });
        return result == .added;
    }

    /// A reader match's MatchCommit: whether its discovery generation is
    /// still current, and the DataWriter's matched status.
    const ReaderCommit = struct {
        info: *const MatchedReaderInfo,
        cb: ?protocol.ReaderMatchCallback,

        fn isCurrent(ctx: *anyopaque) bool {
            const c: *ReaderCommit = @ptrCast(@alignCast(ctx));
            const currency = c.info.currency orelse return true;
            return currency.check(c.info.guid);
        }

        fn install(ctx: *anyopaque, is_new: bool) void {
            const c: *ReaderCommit = @ptrCast(@alignCast(ctx));
            if (c.cb) |cb| cb.on_reader_matching(cb.ctx, c.info.guid, c.info.handle, is_new);
        }
    };

    fn readerUnmatchCommit(self: *Self) ?writer_sm.UnmatchCommit {
        self.writer.mu.lock();
        defer self.writer.mu.unlock();
        const cb = self.reader_match_cb orelse return null;
        return .{ .ctx = cb.ctx, .remove = cb.on_reader_unmatching };
    }

    fn vtSetReaderMatchCallback(ctx: *anyopaque, cb: protocol.ReaderMatchCallback) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.mu.lock();
        defer self.writer.mu.unlock();
        self.reader_match_cb = cb;
    }

    fn vtAllAcked(ctx: *anyopaque, target_sn: history_mod.SequenceNumber) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.allProxiesAcked(target_sn);
    }

    fn vtBeginAckWait(ctx: *anyopaque, cap: *protocol.ack_wait.Capture) error{OutOfMemory}!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.beginAckWait(cap);
    }

    fn vtEndAckWait(ctx: *anyopaque, cap: *protocol.ack_wait.Capture) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.endAckWait(cap);
    }

    fn vtSetWriteLimits(ctx: *anyopaque, limits: protocol.WriteLimits) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.setWriteLimits(limits);
    }

    fn vtAdmitWrite(ctx: *anyopaque, adm: *protocol.WriteAdmission, may_block: bool, timeout_ns: ?i64) error{ Timeout, OutOfResources, Closed }!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.admitWrite(adm, may_block, timeout_ns);
    }

    fn vtWriteAdmitted(
        ctx: *anyopaque,
        adm: *protocol.WriteAdmission,
        kind: history_mod.ChangeKind,
        source_timestamp: history_mod.RtpsTimestamp,
        key_hash: [16]u8,
        payload: history_mod.Payload,
    ) anyerror!history_mod.SequenceNumber {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.writeAdmitted(adm, kind, source_timestamp, key_hash, payload);
    }

    fn vtLoanPayload(ctx: *anyopaque, size: usize) error{ OutOfMemory, OutOfResources }!history_mod.PayloadLoan {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.loanPayload(size);
    }

    fn vtReturnPayload(ctx: *anyopaque, buf: history_mod.PayloadLoan) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.returnPayload(buf);
    }

    fn vtReleaseAdmission(ctx: *anyopaque, adm: *protocol.WriteAdmission) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.releaseAdmission(adm);
    }

    fn vtRemoveMatchedReader(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (self.writer.removeMatchedReaderDeferred(guid, self.readerUnmatchCommit()).ready) |d| d.fn_ptr(d.ctx, guid, false);
    }

    fn vtRemoveMatchedReaderDeferred(ctx: *anyopaque, guid: Guid) ?protocol.ProtocolReadyCallback {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const d = self.writer.removeMatchedReaderDeferred(guid, self.readerUnmatchCommit()).ready orelse return null;
        return .{ .ctx = d.ctx, .on_ready = d.fn_ptr };
    }

    fn vtMatchedReaderCount(ctx: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.mu.lock();
        defer self.writer.mu.unlock();
        return self.writer.reader_proxies.items.len;
    }

    fn vtListMatchedReaders(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(Guid),
    ) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.mu.lock();
        defer self.writer.mu.unlock();
        for (self.writer.reader_proxies.items) |*rp| {
            try out.append(alloc, rp.guid);
        }
    }

    fn vtHandleAckNack(
        ctx: *anyopaque,
        reader_guid: Guid,
        highest_sn: history_mod.SequenceNumber,
        nack_set: submsg_mod.SequenceNumberSet,
        count: i32,
        is_final: bool,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.handleAckNack(reader_guid, highest_sn, nack_set, count, is_final);
    }

    fn vtHandleNackFrag(
        ctx: *anyopaque,
        reader_guid: Guid,
        writer_sn: history_mod.SequenceNumber,
        frag_set: submsg_mod.FragmentNumberSet,
        count: i32,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.handleNackFrag(reader_guid, writer_sn, frag_set, count);
    }

    fn vtCacheLen(ctx: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.mu.lock();
        defer self.writer.mu.unlock();
        return self.writer.cache.len();
    }

    fn vtBeginCoherentSet(ctx: *anyopaque, is_coherent_window: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.beginCoherentSet(is_coherent_window);
    }

    fn vtCoherentWindowCount(ctx: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.writer.coherentWindowPendingCount();
    }

    fn vtEndCoherentSet(ctx: *anyopaque, mode: protocol.CoherentFlushMode, resuspend: bool, publisher_gsn: ?*i64, group_set: ?protocol.GroupCoherentSet, defer_eoc: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.endCoherentSet(mode, resuspend, publisher_gsn, group_set, defer_eoc);
    }

    fn vtTakeEOCProxyInfos(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(protocol.EOCProxyInfo),
    ) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.writer.mu.lock();
        defer self.writer.mu.unlock();
        const eoc_sn = self.writer.pending_eoc_sn orelse return;
        // flushGroupEOCHBOnly() clears pending_eoc_sn after the combined send.
        const group = for (self.writer.end_markers.items) |m| {
            if (m.sn == eoc_sn) break m.group;
        } else null;
        for (self.writer.reader_proxies.items) |*rp| {
            // A held proxy gets the retained marker from its resume.
            if (rp.suppress_live_data or rp.unsent_from_sn != null) continue;
            if (StatefulWriter.deferToSenderLocked(rp, eoc_sn)) continue;
            for (rp.effectiveLocators()) |loc| {
                try out.append(alloc, .{
                    .locator = loc,
                    .reader_guid = rp.guid,
                    .reader_match_id = rp.match_id,
                    .writer_guid = self.writer.guid,
                    .eoc_sn = eoc_sn,
                    .group = group,
                    .needs_pid_coherent_set_marker = rp.needs_pid_coherent_set_marker,
                });
            }
        }
    }

    fn vtSendCombinedEOCData(
        ctx: *anyopaque,
        infos: [*]protocol.EOCProxyInfo,
        count: usize,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const infos_slice = infos[0..count];
        if (infos_slice.len == 0) return;

        self.writer.mu.lock();
        defer self.writer.mu.unlock();

        var scratch: [msg_builder.SCRATCH_SIZE]u8 = undefined;

        // Group by (locator, destination participant prefix). O(n²) is fine for
        // small n (typically writer_count × reader_proxy_count ≤ ~10).
        // No cap: check whether this (locator, prefix) pair was already sent
        // in a prior iteration rather than tracking via a fixed-size bitset.
        for (infos_slice, 0..) |entry0, i| {
            // Skip if a previous group already covered this (locator, prefix).
            var handled = false;
            for (infos_slice[0..i]) |prev| {
                if (prev.locator.eql(entry0.locator) and
                    prev.reader_guid.prefix.eql(entry0.reader_guid.prefix))
                {
                    handled = true;
                    break;
                }
            }
            if (handled) continue;
            var b = msg_builder.MessageBuilder.init(&scratch, self.writer.guid.prefix);
            b.addInfoDst(entry0.reader_guid.prefix);
            var batch_count: usize = 0;
            var batch_blocked = false;
            var idx: usize = 0;
            while (idx < infos_slice.len) {
                const entry = infos_slice[idx];
                if (!entry.locator.eql(entry0.locator) or
                    !entry.reader_guid.prefix.eql(entry0.reader_guid.prefix))
                {
                    idx += 1;
                    continue;
                }
                // first_sn/last_sn aren't carried in EOCProxyInfo: these zeros are
                // placeholders, fine only while dataParams doesn't read them.
                const marker = writer_sm.EndMarker{ .sn = entry.eoc_sn, .first_sn = 0, .last_sn = 0, .group = entry.group };
                const params = marker.dataParams(entry.reader_guid.entity_id, entry.writer_guid.entity_id, entry.needs_pid_coherent_set_marker);
                const saved_pos = b.scratch.pos;
                const saved_ended = b.scratch.ended;
                const saved_io_count = b.io_count;
                const saved_last_len: usize = if (saved_io_count > 0) b.ios[saved_io_count - 1].len else 0;
                b.addData(params, &.{});
                if (b.overflowed or b.scratch.overflowed) {
                    if (batch_count > 0) {
                        // Roll back the marker that exceeded scratch, flush what fits,
                        // and start a fresh RTPS message for the remaining markers.
                        b.scratch.pos = saved_pos;
                        b.scratch.ended = saved_ended;
                        b.scratch.overflowed = false;
                        b.overflowed = false;
                        b.io_count = saved_io_count;
                        if (saved_io_count > 0) b.ios[saved_io_count - 1].len = saved_last_len;
                        if (b.checkedIovecs()) |ios| {
                            const outcome = self.writer.transport.sendGather(&entry0.locator, ios) catch .completed;
                            if (outcome == .would_block) batch_blocked = true;
                        } else |_| {
                            batch_blocked = true;
                        }
                        b = msg_builder.MessageBuilder.init(&scratch, self.writer.guid.prefix);
                        b.addInfoDst(entry0.reader_guid.prefix);
                        batch_count = 0;
                        continue;
                    }
                    batch_blocked = true;
                    break;
                }
                batch_count += 1;
                idx += 1;
            }
            if (batch_count > 0 and !batch_blocked) {
                if (b.checkedIovecs()) |ios| {
                    const outcome = self.writer.transport.sendGather(&entry0.locator, ios) catch .completed;
                    if (outcome == .would_block) batch_blocked = true;
                } else |_| {
                    batch_blocked = true;
                }
            }
            if (batch_blocked) for (infos_slice) |*entry| {
                if (entry.locator.eql(entry0.locator) and entry.reader_guid.prefix.eql(entry0.reader_guid.prefix))
                    entry.blocked = true;
            };
        }
    }

    fn vtFlushGroupEOCHBOnly(ctx: *anyopaque, infos: [*]const protocol.EOCProxyInfo, count: usize) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var unsent: std.ArrayListUnmanaged(writer_sm.ReaderMatch) = .empty;
        defer unsent.deinit(self.alloc);
        // On OOM none is held: a best-effort reader whose marker would block
        // loses it, as without a runtime.
        unsentReaders(self.alloc, infos[0..count], self.writer.guid, &unsent) catch unsent.clearRetainingCapacity();
        self.writer.flushGroupEOCHBOnly(unsent.items);
    }

    /// The matches of the readers of `writer_guid` in `infos` that none of
    /// their entries reached: each blocked on every locator.
    fn unsentReaders(alloc: std.mem.Allocator, infos: []const protocol.EOCProxyInfo, writer_guid: Guid, out: *std.ArrayListUnmanaged(writer_sm.ReaderMatch)) !void {
        for (infos, 0..) |entry, i| {
            if (!entry.writer_guid.eql(writer_guid)) continue;
            const seen = for (infos[0..i]) |prev| {
                if (prev.writer_guid.eql(writer_guid) and prev.reader_guid.eql(entry.reader_guid)) break true;
            } else false;
            if (seen) continue;
            const reached = for (infos[i..]) |other| {
                if (other.writer_guid.eql(writer_guid) and other.reader_guid.eql(entry.reader_guid) and !other.blocked) break true;
            } else false;
            if (!reached) try out.append(alloc, .{ .guid = entry.reader_guid, .id = entry.reader_match_id });
        }
    }

    fn vtDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    fn vtSetProtocolReadyCallback(ctx: *anyopaque, cb: protocol.ProtocolReadyCallback) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (cb.quiesce_acquire) |acquire| {
            if (acquire(cb.ctx)) self.ready_pin = .{ .ctx = cb.ctx, .release = cb.quiesce_release.? };
        }
        self.writer.setProtocolReadyCallback(cb.ctx, cb.on_ready);
    }
};

// ── RtpsProtocolReader ────────────────────────────────────────────────────────

/// ProtocolReader backed by a StatefulReader.
pub const RtpsProtocolReader = struct {
    alloc: std.mem.Allocator,
    reader: *StatefulReader,
    writer_match_cb: ?protocol.WriterMatchCallback = null,

    /// Lets a caller keep this adapter (and the StatefulReader it owns)
    /// alive across a window where participant.mu is unlocked around
    /// add_matched_writer's initial send -- see quiesce_acquire/release on
    /// protocol/interface.zig's Vtable and util/entity_quiesce.zig.
    quiesce: EntityQuiesce = .{},

    /// See RtpsProtocolWriter's matching field's doc comment.
    ready_pin: ?struct { ctx: *anyopaque, release: *const fn (*anyopaque) void } = null,
    /// The same pin for the data callback's `ctx` (see
    /// protocol.DataCallback.quiesce_acquire).
    data_pin: ?struct { ctx: *anyopaque, release: *const fn (*anyopaque) void } = null,

    const Self = @This();

    pub fn init(
        alloc: std.mem.Allocator,
        guid: Guid,
        transport: reader_sm.Transport,
        reliable: bool,
    ) !*Self {
        const r = try StatefulReader.init(alloc, guid, transport, reliable);
        errdefer r.deinit();
        const self = try alloc.create(Self);
        self.* = .{ .alloc = alloc, .reader = r };
        return self;
    }

    pub fn deinit(self: *Self) void {
        // Before anything removes its writers, which would fail a wait on
        // them rather than end it as the reader's close.
        self.reader.closeHistoryWaits();
        self.quiesce.beginTeardown(self, reallyDeinit);
    }

    fn reallyDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.deinit();
        if (self.ready_pin) |pin| pin.release(pin.ctx);
        if (self.data_pin) |pin| pin.release(pin.ctx);
        self.alloc.destroy(self);
    }

    fn vtQuiesceAcquire(ctx: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.quiesce.acquire();
    }

    fn vtQuiesceRelease(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.quiesce.release(self, reallyDeinit);
    }

    pub fn setTracer(self: *Self, t: trace_mod.Tracer) void {
        self.reader.setTracer(t);
    }

    pub fn toProtocolReader(self: *Self) ProtocolReader {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = ProtocolReader.Vtable{
        .set_data_callback = vtSetDataCallback,
        .set_writer_match_callback = vtSetWriterMatchCallback,
        .add_matched_writer = vtAddMatchedWriter,
        .remove_matched_writer = vtRemoveMatchedWriter,
        .remove_matched_writer_deferred = vtRemoveMatchedWriterDeferred,
        .matched_writer_count = vtMatchedWriterCount,
        .list_matched_writers = vtListMatchedWriters,
        .handle_incoming_change = vtHandleIncomingChange,
        .handle_heartbeat = vtHandleHeartbeat,
        .handle_data_frag = vtHandleDataFrag,
        .handle_heartbeat_frag = vtHandleHeartbeatFrag,
        .handle_gap = vtHandleGap,
        .begin_history_wait = vtBeginHistoryWait,
        .end_history_wait = vtEndHistoryWait,
        .deinit = vtDeinit,
        .quiesce_acquire = vtQuiesceAcquire,
        .quiesce_release = vtQuiesceRelease,
        .set_protocol_ready_callback = vtSetProtocolReadyCallback,
    };

    fn vtSetProtocolReadyCallback(ctx: *anyopaque, cb: protocol.ProtocolReadyCallback) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (cb.quiesce_acquire) |acquire| {
            if (acquire(cb.ctx)) self.ready_pin = .{ .ctx = cb.ctx, .release = cb.quiesce_release.? };
        }
        self.reader.setProtocolReadyCallback(cb.ctx, cb.on_ready);
    }

    fn vtSetDataCallback(ctx: *anyopaque, cb: protocol.DataCallback) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (self.data_pin) |pin| pin.release(pin.ctx);
        self.data_pin = null;
        if (cb.quiesce_acquire) |acquire| {
            if (acquire(cb.ctx)) self.data_pin = .{ .ctx = cb.ctx, .release = cb.quiesce_release.? };
        }
        self.reader.setCallback(.{
            .ctx = cb.ctx,
            .on_data = cb.on_data,
            .on_sample_lost = cb.on_sample_lost,
            .on_eoc = cb.on_eoc,
            .on_flush = cb.on_flush,
        });
    }

    /// `writer_match_cb` is written here (once, from `DataReaderImpl.init`, before
    /// the reader is otherwise reachable) and read from `vtAddMatchedWriter`/
    /// `vtRemoveMatchedWriter`, which run on the RTPS receive thread and can race
    /// that initial write in practice — SEDP re-discovery of an already-known
    /// remote writer can fire `addMatchedWriter` concurrently with a *different*
    /// reader still being constructed on the same participant. Guard the field
    /// with `self.reader.mu` (already the lock protecting `writer_proxies`, and
    /// already taken by this same adapter in `vtMatchedWriterCount`/
    /// `vtListMatchedWriters`) rather than adding a new lock. The callback itself
    /// is snapshotted under the lock and invoked after unlocking, matching
    /// `vtMatchedWriterCount`'s existing snapshot-then-release shape — never
    /// held during arbitrary listener code, which avoids opening a new lock-order
    /// dependency against `DataReaderImpl.mu` (taken inside the callback).
    fn vtSetWriterMatchCallback(ctx: *anyopaque, cb: protocol.WriterMatchCallback) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.mu.lock();
        defer self.reader.mu.unlock();
        self.writer_match_cb = cb;
    }

    fn vtAddMatchedWriter(ctx: *anyopaque, info: *const MatchedWriterInfo) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var proxy = try WriterProxy.init(
            self.alloc,
            info.guid,
            info.unicast_locators,
            info.multicast_locators,
            info.reliability == .reliable,
        );
        errdefer proxy.deinit(self.alloc);
        // Mark the proxy as awaiting history delivery when the remote writer offers
        // TRANSIENT_LOCAL (or stronger) history with RELIABLE reliability.
        proxy.history_established = !info.history_expected;
        self.reader.mu.lock();
        const cb = self.writer_match_cb;
        self.reader.mu.unlock();
        var commit: WriterCommit = .{ .info = info, .cb = cb };
        const result = try self.reader.addOrRefreshMatchedWriterWith(proxy, if (info.prematch) |*pm| pm else null, .{
            .ctx = &commit,
            .is_current = WriterCommit.isCurrent,
            .install = WriterCommit.install,
        });
        if (result == .superseded) return false;
        // on_writer_matched first (DDS spec: subscription_matched precedes liveliness_changed),
        // then on_writer_alive — a newly matched writer is alive by definition.
        // Both fire only after addMatchedWriter succeeds so no callback leaks on OOM.
        if (cb) |c| {
            c.on_writer_matched(c.ctx, info);
            if (c.on_writer_alive) |f| f(c.ctx, info.guid, .data);
        }
        return result == .added;
    }

    /// A writer match's MatchCommit: whether its discovery generation is
    /// still current, and the DataReader's per-writer state.
    const WriterCommit = struct {
        info: *const MatchedWriterInfo,
        cb: ?protocol.WriterMatchCallback,

        fn isCurrent(ctx: *anyopaque) bool {
            const c: *WriterCommit = @ptrCast(@alignCast(ctx));
            const currency = c.info.currency orelse return true;
            return currency.check(c.info.guid);
        }

        fn install(ctx: *anyopaque, is_new: bool) void {
            const c: *WriterCommit = @ptrCast(@alignCast(ctx));
            if (c.cb) |cb| if (cb.on_writer_matching) |f| f(cb.ctx, c.info, is_new);
        }
    };

    /// Removes `guid`'s proxy and, in the same critical section, the
    /// DataReader's state for it.
    fn removeWriter(self: *Self, guid: Guid) struct { removed: reader_sm.StatefulReader.Removed, cb: ?protocol.WriterMatchCallback } {
        self.reader.mu.lock();
        const cb = self.writer_match_cb;
        self.reader.mu.unlock();
        const unmatch: ?writer_sm.UnmatchCommit = if (cb) |c|
            if (c.on_writer_unmatching) |f| .{ .ctx = c.ctx, .remove = f } else null
        else
            null;
        return .{ .removed = self.reader.removeMatchedWriterDeferred(guid, unmatch), .cb = cb };
    }

    fn vtRemoveMatchedWriter(ctx: *anyopaque, guid: Guid) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const r = self.removeWriter(guid);
        if (r.removed.lost) |l| l.fn_ptr(l.ctx, l.count);
        if (r.removed.ready) |d| d.fn_ptr(d.ctx, guid, false);
        if (r.removed.removed) if (r.cb) |c| c.on_writer_unmatched(c.ctx, guid);
    }

    fn vtRemoveMatchedWriterDeferred(ctx: *anyopaque, guid: Guid) protocol.DeferredUnmatchCallbacks {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const r = self.removeWriter(guid);
        // on_writer_unmatched (DataReaderImpl.onWriterUnmatchedCb) can dispatch
        // on_data_available for the NOT_ALIVE_NO_WRITERS samples the removal
        // synthesized, reaching arbitrary application listener code
        // (confirmed: PR #90 review) -- just as unsafe to fire under an
        // external lock as on_reliable_writer_ready, so this returns both
        // instead of firing either.
        var result: protocol.DeferredUnmatchCallbacks = .{};
        if (r.removed.ready) |d| result.ready = .{ .ctx = d.ctx, .on_ready = d.fn_ptr };
        if (r.removed.lost) |l| result.lost = .{ .ctx = l.ctx, .on_lost = l.fn_ptr, .count = l.count };
        if (r.removed.removed) if (r.cb) |c| {
            result.unmatched_ctx = c.ctx;
            result.unmatched_fn = c.on_writer_unmatched;
        };
        return result;
    }

    fn vtMatchedWriterCount(ctx: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.mu.lock();
        defer self.reader.mu.unlock();
        return self.reader.writer_proxies.items.len;
    }

    fn vtListMatchedWriters(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(Guid),
    ) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.mu.lock();
        defer self.reader.mu.unlock();
        for (self.reader.writer_proxies.items) |*wp| {
            try out.append(alloc, wp.guid);
        }
    }

    /// Deliver a DATA submessage from the RTPS message dispatcher.
    /// `payload` is valid for the call: the reader keeps a handle to it.
    fn vtHandleIncomingChange(
        ctx: *anyopaque,
        writer_guid: Guid,
        sn: history_mod.SequenceNumber,
        source_timestamp: history_mod.RtpsTimestamp,
        key_hash: [16]u8,
        payload: history_mod.PayloadRef,
        kind: history_mod.ChangeKind,
        coherent_set_sn: ?history_mod.SequenceNumber,
        group_seq_num: ?history_mod.SequenceNumber,
        group_coherent_sn: ?history_mod.SequenceNumber,
        lifespan_ns: ?i64,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const change = history_mod.CacheChange{
            .kind = kind,
            .writer_guid = writer_guid,
            .sequence_number = sn,
            .source_timestamp = source_timestamp,
            .instance_handle = history_mod.INSTANCE_HANDLE_NIL,
            .key_hash = key_hash,
            .data = payload.bytes,
            .owner = payload.owner,
            .coherent_set_sn = coherent_set_sn,
            .group_seq_num = group_seq_num,
            .group_coherent_sn = group_coherent_sn,
            .inline_lifespan_ns = lifespan_ns,
        };
        // Signal liveliness only for writers already matched: data from a writer
        // not matched yet is held by the participant until it is (see
        // rtps/unmatched_cache.zig).
        if (self.reader.isWriterMatched(writer_guid)) {
            if (self.writer_match_cb) |cb| {
                if (cb.on_writer_alive) |f| f(cb.ctx, writer_guid, .data);
            }
        }
        // handleData keeps a handle: a copy only of a borrowed payload.
        self.reader.handleData(writer_guid, change) catch {};
    }

    fn vtHandleHeartbeat(
        ctx: *anyopaque,
        writer_guid: Guid,
        reader_id: EntityId,
        first_sn: history_mod.SequenceNumber,
        last_sn: history_mod.SequenceNumber,
        count: i32,
        final: bool,
        liveliness: bool,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        // A heartbeat proves the writer's *process* is alive, but only signal
        // DCPS if the writer is already matched — unmatched senders should not
        // inject liveliness. Tagged `.heartbeat`, not `.data`: reader.zig's
        // onWriterAliveCb decides whether routine RELIABLE-protocol keepalive
        // traffic like this is actually a valid liveliness assertion for the
        // matched writer's own QoS kind (only AUTOMATIC; MANUAL_BY_TOPIC/
        // PARTICIPANT require a real write()/assert_liveliness(), which arrives
        // via vtHandleData's `.data` tag instead) -- see AliveEvidence's doc
        // comment. Previously untagged, this meant a RELIABLE writer's own
        // background heartbeat thread silently kept any MANUAL_BY_* writer
        // "alive" forever regardless of app behavior, since heartbeats are
        // sent on a fixed schedule independent of write()/assert_liveliness()
        // activity -- the lease could never actually expire. Found building
        // zzdds-examples' `presence` example.
        //
        // `liveliness` (RTPS Heartbeat LIVELINESS flag, §8.3.7.5) distinguishes
        // an on-demand MANUAL_BY_TOPIC assert_liveliness() Heartbeat from a
        // routine one -- tagged `.manual_heartbeat` instead of `.heartbeat` so
        // reader.zig treats it as valid evidence for MANUAL_BY_TOPIC (not
        // AUTOMATIC) writers, per RTPS §8.7.2.2.3.
        if (self.reader.isWriterMatched(writer_guid)) {
            if (self.writer_match_cb) |cb| {
                if (cb.on_writer_alive) |f| f(cb.ctx, writer_guid, if (liveliness) .manual_heartbeat else .heartbeat);
            }
        }
        self.reader.handleHeartbeat(writer_guid, reader_id, first_sn, last_sn, count, final);
    }

    fn vtHandleDataFrag(
        ctx: *anyopaque,
        writer_guid: Guid,
        source_timestamp: protocol.RtpsTimestamp,
        df: submsg_mod.DataFragSubmessage,
        hashers: protocol.KeyHashers,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        // A fragment of a sample is evidence of its write, as a DATA is
        // (vtHandleIncomingChange).
        if (self.reader.isWriterMatched(writer_guid)) {
            if (self.writer_match_cb) |cb| {
                if (cb.on_writer_alive) |f| f(cb.ctx, writer_guid, .data);
            }
        }
        self.reader.handleDataFragHashed(writer_guid, source_timestamp, df, hashers) catch {};
    }

    fn vtHandleHeartbeatFrag(
        ctx: *anyopaque,
        writer_guid: Guid,
        writer_sn: history_mod.SequenceNumber,
        last_frag_num: u32,
        count: i32,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.handleHeartbeatFrag(writer_guid, writer_sn, last_frag_num, count);
    }

    fn vtHandleGap(
        ctx: *anyopaque,
        writer_guid: Guid,
        gap_start: history_mod.SequenceNumber,
        gap_list: submsg_mod.SequenceNumberSet,
    ) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.handleGap(writer_guid, gap_start, gap_list);
    }

    fn vtBeginHistoryWait(ctx: *anyopaque, cap: *protocol.history_wait.Capture) error{OutOfMemory}!void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        return self.reader.beginHistoryWait(cap);
    }

    fn vtEndHistoryWait(ctx: *anyopaque, cap: *protocol.history_wait.Capture) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.reader.endHistoryWait(cap);
    }

    fn vtDeinit(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deinit();
    }
};

test "RtpsProtocolReader: on_writer_matching installs with the proxy, and a superseded match installs nothing" {
    // A writer's samples can arrive as soon as its proxy exists, and the DCPS
    // reader needs the writer's ownership strength to arbitrate them, so its
    // state is installed in the same critical section as the proxy. A match
    // whose discovery generation is no longer current makes neither.
    const testing = std.testing;
    var null_ctx: u8 = 0;
    const transport = reader_sm.Transport{ .ctx = &null_ctx, .vtable = &reader_sm.test_null_vtable };
    const reader_guid = Guid{ .prefix = .{ .bytes = @as([12]u8, @splat(0x11)) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 } };
    const writer_guid = Guid{ .prefix = .{ .bytes = @as([12]u8, @splat(0x22)) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };

    const adapter = try RtpsProtocolReader.init(testing.allocator, reader_guid, transport, true);
    defer adapter.deinit();

    const Seen = struct {
        adapter: *RtpsProtocolReader,
        current: bool = false,
        matching: usize = 0,
        matched: usize = 0,
        is_new: ?bool = null,
        proxies_when_matching: ?usize = null,
        fn isCurrent(ctx: *anyopaque, _: Guid, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.current;
        }
        fn onMatching(ctx: *anyopaque, _: *const MatchedWriterInfo, is_new: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.matching += 1;
            self.is_new = is_new;
            // Under the reader's lock already.
            self.proxies_when_matching = self.adapter.reader.writer_proxies.items.len;
        }
        fn onMatched(ctx: *anyopaque, _: *const MatchedWriterInfo) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.matched += 1;
        }
        fn unmatched(_: *anyopaque, _: Guid) void {}
    };
    var seen = Seen{ .adapter = adapter };
    adapter.toProtocolReader().setWriterMatchCallback(.{
        .ctx = &seen,
        .on_writer_matching = Seen.onMatching,
        .on_writer_matched = Seen.onMatched,
        .on_writer_unmatched = Seen.unmatched,
    });

    const info = MatchedWriterInfo{
        .guid = writer_guid,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .reliable,
        .ownership_strength = 4,
        .currency = .{ .ctx = &seen, .generation = 1, .is_current = Seen.isCurrent },
    };
    try testing.expect(!try adapter.toProtocolReader().addMatchedWriter(&info));
    try testing.expectEqual(@as(usize, 0), adapter.toProtocolReader().matchedWriterCount());
    try testing.expectEqual(@as(usize, 0), seen.matching);
    try testing.expectEqual(@as(usize, 0), seen.matched);

    seen.current = true;
    try testing.expect(try adapter.toProtocolReader().addMatchedWriter(&info));
    try testing.expectEqual(@as(usize, 1), seen.matching);
    try testing.expectEqual(@as(?bool, true), seen.is_new);
    try testing.expectEqual(@as(?usize, 1), seen.proxies_when_matching);
    try testing.expectEqual(@as(usize, 1), seen.matched);

    // A refresh: installed again, not new.
    try testing.expect(!try adapter.toProtocolReader().addMatchedWriter(&info));
    try testing.expectEqual(@as(usize, 2), seen.matching);
    try testing.expectEqual(@as(?bool, false), seen.is_new);
    try testing.expectEqual(@as(usize, 2), seen.matched);
}

test "RtpsProtocolWriter: an end marker taken for the combined send names the reader's match" {
    // The flush holds that match only, not the reader matched again since.
    const testing = std.testing;
    var null_ctx: u8 = 0;
    const transport = writer_sm.Transport{ .ctx = &null_ctx, .vtable = &writer_sm.test_null_vtable };
    const writer_guid = Guid{ .prefix = .{ .bytes = @as([12]u8, @splat(0x22)) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };
    const reader_guid = Guid{ .prefix = .{ .bytes = @as([12]u8, @splat(0x11)) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 } };

    const adapter = try RtpsProtocolWriter.init(testing.allocator, writer_guid, transport, .keep_all, 0, reader_guid.entity_id, writer_sm.DEFAULT_FRAG_SIZE, false);
    defer adapter.deinit();
    const w = adapter.writer;
    const loc = protocol.Locator.udp4(.{ 127, 0, 0, 1 }, 7100);
    try w.addMatchedReader(try writer_sm.ReaderProxy.init(testing.allocator, reader_guid, &.{loc}, &.{}, false, false));
    w.beginCoherentSet(true);
    _ = try w.write(.alive, .{ .seconds = 0, .fraction = 0 }, std.mem.zeroes(protocol.InstanceHandle), std.mem.zeroes([16]u8), "sample");
    w.endCoherentSet(.coherent_only, false, null, null, true);

    var infos: std.ArrayListUnmanaged(protocol.EOCProxyInfo) = .empty;
    defer infos.deinit(testing.allocator);
    try adapter.toProtocolWriter().takeEOCProxyInfos(testing.allocator, &infos);
    try testing.expectEqual(@as(usize, 1), infos.items.len);
    try testing.expect(infos.items[0].reader_match_id != 0);
    try testing.expectEqual(w.reader_proxies.items[0].match_id, infos.items[0].reader_match_id);
    adapter.toProtocolWriter().flushGroupEOCHBOnly(infos.items);
}

test "RtpsProtocolWriter: a reader the combined end-marker send reached on no locator is unsent" {
    const testing = std.testing;
    const g = struct {
        fn guid(prefix_byte: u8, key: u8) Guid {
            return .{ .prefix = .{ .bytes = @as([12]u8, @splat(prefix_byte)) }, .entity_id = .{ .entity_key = .{ 0, 0, key }, .entity_kind = 0x02 } };
        }
    };
    const w = g.guid(0x10, 1);
    const other_w = g.guid(0x10, 2);
    const a = g.guid(0x20, 7);
    const b = g.guid(0x30, 7);
    const loc1 = protocol.Locator.udp4(.{ 127, 0, 0, 1 }, 7100);
    const loc2 = protocol.Locator.udp4(.{ 127, 0, 0, 1 }, 7200);
    const infos = [_]protocol.EOCProxyInfo{
        // `a`: blocked on both of its locators.
        .{ .locator = loc1, .reader_guid = a, .reader_match_id = 4, .writer_guid = w, .eoc_sn = 3, .blocked = true },
        .{ .locator = loc2, .reader_guid = a, .reader_match_id = 4, .writer_guid = w, .eoc_sn = 3, .blocked = true },
        // `b`: blocked on one, reached on the other.
        .{ .locator = loc1, .reader_guid = b, .writer_guid = w, .eoc_sn = 3, .blocked = true },
        .{ .locator = loc2, .reader_guid = b, .writer_guid = w, .eoc_sn = 3 },
        // Another writer's reader is not this writer's to hold.
        .{ .locator = loc1, .reader_guid = b, .writer_guid = other_w, .eoc_sn = 9, .blocked = true },
    };
    var unsent: std.ArrayListUnmanaged(writer_sm.ReaderMatch) = .empty;
    defer unsent.deinit(testing.allocator);
    try RtpsProtocolWriter.unsentReaders(testing.allocator, &infos, w, &unsent);
    try testing.expectEqual(@as(usize, 1), unsent.items.len);
    try testing.expect(unsent.items[0].guid.eql(a));
    try testing.expectEqual(@as(u64, 4), unsent.items[0].id);

    unsent.clearRetainingCapacity();
    try RtpsProtocolWriter.unsentReaders(testing.allocator, &infos, other_w, &unsent);
    try testing.expectEqual(@as(usize, 1), unsent.items.len);
    try testing.expect(unsent.items[0].guid.eql(b));
}

test "RtpsProtocolReader: a matched writer's DATA_FRAG is evidence it is alive, as its DATA is" {
    // A MANUAL_BY_TOPIC writer whose samples all pass a fragment asserts
    // its liveliness with each write (DDS 1.4 §2.2.3.11), so a fragment
    // counts as a DATA does. An unmatched writer's count for nothing.
    const testing = std.testing;
    var null_ctx: u8 = 0;
    const transport = reader_sm.Transport{ .ctx = &null_ctx, .vtable = &reader_sm.test_null_vtable };
    const reader_guid = Guid{ .prefix = .{ .bytes = @as([12]u8, @splat(0x11)) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x07 } };
    const writer_guid = Guid{ .prefix = .{ .bytes = @as([12]u8, @splat(0x22)) }, .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x02 } };

    const adapter = try RtpsProtocolReader.init(testing.allocator, reader_guid, transport, true);
    defer adapter.deinit();

    const Seen = struct {
        data: usize = 0,
        fn alive(ctx: *anyopaque, _: Guid, evidence: protocol.AliveEvidence) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (evidence == .data) self.data += 1;
        }
        fn matched(_: *anyopaque, _: *const MatchedWriterInfo) void {}
        fn unmatched(_: *anyopaque, _: Guid) void {}
    };
    var seen = Seen{};
    const pr = adapter.toProtocolReader();
    pr.setWriterMatchCallback(.{
        .ctx = &seen,
        .on_writer_matched = Seen.matched,
        .on_writer_unmatched = Seen.unmatched,
        .on_writer_alive = Seen.alive,
    });

    var bytes = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var df = std.mem.zeroes(submsg_mod.DataFragSubmessage);
    df.writer_sn = 1;
    df.fragment_starting_num = 1;
    df.fragments_in_submessage = 1;
    df.fragment_size = 4;
    df.data_size = 8;
    df.serialized_payload = &bytes;
    const ts = std.mem.zeroes(protocol.RtpsTimestamp);

    pr.handleDataFrag(writer_guid, ts, df, .{});
    try testing.expectEqual(@as(usize, 0), seen.data);

    _ = try pr.addMatchedWriter(&.{
        .guid = writer_guid,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .reliable,
    });
    const at_match = seen.data;
    pr.handleDataFrag(writer_guid, ts, df, .{});
    try testing.expectEqual(at_match + 1, seen.data);
}
