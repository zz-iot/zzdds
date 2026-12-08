//! Linked freestanding ELF smoke firmware for CI verification
//! (docs/design/platform-abstraction.md#ci-and-validation).
//!
//! Exercises the representative MCU path on both `thumb-freestanding-eabihf`
//! (Cortex-M33) and `riscv32-freestanding`:
//!   - explicit monotonic clock (no RTC -> INFO_TS invalidate), hardware entropy,
//!     and reclaiming bounded allocator installation
//!   - generated zidl typed wrappers (--generate-zzdds-wrappers --no-typeobject-support)
//!   - SpdpSedpDiscovery + stub Transport (with send_gather) + DomainParticipantFactoryImpl
//!   - Config.constrainedDefaults() with unicast-only SPDP (multicast_enabled = false)
//!   - topic/pub/sub/writer/reader creation, fragmented DATA_FRAG write, rt.drive(),
//!     guard-only WaitSet positive-timeout check, and clean teardown.

const std = @import("std");
const dds = @import("zzdds");
const smoke = @import("smoke_types");

pub const std_options: std.Options = .{
    .logFn = smokeLog,
};

fn smokeLog(
    comptime _: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime _: []const u8,
    _: anytype,
) void {}

/// Minimal first-fit coalescing bounded allocator over static SRAM.
/// Proves reclaiming bounded allocation without any OS page allocator.
const BoundedFreeList = struct {
    const BlockHeader = struct {
        size: usize,
        free: bool,
        next: ?*BlockHeader,
    };
    const header_align = @alignOf(BlockHeader);
    const header_size = std.mem.alignForward(usize, @sizeOf(BlockHeader), header_align);

    head: ?*BlockHeader = null,

    fn init(backing: []align(header_align) u8) BoundedFreeList {
        std.debug.assert(backing.len > header_size);
        const h: *BlockHeader = @ptrCast(backing.ptr);
        h.* = .{
            .size = backing.len - header_size,
            .free = true,
            .next = null,
        };
        return .{ .head = h };
    }

    fn allocator(self: *BoundedFreeList) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = std.mem.Allocator.noRemap,
                .free = freeFn,
            },
        };
    }

    fn dataPtr(h: *BlockHeader) [*]u8 {
        return @as([*]u8, @ptrCast(h)) + header_size;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *BoundedFreeList = @ptrCast(@alignCast(ctx));
        const align_bytes = alignment.toByteUnits();
        const extra_pad = if (align_bytes > header_align) align_bytes else 0;
        const need = std.mem.alignForward(usize, @max(len, 1) + extra_pad, header_align);

        var cur = self.head;
        while (cur) |h| : (cur = h.next) {
            if (!h.free or h.size < need) continue;
            if (h.size >= need + header_size + header_align) {
                const split_addr = @intFromPtr(dataPtr(h)) + need;
                const split: *BlockHeader = @ptrFromInt(split_addr);
                split.* = .{
                    .size = h.size - need - header_size,
                    .free = true,
                    .next = h.next,
                };
                h.size = need;
                h.next = split;
            }
            h.free = false;
            const raw_addr = @intFromPtr(dataPtr(h));
            const aligned_addr = std.mem.alignForward(usize, raw_addr, align_bytes);
            if (aligned_addr > raw_addr) {
                // Store back-offset in the byte immediately before the returned pointer.
                @as(*u8, @ptrFromInt(aligned_addr - 1)).* = @intCast(aligned_addr - raw_addr);
            }
            return @ptrFromInt(aligned_addr);
        }
        return null;
    }

    fn resizeFn(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        return new_len <= memory.len;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        const self: *BoundedFreeList = @ptrCast(@alignCast(ctx));
        const align_bytes = alignment.toByteUnits();
        var addr = @intFromPtr(memory.ptr);
        if (align_bytes > header_align) {
            // Find the enclosing block via linear scan (small static heap).
            var cur = self.head;
            while (cur) |h| : (cur = h.next) {
                const start = @intFromPtr(dataPtr(h));
                if (addr >= start and addr < start + h.size) {
                    h.free = true;
                    self.coalesce();
                    return;
                }
            }
            return;
        }
        addr -= header_size;
        const h: *BlockHeader = @ptrFromInt(addr);
        h.free = true;
        self.coalesce();
    }

    fn coalesce(self: *BoundedFreeList) void {
        var cur = self.head;
        while (cur) |h| {
            if (h.free) {
                if (h.next) |n| {
                    if (n.free) {
                        h.size += header_size + n.size;
                        h.next = n.next;
                        continue;
                    }
                }
            }
            cur = h.next;
        }
    }
};

const SmokePump = struct {
    ticks_ns: i64 = 1_000_000,
    seq: u32 = 0,

    const clock_vt: dds.util.time.Clock.Vtable = .{
        .now_ns = nowNs,
        .sleep_ns = sleepNs,
    };
    const backend_vt: dds.runtime.ProgressBackend.Vtable = .{
        .wake = wake,
        .wake_all = wake,
        .prepare_wait = prepareWait,
        .wait = wait,
        .service = service,
    };

    fn nowNs(ctx: *anyopaque) i64 {
        const self: *SmokePump = @ptrCast(@alignCast(ctx));
        self.ticks_ns += 1000;
        return self.ticks_ns;
    }
    fn sleepNs(ctx: *anyopaque, delta_ns: i64) void {
        const self: *SmokePump = @ptrCast(@alignCast(ctx));
        if (delta_ns > 0) self.ticks_ns += delta_ns;
    }
    fn wake(ctx: *anyopaque) void {
        const self: *SmokePump = @ptrCast(@alignCast(ctx));
        self.seq +%= 1;
    }
    fn prepareWait(ctx: *anyopaque) u32 {
        const self: *SmokePump = @ptrCast(@alignCast(ctx));
        return self.seq;
    }
    fn wait(_: *anyopaque, _: ?i64, _: u32) void {}
    fn service(_: *anyopaque, _: u32) dds.runtime.ServiceResult {
        return .{};
    }
};

const StubMcuTransport = struct {
    sent_packets: u32 = 0,
    sent_bytes: usize = 0,

    const vtable: dds.transport.Transport.Vtable = .{
        .capabilities = .{ .unicast = true, .multicast = false },
        .can_reach = canReach,
        .send = send,
        .send_gather = sendGather,
        .listen = listen,
        .join_multicast = joinMulticast,
        .leave_multicast = leaveMulticast,
        .unlisten = unlisten,
        .unicast_locators = unicastLocators,
        .set_locator_change_handler = setLocatorChangeHandler,
        .close = close,
    };

    fn transport(self: *StubMcuTransport) dds.transport.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn canReach(_: *anyopaque, loc: *const dds.transport.Locator) bool {
        return loc.* == .udp_v4;
    }
    fn send(ctx: *anyopaque, _: *const dds.transport.Locator, data: []const u8) anyerror!void {
        const self: *StubMcuTransport = @ptrCast(@alignCast(ctx));
        self.sent_packets +%= 1;
        self.sent_bytes +%= data.len;
    }
    fn sendGather(ctx: *anyopaque, _: *const dds.transport.Locator, iovecs: []const dds.transport.IoVec) anyerror!dds.transport.SendOutcome {
        const self: *StubMcuTransport = @ptrCast(@alignCast(ctx));
        var total: usize = 0;
        for (iovecs) |iov| total += iov.len;
        self.sent_packets +%= 1;
        self.sent_bytes +%= total;
        return .completed;
    }
    fn listen(_: *anyopaque, _: *const dds.transport.Locator, _: dds.transport.ReceiveHandler) anyerror!void {}
    fn joinMulticast(_: *anyopaque, _: *const dds.transport.Locator) anyerror!void {}
    fn leaveMulticast(_: *anyopaque, _: *const dds.transport.Locator) void {}
    fn unlisten(_: *anyopaque, _: *const dds.transport.Locator, _: dds.transport.ReceiveHandler) void {}
    fn unicastLocators(_: *anyopaque, out: *std.ArrayListUnmanaged(dds.transport.Locator), alloc: std.mem.Allocator) anyerror!void {
        out.clearRetainingCapacity();
        try out.append(alloc, dds.transport.Locator.udp4(.{ 10, 0, 0, 1 }, 7410));
    }
    fn setLocatorChangeHandler(_: *anyopaque, _: ?dds.transport.LocatorChangeHandler) void {}
    fn close(_: *anyopaque) void {}
};

var heap_storage: [128 * 1024]u8 align(8) = undefined;
var prng_state: u32 = 0x1234_5678;

fn smokeEntropy(buf: []u8) void {
    for (buf) |*b| {
        prng_state ^= prng_state << 13;
        prng_state ^= prng_state >> 17;
        prng_state ^= prng_state << 5;
        b.* = @truncate(prng_state);
    }
}

export var zzdds_freestanding_smoke_ok: u32 = 0;

pub export fn _start() callconv(.c) noreturn {
    runSmoke() catch {
        while (true) {}
    };
    @as(*volatile u32, &zzdds_freestanding_smoke_ok).* = 1;
    while (true) {}
}

fn runSmoke() !void {
    var pool = BoundedFreeList.init(&heap_storage);
    const alloc = pool.allocator();

    var pump: SmokePump = .{};
    const clock: dds.util.time.Clock = .{ .ctx = &pump, .vtable = &SmokePump.clock_vt };
    const backend: dds.runtime.ProgressBackend = .{ .ctx = &pump, .vtable = &SmokePump.backend_vt };

    dds.util.time.configureFreestandingClocks(clock, null);
    dds.util.guid_gen.configureFreestandingEntropy(smokeEntropy);
    dds.util.listener_identity.configureFreestandingAllocator(alloc);

    var rt = dds.runtime.Runtime.init(clock, backend, .{ .mode = .manual });
    defer rt.deinit();
    defer rt.releaseOwner();

    var tr: StubMcuTransport = .{};
    const discovery = try dds.combined_discovery.SpdpSedpDiscovery.init(alloc, tr.transport(), 0, 3000);
    defer discovery.deinit();

    var cfg = dds.config.Config.constrainedDefaults();
    cfg.discovery.multicast_enabled = false;
    cfg.discovery.initial_peers = &.{"10.0.0.2:7410"};
    cfg.rtps.fragment_size = 512;

    const factory = try dds.dcps.DomainParticipantFactoryImpl.init(
        alloc,
        tr.transport(),
        discovery.toDiscovery(),
        .{},
        .spec_random,
        cfg,
    );
    defer factory.deinit();
    try factory.selectRuntime(&rt);

    const participant_impl = factory.createParticipantWithConfigOwned(0, &.{}, null, 0, cfg, null) orelse
        return error.ParticipantCreationFailed;
    const participant = participant_impl.toDDSParticipant();

    const topic = participant.create_topic("SmokeTopic", "zzdds_freestanding_smoke::SmokeSample", .{}, null, 0);
    if (topic.ptr == dds.dcps.nil_topic.ptr) return error.TopicFailed;
    const pub_h = participant.create_publisher(.{}, null, 0);
    const sub_h = participant.create_subscriber(.{}, null, 0);
    if (pub_h.ptr == dds.dcps.nil_publisher.ptr or sub_h.ptr == dds.dcps.nil_subscriber.ptr)
        return error.PubSubFailed;

    const topic_desc = @as(*dds.dcps.TopicImpl, @ptrCast(@alignCast(topic.ptr))).toTopicDescription();
    const writer_h = pub_h.create_datawriter(topic, .{}, null, 0);
    const reader_h = sub_h.create_datareader(topic_desc, .{}, null, 0);
    if (writer_h.ptr == dds.dcps.nil_datawriter.ptr or reader_h.ptr == dds.dcps.nil_datareader.ptr)
        return error.EndpointFailed;

    const writer = smoke.zzdds_freestanding_smoke.SmokeSampleDataWriter.init(writer_h, alloc);
    const reader = smoke.zzdds_freestanding_smoke.SmokeSampleDataReader.init(reader_h, alloc);

    // Exercise fragmented DATA_FRAG write (> 512 B fragment_size) + INFO_TS(I=1).
    var payload_bytes: [1500]u8 = @splat(0xA5);
    const sample: smoke.zzdds_freestanding_smoke.SmokeSample = .{
        .id = 1,
        .seq = 1,
        .payload = try dds.zidl_cdr.BoundedArray(u8, 2048).fromSlice(&payload_bytes),
    };
    try writer.write(sample, 0);

    _ = try rt.drive(16, 0);

    // Exercise reader take path (links reader deserialization code).
    var out: smoke.zzdds_freestanding_smoke.SmokeSample = .{};
    var info: dds.DDS.SampleInfo = .{};
    _ = try reader.take_next_sample(&out, &info);

    // Exercise guard-only WaitSet positive-timeout rule (RETCODE_UNSUPPORTED).
    const ws = try dds.dcps.WaitSetImpl.init(alloc);
    defer ws.deinit();
    var active: dds.DDS.ConditionSeq = .{};
    const rc = ws.toDDSWaitSet().wait(&active, .{ .sec = 1, .nanosec = 0 });
    if (rc != dds.DDS.RETCODE_UNSUPPORTED) return error.UnexpectedWaitSetCode;
}
