//! perf/transport-bench: latency and throughput of one reliable writer and
//! one reliable reader in two processes, over whichever transport the
//! zzdds.toml in the working directory chooses. perf/run_transport_bench.py
//! runs the pairs and tabulates them; see perf/README.md.
//!
//! Roles, one per process:
//!   ping   writes BenchPing samples and times each until pong echoes it.
//!   pong   echoes every BenchPing sample on BenchPong.
//!   flood  writes BenchFlood samples as fast as its history (64 samples,
//!          KEEP_ALL) lets it, then waits for them to be acknowledged.
//!   sink   takes BenchFlood samples until it has them all.
//!
//! Each prints one "RESULT ..." line. `msgs` is how many user-data messages
//! its participant received while measuring (a test-only peek at zzdds
//! internals): both sides' together, over the samples, is the messages a
//! sample costs. Failures print "FAIL: ..." and exit nonzero.

const std = @import("std");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const gen = @import("bench_gen");

const MATCH_TIMEOUT_NS: i64 = 30 * std.time.ns_per_s;
const SETTLE_NS: u64 = std.time.ns_per_s;
const RUN_TIMEOUT_NS: i64 = 300 * std.time.ns_per_s;
const POLL_PERIOD_NS: u64 = 10 * std.time.ns_per_ms;
const WAIT_STEP: DDS.Duration_t = .{ .sec = 1, .nanosec = 0 };
const FLOOD_HISTORY: i32 = 64;

const Role = enum { ping, pong, flood, sink };

const Args = struct {
    role: Role = .ping,
    domain: u32 = 0,
    size: u32 = 64,
    count: u32 = 1000,
    warmup: u32 = 100,
};

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("FAIL: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn monoNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn sleepNs(io: std.Io, ns: u64) void {
    (std.Io.Clock.Duration{ .raw = .{ .nanoseconds = @intCast(ns) }, .clock = .awake }).sleep(io) catch {};
}

fn parseArgs(process_args: std.process.Args, arena: std.mem.Allocator) Args {
    var out: Args = .{};
    var it = std.process.Args.Iterator.initAllocator(process_args, arena) catch return out;
    defer it.deinit();
    _ = it.skip();
    const role = it.next() orelse fail("usage: transport_bench ping|pong|flood|sink [-d domain] [-s bytes] [-n count] [-w warmup]", .{});
    out.role = std.meta.stringToEnum(Role, role) orelse fail("unknown role {s}", .{role});
    while (it.next()) |arg| {
        const val = it.next() orelse fail("{s} needs a value", .{arg});
        const n = std.fmt.parseInt(u32, val, 10) catch fail("{s} {s}: not a number", .{ arg, val });
        if (std.mem.eql(u8, arg, "-d")) {
            out.domain = n;
        } else if (std.mem.eql(u8, arg, "-s")) {
            out.size = n;
        } else if (std.mem.eql(u8, arg, "-n")) {
            out.count = n;
        } else if (std.mem.eql(u8, arg, "-w")) {
            out.warmup = n;
        } else fail("unknown option {s}", .{arg});
    }
    return out;
}

/// User-data messages the participant has received (zzdds internals).
fn ingressMessages(dp: DDS.DomainParticipant) u64 {
    const impl: *zzdds.dcps.DomainParticipantImpl = @ptrCast(@alignCast(dp.ptr));
    return impl.ingress_messages.load(.monotonic);
}

const Bench = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    dp: DDS.DomainParticipant,
    publisher: DDS.Publisher,
    subscriber: DDS.Subscriber,

    fn topic(self: *Bench, name: [:0]const u8) DDS.Topic {
        const t = self.dp.create_topic(name, "BenchSample", .{}, null, 0);
        if (t.ptr == zzdds.dcps.NIL_PTR) fail("create_topic({s}) failed", .{name});
        return t;
    }

    fn writer(self: *Bench, name: [:0]const u8, history: ?i32) DDS.DataWriter {
        var qos = DDS.DataWriterQos{};
        qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
        qos.reliability.max_blocking_time = .{ .sec = 30, .nanosec = 0 };
        qos.history.kind = .KEEP_ALL_HISTORY_QOS;
        if (history) |h| {
            qos.resource_limits.max_samples = h;
            qos.resource_limits.max_samples_per_instance = h;
        }
        const dw = self.publisher.create_datawriter(self.topic(name), qos, .{}, 0);
        if (dw.ptr == zzdds.dcps.NIL_PTR) fail("create_datawriter({s}) failed", .{name});
        return dw;
    }

    fn reader(self: *Bench, name: [:0]const u8) DDS.DataReader {
        var qos = DDS.DataReaderQos{};
        qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
        qos.history.kind = .KEEP_ALL_HISTORY_QOS;
        const t = self.topic(name);
        const dr = self.subscriber.create_datareader(t.vtable.as_TopicDescription(t.ptr), qos, null, 0);
        if (dr.ptr == zzdds.dcps.NIL_PTR) fail("create_datareader({s}) failed", .{name});
        return dr;
    }

    /// Waits for `dw` and `dr` (either may be null) to match a peer, then
    /// lets the reader's claims and the first acknowledgments settle.
    fn awaitMatch(self: *Bench, dw: ?DDS.DataWriter, dr: ?DDS.DataReader) void {
        const deadline = monoNs(self.io) + MATCH_TIMEOUT_NS;
        while (true) {
            var ok = true;
            if (dw) |w| {
                var st: DDS.PublicationMatchedStatus = undefined;
                ok = ok and w.get_publication_matched_status(&st) == DDS.RETCODE_OK and st.current_count > 0;
            }
            if (dr) |r| {
                var st: DDS.SubscriptionMatchedStatus = undefined;
                ok = ok and r.get_subscription_matched_status(&st) == DDS.RETCODE_OK and st.current_count > 0;
            }
            if (ok) break;
            if (monoNs(self.io) > deadline) fail("no match within 30s", .{});
            sleepNs(self.io, POLL_PERIOD_NS);
        }
        sleepNs(self.io, SETTLE_NS);
    }

    fn msgs(self: *Bench) u64 {
        return ingressMessages(self.dp);
    }
};

/// A WaitSet over a reader's samples, and the batch they are taken into.
const Taker = struct {
    ws: DDS.WaitSet,
    rc: DDS.ReadCondition,
    dr: DDS.DataReader,
    typed: gen.BenchSampleDataReader,
    alloc: std.mem.Allocator,
    batch: std.ArrayListUnmanaged(gen.BenchSampleDataReader.SampledValue) = .empty,

    fn init(alloc: std.mem.Allocator, dr: DDS.DataReader) Taker {
        const ws = DDS.WaitSet.create(alloc) catch fail("WaitSet.create() failed", .{});
        const rc = dr.create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE);
        if (rc.ptr == zzdds.dcps.NIL_PTR) fail("create_readcondition() failed", .{});
        if (ws.attach_condition(rc.vtable.as_Condition(rc.ptr)) != DDS.RETCODE_OK) fail("attach_condition() failed", .{});
        return .{ .ws = ws, .rc = rc, .dr = dr, .typed = gen.BenchSampleDataReader.init(dr, alloc), .alloc = alloc };
    }

    fn deinit(self: *Taker) void {
        self.clear();
        self.batch.deinit(self.alloc);
        _ = self.ws.detach_condition(self.rc.vtable.as_Condition(self.rc.ptr));
        _ = self.dr.delete_readcondition(self.rc);
        _ = self.ws.destroy();
    }

    /// Waits up to a second for samples, and takes them into `batch`.
    fn next(self: *Taker) []gen.BenchSampleDataReader.SampledValue {
        self.clear();
        var active = DDS.ConditionSeq{};
        const wr = self.ws.wait(&active, WAIT_STEP);
        if (active._release) if (active._buffer) |b| self.alloc.free(b[0..active._maximum]);
        if (wr == DDS.RETCODE_TIMEOUT) return self.batch.items;
        if (wr != DDS.RETCODE_OK) fail("WaitSet.wait() returned {d}", .{wr});
        _ = self.typed.take(&self.batch, -1, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE) catch |err|
            fail("take() failed: {s}", .{@errorName(err)});
        return self.batch.items;
    }

    fn clear(self: *Taker) void {
        for (self.batch.items) |*s| s.deinit(self.alloc);
        self.batch.clearRetainingCapacity();
    }
};

fn sample(seq: i32, payload: []u8) gen.BenchSample {
    return .{ .seq = seq, .data = .{ ._maximum = @intCast(payload.len), ._length = @intCast(payload.len), ._buffer = payload.ptr } };
}

fn write(w: gen.BenchSampleDataWriter, seq: i32, payload: []u8) void {
    w.write(sample(seq, payload), 0) catch |err| fail("write(seq={d}) failed: {s}", .{ seq, @errorName(err) });
}

fn usAt(sorted: []const i64, q: f64) f64 {
    const i: usize = @intFromFloat(@floor(q * @as(f64, @floatFromInt(sorted.len - 1))));
    return @as(f64, @floatFromInt(sorted[i])) / 1000.0;
}

fn runPing(b: *Bench, args: Args, payload: []u8) void {
    const dw = b.writer("BenchPing", null);
    const dr = b.reader("BenchPong");
    const w = gen.BenchSampleDataWriter.init(dw, b.alloc);
    var taker = Taker.init(b.alloc, dr);
    defer taker.deinit();
    b.awaitMatch(dw, dr);

    const rtts = b.alloc.alloc(i64, args.count) catch fail("out of memory", .{});
    defer b.alloc.free(rtts);
    const total = args.warmup + args.count;
    var m0: u64 = 0;
    const deadline = monoNs(b.io) + RUN_TIMEOUT_NS;
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        if (i == args.warmup) m0 = b.msgs();
        const seq: i32 = @intCast(i);
        const t0 = monoNs(b.io);
        write(w, seq, payload);
        wait: while (true) {
            for (taker.next()) |*s| if (s.info.valid_data and s.value.seq == seq) break :wait;
            if (monoNs(b.io) > deadline) fail("no echo of seq={d}", .{seq});
        }
        if (i >= args.warmup) rtts[i - args.warmup] = monoNs(b.io) - t0;
    }
    const msgs = b.msgs() - m0;
    write(w, -1, payload[0..0]);
    std.mem.sort(i64, rtts, {}, std.sort.asc(i64));
    std.debug.print("RESULT ping size={d} n={d} p50_us={d:.1} p90_us={d:.1} p99_us={d:.1} max_us={d:.1} msgs={d}\n", .{
        args.size, args.count, usAt(rtts, 0.5), usAt(rtts, 0.9), usAt(rtts, 0.99), usAt(rtts, 1.0), msgs,
    });
    // The stop sample still has to reach pong.
    _ = dw.wait_for_acknowledgments(.{ .sec = 10, .nanosec = 0 });
}

fn runPong(b: *Bench, args: Args) void {
    const dr = b.reader("BenchPing");
    const dw = b.writer("BenchPong", null);
    const w = gen.BenchSampleDataWriter.init(dw, b.alloc);
    var taker = Taker.init(b.alloc, dr);
    defer taker.deinit();
    b.awaitMatch(dw, dr);

    var m0: ?u64 = null;
    const deadline = monoNs(b.io) + RUN_TIMEOUT_NS;
    while (true) {
        for (taker.next()) |*s| {
            if (!s.info.valid_data) continue;
            const seq = s.value.seq;
            if (seq < 0) {
                std.debug.print("RESULT pong msgs={d}\n", .{b.msgs() - (m0 orelse b.msgs())});
                _ = dw.wait_for_acknowledgments(.{ .sec = 10, .nanosec = 0 });
                return;
            }
            if (seq == @as(i32, @intCast(args.warmup))) m0 = b.msgs();
            const buf = s.value.data._buffer orelse @as([*]u8, @ptrFromInt(@alignOf(u8)));
            write(w, seq, buf[0..s.value.data._length]);
        }
        if (monoNs(b.io) > deadline) fail("no stop sample within 300s", .{});
    }
}

fn runFlood(b: *Bench, args: Args, payload: []u8) void {
    const dw = b.writer("BenchFlood", FLOOD_HISTORY);
    const w = gen.BenchSampleDataWriter.init(dw, b.alloc);
    b.awaitMatch(dw, null);
    const acked: DDS.Duration_t = .{ .sec = 60, .nanosec = 0 };

    var seq: i32 = 0;
    while (seq < args.warmup) : (seq += 1) write(w, seq, payload);
    if (dw.wait_for_acknowledgments(acked) != DDS.RETCODE_OK) fail("warm-up not acknowledged within 60s", .{});

    const m0 = b.msgs();
    const t0 = monoNs(b.io);
    const end: i32 = @intCast(args.warmup + args.count);
    while (seq < end) : (seq += 1) write(w, seq, payload);
    if (dw.wait_for_acknowledgments(acked) != DDS.RETCODE_OK) fail("samples not acknowledged within 60s", .{});
    const secs = @as(f64, @floatFromInt(monoNs(b.io) - t0)) / std.time.ns_per_s;
    const n: f64 = @floatFromInt(args.count);
    std.debug.print("RESULT flood size={d} n={d} secs={d:.3} samples_per_s={d:.0} mib_per_s={d:.1} msgs={d}\n", .{
        args.size, args.count, secs, n / secs, n * @as(f64, @floatFromInt(args.size)) / secs / (1024 * 1024), b.msgs() - m0,
    });
}

fn runSink(b: *Bench, args: Args) void {
    const dr = b.reader("BenchFlood");
    var taker = Taker.init(b.alloc, dr);
    defer taker.deinit();
    b.awaitMatch(null, dr);

    var got: u32 = 0;
    const total = args.warmup + args.count;
    const deadline = monoNs(b.io) + RUN_TIMEOUT_NS;
    while (got < total) {
        for (taker.next()) |*s| {
            if (!s.info.valid_data) continue;
            got += 1;
        }
        if (monoNs(b.io) > deadline) fail("received {d}/{d} samples within 300s", .{ got, total });
    }
    // Every message of the run, warm-up included, over every sample: by the
    // time the sink takes a sample, later ones may have arrived, so it can't
    // tell where the warm-up's messages end. The few the match itself costs
    // are lost among the run's.
    std.debug.print("RESULT sink n={d} msgs={d}\n", .{ total, b.msgs() });
    // Lets the writer's last acknowledgment out before the reader goes.
    sleepNs(b.io, SETTLE_NS);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();
    const args = parseArgs(init.minimal.args, init.arena.allocator());

    const payload = try alloc.alloc(u8, args.size);
    defer alloc.free(payload);
    for (payload, 0..) |*x, i| x.* = @truncate(i);

    var factory = zzdds.createFactory() catch fail("createFactory() failed", .{});
    defer factory.deinit();
    const dpf = factory.toDDSFactory();
    const dp = dpf.create_participant(args.domain, .{}, null, 0);
    if (dp.ptr == zzdds.dcps.NIL_PTR) fail("create_participant() failed on domain {d}", .{args.domain});
    defer _ = dpf.delete_participant(dp);
    if (!gen.BenchSampleTypeSupport.register(dp, "BenchSample", alloc)) fail("registerTypeSupport() failed", .{});

    var b: Bench = .{
        .io = io,
        .alloc = alloc,
        .dp = dp,
        .publisher = dp.create_publisher(.{}, null, 0),
        .subscriber = dp.create_subscriber(.{}, null, 0),
    };
    if (b.publisher.ptr == zzdds.dcps.NIL_PTR or b.subscriber.ptr == zzdds.dcps.NIL_PTR) fail("create_publisher/subscriber() failed", .{});
    defer _ = dp.delete_contained_entities();

    switch (args.role) {
        .ping => runPing(&b, args, payload),
        .pong => runPong(&b, args),
        .flood => runFlood(&b, args, payload),
        .sink => runSink(&b, args),
    }
}
