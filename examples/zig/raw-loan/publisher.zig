//! zig/raw-loan -- publisher.
//!
//! Raw/loaned DataWriter reference app, talking to zzdds's native Zig API
//! directly. See docs/design/raw-loan-reference-app.md at the repo root for
//! the full spec. Bypasses TypeSupport marshaling entirely: every published
//! sample goes through `loan_raw()` (borrow a buffer sized for the real CDR
//! payload) -> serialize directly into it -> `publish_loan_raw()`, instead
//! of the typed `DataWriter.write()` a normal example would use. Also
//! demonstrates the cancel path -- `loan_raw()` then `return_loan_raw()`
//! without ever publishing -- once, so the subscriber has a genuine negative
//! to assert against (that sequence number must never arrive).
//!
//! Required stdout markers (see the spec doc): "Create topic:", "Create
//! writer for topic:", "Publisher: published (loan) sequence=", "Publisher:
//! cancelling loan for sequence=", "Publisher: done." Any failure path
//! prints a line starting "FAIL:" and exits nonzero.

const std = @import("std");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const ZZDDS = @import("zzdds_ext_generated").zzdds;
const zidl_cdr = @import("zidl_cdr");
const loaned_ping_gen = @import("loaned_ping_gen");

const SAMPLE_COUNT: i32 = 5;
const CANCELLED_SEQ_NUM: i32 = -1;
const READER_READY_TIMEOUT_NS: i64 = 10 * std.time.ns_per_s;
const DRAIN_TIMEOUT_NS: i64 = 15 * std.time.ns_per_s;
const POLL_PERIOD_NS: u64 = 20 * std.time.ns_per_ms;

// ── Time helpers (std.Io.Clock -- portable across Linux/macOS/Windows) ──────

fn monoNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn sleepNs(io: std.Io, ns: u64) void {
    (std.Io.Clock.Duration{ .raw = .{ .nanoseconds = @intCast(ns) }, .clock = .awake }).sleep(io) catch {};
}

// ── Listener state, shared between the network thread (callbacks) and main ──

const State = struct {
    reader_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    matched_current_count: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    ever_matched: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn onReliableReaderReady(state: *State, reader_handle: DDS.InstanceHandle_t, is_ready: bool) void {
    _ = reader_handle;
    if (is_ready) state.reader_ready.store(true, .release);
    std.debug.print("on_reliable_reader_ready() is_ready={}\n", .{is_ready});
}

fn onPublicationMatched(state: *State, dw: DDS.DataWriter, status: DDS.PublicationMatchedStatus) void {
    _ = dw;
    state.matched_current_count.store(status.current_count, .release);
    if (status.current_count > 0) state.ever_matched.store(true, .release);
    std.debug.print("on_publication_matched() current_count={d}\n", .{status.current_count});
}

// ── Raw-loan CDR helpers ─────────────────────────────────────────────────────

/// Write `value` (with its encapsulation header) to any CDR writer: run once
/// counting, to size the loan, and once into the loaned buffer itself.
fn writeSample(w: anytype, xcdr2: bool, value: loaned_ping_gen.LoanedPing) !void {
    if (xcdr2) try w.writeEncapHeaderDelimited() else try w.writeEncapHeader();
    try loaned_ping_gen.LoanedPing.serialize(w, value);
}

/// Loan a buffer of exactly the sample's size and serialize straight into
/// it: count first, then write with a fixed writer over the loan. This is
/// what the generated typed `write()` wrapper does internally.
fn loanAndSerialize(dw: DDS.DataWriter, xcdr2: bool, value: loaned_ping_gen.LoanedPing) !DDS.OctetSeq {
    const version: zidl_cdr.XcdrVersion = if (xcdr2) .xcdr2 else .xcdr1;
    var counter = zidl_cdr.RuntimeWriter.initCounting(version, .little);
    try writeSample(&counter, xcdr2, value);

    var cdr_payload = DDS.OctetSeq{};
    if (dw.loan_raw(@intCast(counter.len), &cdr_payload) != DDS.RETCODE_OK) return error.LoanFailed;
    errdefer _ = dw.return_loan_raw(&cdr_payload);
    var w = zidl_cdr.RuntimeWriter.initFixed(cdr_payload._buffer.?[0..counter.len], version, .little);
    try writeSample(&w, xcdr2, value);
    // A sample changed between the passes is an error, not a torn write.
    if (w.len != counter.len) return error.LengthMismatch;
    return cdr_payload;
}

/// Publish one sample via the real write-loan path: loan_raw(size) ->
/// serialize into the loan -> publish_loan_raw. Returns an error on any
/// non-OK return code from either call.
fn publishLoaned(dw: DDS.DataWriter, xcdr2: bool, value: loaned_ping_gen.LoanedPing) !void {
    var cdr_payload = try loanAndSerialize(dw, xcdr2, value);

    // LoanedPing is keyless. Its single instance has an all-zero key hash.
    var key_hash_bytes: [16]u8 = @splat(0);
    const key_hash = DDS.OctetSeq{ ._buffer = &key_hash_bytes, ._length = 16, ._maximum = 16, ._release = false };

    if (dw.publish_loan_raw(&cdr_payload, &key_hash, DDS.HANDLE_NIL, .ALIVE_WRITE_KIND, .{ .sec = DDS.TIME_INVALID_SEC, .nanosec = DDS.TIME_INVALID_NSEC }) != DDS.RETCODE_OK) return error.PublishFailed;
}

/// Loan a buffer, serialize a sample into it, then explicitly cancel the
/// loan instead of publishing -- the write-side analog of the read side's
/// "borrow, inspect, release without consuming" pattern. Proves
/// `return_loan_raw()` genuinely prevents the sample from ever reaching the
/// wire (the subscriber must never see `CANCELLED_SEQ_NUM`).
fn loanAndCancel(dw: DDS.DataWriter, xcdr2: bool, value: loaned_ping_gen.LoanedPing) !void {
    var cdr_payload = try loanAndSerialize(dw, xcdr2, value);
    if (dw.return_loan_raw(&cdr_payload) != DDS.RETCODE_OK) return error.ReturnLoanFailed;
}

// ── Argument parsing ─────────────────────────────────────────────────────────

fn parseDomain(it: *std.process.Args.Iterator) u32 {
    _ = it.skip(); // program name
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--domain")) {
            const v = it.next() orelse continue;
            return std.fmt.parseInt(u32, v, 10) catch 0;
        }
    }
    return 0;
}

// ── main ──────────────────────────────────────────────────────────────────────

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.arena.allocator());
    defer args.deinit();
    const io = init.io;
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const domain_id = parseDomain(&args);

    var factory = zzdds.createFactory() catch {
        std.debug.print("FAIL: createFactory() failed\n", .{});
        std.process.exit(1);
    };
    defer factory.deinit();
    const dpf = factory.toDDSFactory();

    const dp = dpf.create_participant(domain_id, .{}, null, 0);
    if (dp.ptr == zzdds.dcps.NIL_PTR) {
        std.debug.print("FAIL: create_participant() failed on domain {d}\n", .{domain_id});
        std.process.exit(1);
    }
    defer _ = dpf.delete_participant(dp);

    if (!loaned_ping_gen.LoanedPingTypeSupport.register(dp, "LoanedPing", alloc)) {
        std.debug.print("FAIL: registerTypeSupport() failed\n", .{});
        std.process.exit(1);
    }

    const topic = dp.create_topic("LoanedPing", "LoanedPing", .{}, null, 0);
    if (topic.ptr == zzdds.dcps.NIL_PTR) {
        std.debug.print("FAIL: create_topic() failed\n", .{});
        std.process.exit(1);
    }
    std.debug.print("Create topic: LoanedPing\n", .{});

    const publisher = dp.create_publisher(.{}, null, 0);
    if (publisher.ptr == zzdds.dcps.NIL_PTR) {
        std.debug.print("FAIL: create_publisher() failed\n", .{});
        std.process.exit(1);
    }

    var dw_qos = DDS.DataWriterQos{};
    dw_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    dw_qos.history.kind = .KEEP_ALL_HISTORY_QOS;

    // The extended listener is passed at creation, through zzdds's Publisher
    // extension view: a reader discovered earlier matches inside
    // create_datawriter, so a listener attached afterwards could miss
    // on_publication_matched and on_reliable_reader_ready.
    var state = State{};
    const zpub = zzdds.asZzddsPublisher(publisher) orelse {
        std.debug.print("FAIL: asZzddsPublisher() failed\n", .{});
        std.process.exit(1);
    };
    const dw = zpub.create_datawriter_ex(topic, dw_qos, ZZDDS.dataWriterListenerEx(&state, .{
        .on_publication_matched = onPublicationMatched,
        .on_reliable_reader_ready = onReliableReaderReady,
    }), DDS.PUBLICATION_MATCHED_STATUS);
    if (dw.ptr == zzdds.dcps.NIL_PTR) {
        std.debug.print("FAIL: create_datawriter_ex() failed\n", .{});
        std.process.exit(1);
    }
    std.debug.print("Create writer for topic: LoanedPing\n", .{});

    const xcdr2 = zzdds.writerUsesXcdr2(dw);

    const ready_deadline = monoNs(io) + READER_READY_TIMEOUT_NS;
    while (!state.reader_ready.load(.acquire)) {
        if (monoNs(io) > ready_deadline) {
            std.debug.print("FAIL: no reliable reader became ready within 10s\n", .{});
            std.process.exit(1);
        }
        sleepNs(io, POLL_PERIOD_NS);
    }

    // ── Write-loan phase: publish SAMPLE_COUNT pings via loan_raw/publish_loan_raw ──
    var seq: i32 = 0;
    while (seq < SAMPLE_COUNT) : (seq += 1) {
        publishLoaned(dw, xcdr2, .{ .seq_num = seq }) catch {
            std.debug.print("FAIL: publishLoaned() failed at sequence={d}\n", .{seq});
            std.process.exit(1);
        };
        std.debug.print("Publisher: published (loan) sequence={d}\n", .{seq});
    }

    // ── Cancel phase: loan a buffer, then return it unpublished ──────────
    loanAndCancel(dw, xcdr2, .{ .seq_num = CANCELLED_SEQ_NUM }) catch {
        std.debug.print("FAIL: loanAndCancel() failed\n", .{});
        std.process.exit(1);
    };
    std.debug.print("Publisher: cancelling loan for sequence={d} (never published)\n", .{CANCELLED_SEQ_NUM});

    // Wait for the subscriber to tear its reader down before exiting.
    const drain_deadline = monoNs(io) + DRAIN_TIMEOUT_NS;
    while (!(state.ever_matched.load(.acquire) and state.matched_current_count.load(.acquire) == 0)) {
        if (monoNs(io) > drain_deadline) {
            std.debug.print("FAIL: subscriber did not disconnect within 15s\n", .{});
            std.process.exit(1);
        }
        sleepNs(io, POLL_PERIOD_NS);
    }

    // Every loan above was either published or explicitly cancelled -- an
    // outstanding loan would make delete_datawriter fail with
    // PRECONDITION_NOT_MET (see docs/design/raw-loan-api.md). Assert that
    // explicitly rather than letting delete_participant's cascade silently
    // absorb a nonzero return code.
    if (publisher.delete_datawriter(dw) != DDS.RETCODE_OK) {
        std.debug.print("FAIL: delete_datawriter() did not return RETCODE_OK -- an outstanding loan leaked\n", .{});
        std.process.exit(1);
    }

    std.debug.print("Publisher: done.\n", .{});
}
