//! zig/shmem-payloads -- subscriber. Talks to zzdds's native Zig API
//! directly. See c/shmem-payloads/src/subscriber.c's header comment for the
//! scenario, and docs/design/integration-test-tier.md for the tier.
//!
//! Checks every byte of every frame it gets: frame `seq`'s byte `i` is
//! (seq + i) % 251. Modes:
//!   (default)  takes frames 0..n-1.
//!   --late     joins mid-stream: takes at least LATE_MIN frames, the last
//!              of them n-1.
//!   --hold K   reads (not takes) K frames, keeping them in its cache, and
//!              waits to be killed.
//!   --outlive  reads (not takes) all n frames, waits for their writer to be
//!              gone, then takes them and checks them again.
//! `-b` makes the reader best-effort.
//!
//! Beyond the other ports, this one reads its participant's payload
//! counters (a test-only peek at zzdds internals, as test/runtime's
//! readiness tests do): it asserts that what it got came by reference.
//!
//! Required stdout markers: "Create reader for topic: PayloadFrame", "Subscriber:
//! ready.", "Subscriber: received seq=... intact.", "Subscriber: resolved ",
//! and "Subscriber: done." (--hold: "Subscriber: holding K frames.";
//! --outlive also: "Subscriber: holding n frames.", "Subscriber: the writer
//! is gone.", "Subscriber: took n frames intact after the writer died.").
//! Any failure path prints a line starting "FAIL:" and exits nonzero.

const std = @import("std");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const frame_gen = @import("frame_gen");

const FRAME_BYTES: u32 = 256 * 1024;
const LATE_MIN: usize = 10;
const RECEIVE_TIMEOUT_NS: i64 = 60 * std.time.ns_per_s;
const HOLD_TIMEOUT_NS: i64 = 120 * std.time.ns_per_s;
const POLL_PERIOD_NS: u64 = 20 * std.time.ns_per_ms;

fn monoNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn sleepNs(io: std.Io, ns: u64) void {
    (std.Io.Clock.Duration{ .raw = .{ .nanoseconds = @intCast(ns) }, .clock = .awake }).sleep(io) catch {};
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("FAIL: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const Mode = enum { normal, late, hold, outlive };

const Args = struct {
    domain: u32 = 0,
    count: i32 = 20,
    best_effort: bool = false,
    mode: Mode = .normal,
    hold: usize = 0,
};

fn parseArgs(process_args: std.process.Args, arena: std.mem.Allocator) Args {
    var out: Args = .{};
    var it = std.process.Args.Iterator.initAllocator(process_args, arena) catch return out;
    defer it.deinit();
    _ = it.skip();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--domain")) {
            out.domain = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
        } else if (std.mem.eql(u8, arg, "-n")) {
            out.count = std.fmt.parseInt(i32, it.next() orelse "20", 10) catch 20;
        } else if (std.mem.eql(u8, arg, "-b")) {
            out.best_effort = true;
        } else if (std.mem.eql(u8, arg, "--late")) {
            out.mode = .late;
        } else if (std.mem.eql(u8, arg, "--hold")) {
            out.mode = .hold;
            out.hold = std.fmt.parseInt(usize, it.next() orelse "5", 10) catch 5;
        } else if (std.mem.eql(u8, arg, "--outlive")) {
            out.mode = .outlive;
        }
    }
    return out;
}

/// Fails unless `frame` is `seq`'s frame, byte for byte.
fn check(frame: *const frame_gen.PayloadFrame, pattern: []const u8, count: i32) void {
    if (frame.seq < 0 or frame.seq >= count) fail("unexpected seq={d}", .{frame.seq});
    if (frame.data._length != FRAME_BYTES) fail("seq={d} is {d} bytes, not {d}", .{ frame.seq, frame.data._length, FRAME_BYTES });
    const got = frame.data._buffer.?[0..FRAME_BYTES];
    const want = pattern[@intCast(@mod(frame.seq, 251))..][0..FRAME_BYTES];
    if (std.mem.indexOfDiff(u8, got, want)) |i| fail("seq={d} differs at byte {d}: {d}, not {d}", .{ frame.seq, i, got[i], want[i] });
}

/// The participant's payloads by reference (zzdds internals).
fn payloadsOf(dp: DDS.DomainParticipant) *zzdds.shmem_transport.Payloads {
    const impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    return impl.shmem_payloads orelse fail("the participant has no shared memory: zzdds.toml must enable it", .{});
}

fn readerMatched(dr: DDS.DataReader) i32 {
    var status: DDS.SubscriptionMatchedStatus = undefined;
    return if (dr.get_subscription_matched_status(&status) == DDS.RETCODE_OK) status.current_count else -1;
}

const Reader = struct {
    typed: frame_gen.PayloadFrameDataReader,
    alloc: std.mem.Allocator,
    pattern: []const u8,
    count: i32,
    batch: std.ArrayListUnmanaged(frame_gen.PayloadFrameDataReader.SampledValue) = .empty,

    /// Checks every frame `read` (or, with `take`, takes) of those not yet
    /// read, and calls `got` with each seq.
    fn poll(self: *Reader, take: bool, ctx: anytype, got: fn (@TypeOf(ctx), i32) void) void {
        defer {
            for (self.batch.items) |*s| s.deinit(self.alloc);
            self.batch.clearRetainingCapacity();
        }
        const ss: DDS.SampleStateMask = if (take) DDS.ANY_SAMPLE_STATE else DDS.NOT_READ_SAMPLE_STATE;
        const any = if (take)
            self.typed.take(&self.batch, -1, ss, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
        else
            self.typed.read(&self.batch, -1, ss, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE);
        _ = any catch |err| fail("{s}() failed: {s}", .{ if (take) "take" else "read", @errorName(err) });
        for (self.batch.items) |*s| {
            if (!s.info.valid_data) continue;
            check(&s.value, self.pattern, self.count);
            got(ctx, s.value.seq);
        }
    }

    fn deinit(self: *Reader) void {
        self.batch.deinit(self.alloc);
    }
};

/// Seqs received, each once.
const Seen = struct {
    seen: []bool,
    n: usize = 0,
    last: i32 = -1,

    fn add(self: *Seen, seq: i32) void {
        const i: usize = @intCast(seq);
        self.last = seq;
        if (self.seen[i]) return;
        self.seen[i] = true;
        self.n += 1;
        std.debug.print("Subscriber: received seq={d} intact.\n", .{seq});
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();
    const args = parseArgs(init.minimal.args, init.arena.allocator());

    const pattern = try alloc.alloc(u8, FRAME_BYTES + 251);
    defer alloc.free(pattern);
    for (pattern, 0..) |*b, i| b.* = @intCast(i % 251);

    var factory = zzdds.createFactory() catch fail("createFactory() failed", .{});
    defer factory.deinit();
    const dpf = factory.toDDSFactory();

    const dp = dpf.create_participant(args.domain, .{}, null, 0);
    if (dp.ptr == zzdds.dcps.NIL_PTR) fail("create_participant() failed on domain {d}", .{args.domain});
    defer _ = dpf.delete_participant(dp);
    const payloads = payloadsOf(dp);

    if (!frame_gen.PayloadFrameTypeSupport.register(dp, "PayloadFrame", alloc)) fail("registerTypeSupport() failed", .{});
    const topic = dp.create_topic("PayloadFrame", "PayloadFrame", .{}, null, 0);
    if (topic.ptr == zzdds.dcps.NIL_PTR) fail("create_topic() failed", .{});
    const subscriber = dp.create_subscriber(.{}, null, 0);
    if (subscriber.ptr == zzdds.dcps.NIL_PTR) fail("create_subscriber() failed", .{});

    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = if (args.best_effort) .BEST_EFFORT_RELIABILITY_QOS else .RELIABLE_RELIABILITY_QOS;
    dr_qos.history.kind = .KEEP_ALL_HISTORY_QOS;
    const dr = subscriber.create_datareader(topic.vtable.as_TopicDescription(topic.ptr), dr_qos, null, 0);
    if (dr.ptr == zzdds.dcps.NIL_PTR) fail("create_datareader() failed", .{});
    std.debug.print("Create reader for topic: PayloadFrame\n", .{});
    std.debug.print("Subscriber: ready.\n", .{});

    var reader: Reader = .{ .typed = frame_gen.PayloadFrameDataReader.init(dr, alloc), .alloc = alloc, .pattern = pattern, .count = args.count };
    defer reader.deinit();
    const seen_buf = try alloc.alloc(bool, @intCast(args.count));
    defer alloc.free(seen_buf);
    @memset(seen_buf, false);
    var seen: Seen = .{ .seen = seen_buf };

    const want: usize = switch (args.mode) {
        .normal, .outlive => @intCast(args.count),
        .late => LATE_MIN,
        .hold => args.hold,
    };
    const take = args.mode == .normal or args.mode == .late;
    const deadline = monoNs(io) + RECEIVE_TIMEOUT_NS;
    while (seen.n < want or (args.mode == .late and seen.last != args.count - 1)) {
        if (monoNs(io) > deadline) fail("received {d}/{d} frames within 60s (matched: {d})", .{ seen.n, want, readerMatched(dr) });
        reader.poll(take, &seen, Seen.add);
        sleepNs(io, POLL_PERIOD_NS);
    }

    switch (args.mode) {
        .normal, .late => {},
        .hold => {
            std.debug.print("Subscriber: holding {d} frames.\n", .{seen.n});
            sleepNs(io, HOLD_TIMEOUT_NS);
            fail("not killed within 120s", .{});
        },
        .outlive => {
            std.debug.print("Subscriber: holding {d} frames.\n", .{seen.n});
            // Its participant's lease expires: unmatched, while this reader
            // still holds its frames in the dead writer's segment.
            const gone_deadline = monoNs(io) + RECEIVE_TIMEOUT_NS;
            while (readerMatched(dr) != 0) {
                if (monoNs(io) > gone_deadline) fail("the writer was still matched after 60s", .{});
                sleepNs(io, POLL_PERIOD_NS);
            }
            std.debug.print("Subscriber: the writer is gone.\n", .{});
            var again: Seen = .{ .seen = seen_buf };
            @memset(seen_buf, false);
            reader.poll(true, &again, Seen.add);
            if (again.n != seen.n) fail("took {d} of the {d} frames held", .{ again.n, seen.n });
            std.debug.print("Subscriber: took {d} frames intact after the writer died.\n", .{again.n});
        },
    }

    const resolved = payloads.resolved.load(.monotonic);
    std.debug.print("Subscriber: resolved {d} references.\n", .{resolved});
    // A reader joining mid-stream may get its first frames inline, before
    // its claim in the writer's segment is seen.
    if (args.mode == .late) {
        if (resolved == 0) fail("resolved no references", .{});
    } else if (resolved < seen.n) fail("resolved {d} references for {d} frames: some came inline", .{ resolved, seen.n });
    std.debug.print("Subscriber: done.\n", .{});
}
