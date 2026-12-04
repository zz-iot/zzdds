//! zig/shmem-payloads -- publisher. Talks to zzdds's native Zig API
//! directly. See c/shmem-payloads/src/publisher.c's header comment for the
//! scenario, and docs/design/integration-test-tier.md for the tier.
//!
//! Writes `-n` frames of FRAME_BYTES, frame `seq`'s byte `i` being
//! (seq + i) % 251, every `--period-ms`, once a reader has matched and had a
//! second to settle. Then it waits for its readers to leave, or, with
//! `--hang`, to be killed. `-b` makes the writer best-effort.
//!
//! Beyond the other ports, this one reads its participant's payload
//! counters (a test-only peek at zzdds internals, as test/runtime's
//! readiness tests do), since a reference that can't be had falls back to
//! inline and leaves the data the same: it asserts that it lent at least one
//! reference per frame. With `--expect-reset`, where a reader is killed while
//! it holds frames, frames written while no reader is matched go nowhere, so
//! it asserts only that it lent some, and that it reset the dead reader's
//! accounting.
//!
//! Required stdout markers: "Create writer for topic: PayloadFrame", "Publisher:
//! wrote seq=", "Publisher: lent ", and "Publisher: done." (or, with
//! `--hang`, "Publisher: wrote all; waiting to be killed."). Any failure
//! path prints a line starting "FAIL:" and exits nonzero.

const std = @import("std");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const frame_gen = @import("frame_gen");

const FRAME_BYTES: u32 = 256 * 1024;
const MATCH_TIMEOUT_NS: i64 = 30 * std.time.ns_per_s;
const SETTLE_NS: u64 = std.time.ns_per_s;
const DRAIN_TIMEOUT_NS: i64 = 60 * std.time.ns_per_s;
const HANG_TIMEOUT_NS: i64 = 120 * std.time.ns_per_s;
const RESET_TIMEOUT_NS: i64 = 30 * std.time.ns_per_s;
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

const Args = struct {
    domain: u32 = 0,
    count: i32 = 20,
    period_ms: u32 = 20,
    best_effort: bool = false,
    hang: bool = false,
    expect_reset: bool = false,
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
        } else if (std.mem.eql(u8, arg, "--period-ms")) {
            out.period_ms = std.fmt.parseInt(u32, it.next() orelse "20", 10) catch 20;
        } else if (std.mem.eql(u8, arg, "-b")) {
            out.best_effort = true;
        } else if (std.mem.eql(u8, arg, "--hang")) {
            out.hang = true;
        } else if (std.mem.eql(u8, arg, "--expect-reset")) {
            out.expect_reset = true;
        }
    }
    return out;
}

const PubState = struct {
    matched_current_count: std.atomic.Value(i32) = .init(0),
};

fn onPublicationMatched(state: *PubState, _: DDS.DataWriter, status: DDS.PublicationMatchedStatus) void {
    state.matched_current_count.store(status.current_count, .release);
}

/// The participant's payloads by reference (zzdds internals).
fn payloadsOf(dp: DDS.DomainParticipant) *zzdds.shmem_transport.Payloads {
    const impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    return impl.shmem_payloads orelse fail("the participant has no shared memory: zzdds.toml must enable it", .{});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();
    const args = parseArgs(init.minimal.args, init.arena.allocator());

    // PayloadFrame `seq` is FRAME_BYTES of this, from seq % 251 on.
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
    if (payloads.segment == null) fail("the participant has no payload segment", .{});

    if (!frame_gen.PayloadFrameTypeSupport.register(dp, "PayloadFrame", alloc)) fail("registerTypeSupport() failed", .{});
    const topic = dp.create_topic("PayloadFrame", "PayloadFrame", .{}, null, 0);
    if (topic.ptr == zzdds.dcps.NIL_PTR) fail("create_topic() failed", .{});
    const publisher = dp.create_publisher(.{}, null, 0);
    if (publisher.ptr == zzdds.dcps.NIL_PTR) fail("create_publisher() failed", .{});

    var dw_qos = DDS.DataWriterQos{};
    dw_qos.reliability.kind = if (args.best_effort) .BEST_EFFORT_RELIABILITY_QOS else .RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;

    // Listener passed at creation: a reader discovered earlier matches inside
    // create_datawriter, so a listener attached afterwards could miss it.
    var state = PubState{};
    const dw_listener = DDS.dataWriterListener(&state, .{ .on_publication_matched = onPublicationMatched });
    const dw = publisher.create_datawriter(topic, dw_qos, dw_listener, DDS.PUBLICATION_MATCHED_STATUS);
    if (dw.ptr == zzdds.dcps.NIL_PTR) fail("create_datawriter() failed", .{});
    std.debug.print("Create writer for topic: PayloadFrame\n", .{});
    const writer = frame_gen.PayloadFrameDataWriter.init(dw, alloc);

    const match_deadline = monoNs(io) + MATCH_TIMEOUT_NS;
    while (state.matched_current_count.load(.acquire) < 1) {
        if (monoNs(io) > match_deadline) fail("no reader matched within 30s", .{});
        sleepNs(io, POLL_PERIOD_NS);
    }
    // The reader claims its entry in this participant's segment when it
    // matches this writer, which may be after this writer matched it.
    sleepNs(io, SETTLE_NS);

    var seq: i32 = 0;
    while (seq < args.count) : (seq += 1) {
        const start: usize = @intCast(@mod(seq, 251));
        const frame: frame_gen.PayloadFrame = .{ .seq = seq, .data = .{ ._maximum = FRAME_BYTES, ._length = FRAME_BYTES, ._buffer = pattern[start..].ptr } };
        writer.write(frame, 0) catch fail("write() failed at seq={d}", .{seq});
        std.debug.print("Publisher: wrote seq={d}\n", .{seq});
        if (args.period_ms > 0) sleepNs(io, @as(u64, args.period_ms) * std.time.ns_per_ms);
    }

    const lent = payloads.lent.load(.monotonic);
    std.debug.print("Publisher: lent {d} references.\n", .{lent});
    // Each frame went to its reader by reference. With a reader killed
    // mid-stream, frames written before the next one matched went to none.
    if (args.expect_reset) {
        if (lent == 0) fail("lent no references", .{});
    } else if (lent < args.count) fail("lent {d} references for {d} frames: some went inline", .{ lent, args.count });

    if (args.hang) {
        std.debug.print("Publisher: wrote all; waiting to be killed.\n", .{});
        sleepNs(io, HANG_TIMEOUT_NS);
        fail("not killed within 120s", .{});
    }

    if (args.expect_reset) {
        const reset_deadline = monoNs(io) + RESET_TIMEOUT_NS;
        while (payloads.resets.load(.monotonic) < 1) {
            if (monoNs(io) > reset_deadline) fail("no dead reader's accounting was reset within 30s", .{});
            sleepNs(io, POLL_PERIOD_NS);
        }
        std.debug.print("Publisher: reset the accounting of {d} dead readers.\n", .{payloads.resets.load(.monotonic)});
    }

    // A killed reader's match lasts until its participant's lease expires.
    const drain_deadline = monoNs(io) + DRAIN_TIMEOUT_NS;
    while (state.matched_current_count.load(.acquire) != 0) {
        if (monoNs(io) > drain_deadline) fail("readers did not leave within 60s", .{});
        sleepNs(io, POLL_PERIOD_NS);
    }
    std.debug.print("Publisher: done.\n", .{});
}
