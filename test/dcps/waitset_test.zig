//! WaitSet coverage tests.
//!
//! Covers paths not exercised by api_test.zig:
//!   - WakeupList.unregister, WakeupList.register slot-full
//!   - WaitSet infinite-timeout path (condvar.wait)
//!   - WaitSet timedWaitNs condvar-timeout path (lines 174-176)
//!   - WaitSet notified fast-path (lines 161-163)
//!   - WaitSet duplicate attach, get_conditions, detach for all three condition types
//!   - ReadConditionImpl vtable accessors and trigger
//!   - StatusConditionImpl vtable accessors (get/set_enabled_statuses, get_entity, deinit)
//!   - QueryConditionImpl init/deinit, get/set params, match, vtable accessors

const std = @import("std");
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;

const dcps = zzdds.dcps;
const WaitSetImpl = dcps.WaitSetImpl;
const GuardConditionImpl = dcps.GuardConditionImpl;
const ReadConditionImpl = dcps.ReadConditionImpl;
const StatusConditionImpl = dcps.StatusConditionImpl;
const QueryConditionImpl = dcps.QueryConditionImpl;
const DataNotifyFn = dcps.DataNotifyFn;

const time_mod = zzdds.util.time;
const testing = std.testing;

const DURATION_ZERO: DDS.Duration_t = .{ .sec = 0, .nanosec = 0 };
const DURATION_INFINITE: DDS.Duration_t = .{
    .sec = DDS.DURATION_INFINITE_SEC,
    .nanosec = DDS.DURATION_INFINITE_NSEC,
};
// Long enough that the condvar must sleep, short enough to keep the test fast.
const DURATION_10MS: DDS.Duration_t = .{ .sec = 0, .nanosec = 10_000_000 };

// ── Stub Entity vtable ────────────────────────────────────────────────────────

var g_entity_status: DDS.StatusMask = 0;
var stub_entity_sentinel: u8 = 0;

fn entEnable(_: *anyopaque) DDS.ReturnCode_t {
    return DDS.RETCODE_OK;
}
fn entGetSC(_: *anyopaque) DDS.StatusCondition {
    unreachable;
}
fn entGetStatusChanges(_: *anyopaque) DDS.StatusMask {
    return g_entity_status;
}
fn entGetIH(_: *anyopaque) DDS.InstanceHandle_t {
    return 0;
}
fn entNoDeinit(_: *anyopaque) void {}
fn entNoCAbiHandle(_: *anyopaque) *anyopaque {
    unreachable;
}
fn entNoAllocator(_: *anyopaque) std.mem.Allocator {
    unreachable;
}

const stub_entity_vtable = DDS.Entity.Vtable{
    .enable = entEnable,
    .get_statuscondition = entGetSC,
    .get_status_changes = entGetStatusChanges,
    .get_instance_handle = entGetIH,
    .deinit = entNoDeinit,
    .get_c_abi_handle = entNoCAbiHandle,
    .get_allocator = entNoAllocator,
};

fn stubEntity() DDS.Entity {
    return .{ .ptr = &stub_entity_sentinel, .vtable = &stub_entity_vtable };
}

fn getEntityStatus(_: *anyopaque) DDS.StatusMask {
    return g_entity_status;
}

// ── Stub DataReader for ReadCondition / QueryCondition ────────────────────────

var g_has_data: bool = false;
var g_reader_sentinel: u8 = 0;
var g_notify_fn: ?DataNotifyFn = null;

fn readerHasData(_: *anyopaque, _: *const ReadConditionImpl) bool {
    return g_has_data;
}
fn readerAddNotify(_: *anyopaque, n: DataNotifyFn) bool {
    g_notify_fn = n;
    return true;
}
fn readerRemoveNotify(_: *anyopaque, _: *anyopaque) void {
    g_notify_fn = null;
}
fn readerRemoveCondition(_: *anyopaque, _: *anyopaque) void {}
// These tests never exercise "the reader is concurrently tearing down" --
// the stub reader has no real quiesce state at all, so acquire always
// succeeds and release is a no-op.
fn readerQuiesceAcquire(_: *anyopaque) bool {
    return true;
}
fn readerQuiesceRelease(_: *anyopaque) void {}

// DataReader vtable stubs — never called during these tests.
fn drNoop1(_: *anyopaque) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop2(_: *anyopaque) DDS.StatusCondition {
    unreachable;
}
fn drNoop3(_: *anyopaque) DDS.StatusMask {
    unreachable;
}
fn drNoop4(_: *anyopaque) DDS.InstanceHandle_t {
    unreachable;
}
fn drNoop5(_: *anyopaque, _: DDS.SampleStateMask, _: DDS.ViewStateMask, _: DDS.InstanceStateMask) DDS.ReadCondition {
    unreachable;
}
fn drNoop6(_: *anyopaque, _: DDS.SampleStateMask, _: DDS.ViewStateMask, _: DDS.InstanceStateMask, _: [*:0]const u8, _: ?*const DDS.StringSeq) DDS.QueryCondition {
    unreachable;
}
fn drNoop7(_: *anyopaque, _: DDS.ReadCondition) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop8(_: *anyopaque) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop9(_: *anyopaque, _: *const DDS.DataReaderQos) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop10(_: *anyopaque, _: *DDS.DataReaderQos) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop11(_: *anyopaque, _: ?*const DDS.DataReaderListener, _: DDS.StatusMask) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop12(_: *anyopaque) DDS.DataReaderListener {
    unreachable;
}
fn drNoop13(_: *anyopaque) DDS.TopicDescription {
    unreachable;
}
fn drNoop14(_: *anyopaque) DDS.Subscriber {
    unreachable;
}
fn drNoop15(_: *anyopaque, _: *DDS.SampleRejectedStatus) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop16(_: *anyopaque, _: *DDS.LivelinessChangedStatus) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop17(_: *anyopaque, _: *DDS.RequestedDeadlineMissedStatus) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop18(_: *anyopaque, _: *DDS.RequestedIncompatibleQosStatus) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop19(_: *anyopaque, _: *DDS.SubscriptionMatchedStatus) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop20(_: *anyopaque, _: *DDS.SampleLostStatus) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop21(_: *anyopaque, _: *const DDS.Duration_t) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop22(_: *anyopaque, _: ?*DDS.InstanceHandleSeq) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop23(_: *anyopaque, _: *DDS.PublicationBuiltinTopicData, _: DDS.InstanceHandle_t) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop24(_: *anyopaque, _: ?*DDS.OctetSeqSeq, _: ?*DDS.OctetSeq, _: ?*DDS.SampleInfoSeq, _: DDS.InstanceHandle_t, _: DDS.ReadCondition, _: DDS.SampleStateMask, _: DDS.ViewStateMask, _: DDS.InstanceStateMask, _: i32) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop25(_: *anyopaque, _: ?*DDS.OctetSeqSeq, _: ?*DDS.OctetSeq, _: ?*DDS.SampleInfoSeq) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop26(_: *anyopaque, _: ?*DDS.OctetSeqSeq, _: ?*DDS.OctetSeq, _: ?*DDS.SampleInfoSeq, _: ?*const DDS.OctetSeq) DDS.ReturnCode_t {
    unreachable;
}
fn drNoop27(_: *anyopaque, _: bool) DDS.ReturnCode_t {
    unreachable;
}
fn drNoDeinit(_: *anyopaque) void {}
fn drNoCAbiHandle(_: *anyopaque) *anyopaque {
    unreachable;
}
fn drNoAllocator(_: *anyopaque) std.mem.Allocator {
    unreachable;
}
fn drNoAsEntity(_: *anyopaque) DDS.Entity {
    unreachable;
}

const stub_dr_vtable = DDS.DataReader.Vtable{
    .enable = drNoop1,
    .get_statuscondition = drNoop2,
    .get_status_changes = drNoop3,
    .get_instance_handle = drNoop4,
    .create_readcondition = drNoop5,
    .create_querycondition = drNoop6,
    .delete_readcondition = drNoop7,
    .delete_contained_entities = drNoop8,
    .set_qos = drNoop9,
    .get_qos = drNoop10,
    .set_listener = drNoop11,
    .get_listener = drNoop12,
    .get_topicdescription = drNoop13,
    .get_subscriber = drNoop14,
    .get_sample_rejected_status = drNoop15,
    .get_liveliness_changed_status = drNoop16,
    .get_requested_deadline_missed_status = drNoop17,
    .get_requested_incompatible_qos_status = drNoop18,
    .get_subscription_matched_status = drNoop19,
    .get_sample_lost_status = drNoop20,
    .wait_for_historical_data = drNoop21,
    .get_matched_publications = drNoop22,
    .get_matched_publication_data = drNoop23,
    .take_raw = drNoop24,
    .read_raw = drNoop24,
    .take_next_instance_raw = drNoop24,
    .read_next_instance_raw = drNoop24,
    .return_loan_raw = drNoop25,
    .return_loan_raw_failed = drNoop26,
    .set_keep_undecodable = drNoop27,
    .deinit = drNoDeinit,
    .get_c_abi_handle = drNoCAbiHandle,
    .get_allocator = drNoAllocator,
    .as_Entity = drNoAsEntity,
};

fn stubDataReader() DDS.DataReader {
    return .{ .ptr = &g_reader_sentinel, .vtable = &stub_dr_vtable };
}

fn makeRC(a: std.mem.Allocator) !*ReadConditionImpl {
    return ReadConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
}

// ── WakeupList: unregister and slot-full paths ────────────────────────────────

test "WakeupList: unregister removes the handler" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();

    const ws1 = try WaitSetImpl.init(a);
    defer ws1.deinit();
    const ws2 = try WaitSetImpl.init(a);
    defer ws2.deinit();

    const dws1 = ws1.toDDSWaitSet();
    const dws2 = ws2.toDDSWaitSet();
    const cond = gc.toCondition();

    _ = dws1.attach_condition(cond);
    _ = dws2.attach_condition(cond);

    // Detach ws1 — exercises WakeupList.unregister
    _ = dws1.detach_condition(cond);

    // Only ws2 should receive the notification; ws1 must not see it.
    _ = gc.toDDSGuardCondition().set_trigger_value(true);

    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |_b| a.free(_b[0..active._length]);
    };
    const rc = dws2.wait(&active, DURATION_ZERO);
    try testing.expectEqual(DDS.RETCODE_OK, rc);
    try testing.expectEqual(@as(usize, 1), active._length);
}

test "WakeupList: register returns false when all slots are full" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();

    // Fill all 4 WAKEUP_SLOTS by attaching 4 WaitSets.
    var waitsets: [5]*WaitSetImpl = undefined;
    for (&waitsets) |*ws| ws.* = try WaitSetImpl.init(a);
    defer for (waitsets) |ws| ws.deinit();

    const cond = gc.toCondition();
    for (waitsets[0..4]) |ws| _ = ws.toDDSWaitSet().attach_condition(cond);

    // 5th attach: all slots full — register() returns false, and
    // attach_condition() must report that honestly (RETCODE_OUT_OF_RESOURCES)
    // rather than recording a condition it could never be woken by or safely
    // invalidated from. Previously this silently returned RETCODE_OK instead
    // — see vtAttach's own comment on why that was a real dangling-pointer
    // risk (this WaitSet's `conditions` list would hold an entry the
    // condition's own teardown could never reach to remove).
    const dws5 = waitsets[4].toDDSWaitSet();
    const rc5 = dws5.attach_condition(cond);
    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, rc5);

    // The failed attach must roll back cleanly: get_conditions() should
    // report nothing attached, not a half-registered entry.
    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |b| a.free(b[0..active._maximum]);
    };
    const grc = dws5.get_conditions(&active);
    try testing.expectEqual(DDS.RETCODE_OK, grc);
    try testing.expectEqual(@as(usize, 0), active._length);
}

// ── WaitSet: infinite-timeout wait (condvar.wait path) ───────────────────────

test "WaitSet: infinite-timeout wait woken by GuardCondition from thread" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    const dws = ws.toDDSWaitSet();
    _ = dws.attach_condition(gc.toCondition());

    const dds_gc = gc.toDDSGuardCondition();
    const Trigger = struct {
        fn run(cond: DDS.GuardCondition) void {
            time_mod.sleepNs(20 * std.time.ns_per_ms);
            _ = cond.set_trigger_value(true);
        }
    };
    const thr = try std.Thread.spawn(.{}, Trigger.run, .{dds_gc});
    defer thr.join();

    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |_b| a.free(_b[0..active._length]);
    };
    const rc = dws.wait(&active, DURATION_INFINITE);
    try testing.expectEqual(DDS.RETCODE_OK, rc);
    try testing.expectEqual(@as(usize, 1), active._length);
}

// ── WaitSet: condvar timedWaitNs timeout path (lines 174-176) ────────────────

test "WaitSet: timedWait expires inside condvar (not before entering it)" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    _ = ws.toDDSWaitSet().attach_condition(gc.toCondition());

    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |_b| a.free(_b[0..active._length]);
    };
    // 10ms timeout: condition never triggered, so condvar sleeps through the
    // deadline, exercising the timedWaitNs error-catch block.
    const rc = ws.toDDSWaitSet().wait(&active, DURATION_10MS);
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, rc);
    try testing.expectEqual(@as(usize, 0), active._length);
}

// ── WaitSet: notified fast-path (lines 161-163) ──────────────────────────────

test "WaitSet: pre-set notified flag is consumed without sleeping" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    _ = ws.toDDSWaitSet().attach_condition(gc.toCondition());

    // Force notified=true so the first cv_mu check hits the fast path.
    ws.notified = true;

    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |_b| a.free(_b[0..active._length]);
    };
    // GC trigger is false; after the fast path reloops, the deadline (=now) is
    // reached and TIMEOUT is returned.
    const rc = ws.toDDSWaitSet().wait(&active, DURATION_ZERO);
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, rc);
}

// ── WaitSet: duplicate attach ─────────────────────────────────────────────────

test "WaitSet: attaching the same condition twice is idempotent" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    const dws = ws.toDDSWaitSet();
    const cond = gc.toCondition();
    _ = dws.attach_condition(cond);
    _ = dws.attach_condition(cond); // duplicate

    var conditions: DDS.ConditionSeq = .{};
    defer if (conditions._release) {
        if (conditions._buffer) |_b| a.free(_b[0..conditions._length]);
    };
    _ = dws.get_conditions(&conditions);
    // Only one entry despite two attach calls.
    try testing.expectEqual(@as(usize, 1), conditions._length);
}

// ── WaitSet: get_conditions ───────────────────────────────────────────────────

test "WaitSet: get_conditions returns all attached conditions" {
    const a = testing.allocator;

    const gc1 = try GuardConditionImpl.init(a);
    defer gc1.deinit();
    const gc2 = try GuardConditionImpl.init(a);
    defer gc2.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    const dws = ws.toDDSWaitSet();
    _ = dws.attach_condition(gc1.toCondition());
    _ = dws.attach_condition(gc2.toCondition());

    var conditions: DDS.ConditionSeq = .{};
    defer if (conditions._release) {
        if (conditions._buffer) |_b| a.free(_b[0..conditions._length]);
    };
    const rc = dws.get_conditions(&conditions);
    try testing.expectEqual(DDS.RETCODE_OK, rc);
    try testing.expectEqual(@as(usize, 2), conditions._length);
}

// ── WaitSet: attach / detach for ReadCondition ────────────────────────────────

test "WaitSet: attach and detach ReadCondition" {
    const a = testing.allocator;
    g_has_data = false;
    g_notify_fn = null;

    const rc_impl = try makeRC(a);
    defer rc_impl.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    const dws = ws.toDDSWaitSet();
    const cond = rc_impl.toCondition();

    _ = dws.attach_condition(cond);
    try testing.expect(g_notify_fn != null); // add_notify_fn was called

    _ = dws.detach_condition(cond);
    try testing.expect(g_notify_fn == null); // remove_notify_fn was called
}

test "WaitSet: ReadCondition triggers when has_data returns true" {
    const a = testing.allocator;
    g_has_data = true;
    defer {
        g_has_data = false;
    }

    const rc_impl = try makeRC(a);
    defer rc_impl.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    _ = ws.toDDSWaitSet().attach_condition(rc_impl.toCondition());

    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |_b| a.free(_b[0..active._length]);
    };
    const rc = ws.toDDSWaitSet().wait(&active, DURATION_ZERO);
    try testing.expectEqual(DDS.RETCODE_OK, rc);
    try testing.expectEqual(@as(usize, 1), active._length);
}

// ── WaitSet: attach / detach for StatusCondition ──────────────────────────────

test "WaitSet: attach and detach StatusCondition" {
    const a = testing.allocator;
    g_entity_status = 0;

    const sc = try StatusConditionImpl.init(a, stubEntity(), getEntityStatus);
    defer sc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    const dws = ws.toDDSWaitSet();
    const cond = sc.toCondition();
    _ = dws.attach_condition(cond);
    _ = dws.detach_condition(cond);

    // After detach, get_conditions should be empty.
    var conditions: DDS.ConditionSeq = .{};
    defer if (conditions._release) {
        if (conditions._buffer) |_b| a.free(_b[0..conditions._length]);
    };
    _ = dws.get_conditions(&conditions);
    try testing.expectEqual(@as(usize, 0), conditions._length);
}

// ── WaitSet: detach not-found returns PRECONDITION_NOT_MET ───────────────────

test "WaitSet: detaching a condition not in the set returns PRECONDITION_NOT_MET" {
    const a = testing.allocator;

    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();

    const rc = ws.toDDSWaitSet().detach_condition(gc.toCondition());
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, rc);
}

// ── ReadConditionImpl vtable accessors ────────────────────────────────────────

test "ReadConditionImpl: vtable accessors return constructed values" {
    const a = testing.allocator;
    g_has_data = false;

    const rc = try ReadConditionImpl.init(
        a,
        stubDataReader(),
        DDS.READ_SAMPLE_STATE,
        DDS.NEW_VIEW_STATE,
        DDS.ALIVE_INSTANCE_STATE,
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer rc.deinit();

    const dds_rc = rc.toDDSReadCondition();

    try testing.expectEqual(false, dds_rc.get_trigger_value());
    try testing.expectEqual(DDS.READ_SAMPLE_STATE, dds_rc.get_sample_state_mask());
    try testing.expectEqual(DDS.NEW_VIEW_STATE, dds_rc.get_view_state_mask());
    try testing.expectEqual(DDS.ALIVE_INSTANCE_STATE, dds_rc.get_instance_state_mask());
    try testing.expectEqual(
        @intFromPtr(stubDataReader().ptr),
        @intFromPtr(dds_rc.get_datareader().ptr),
    );
}

test "ReadConditionImpl: get_trigger_value reflects has_data_fn" {
    const a = testing.allocator;
    g_has_data = false;

    const rc = try makeRC(a);
    const dds_rc = rc.toDDSReadCondition();
    try testing.expectEqual(false, dds_rc.get_trigger_value());

    g_has_data = true;
    try testing.expectEqual(true, dds_rc.get_trigger_value());

    g_has_data = false;
    dds_rc.deinit(); // exercises vtDeinit via DDS.ReadCondition interface
}

// ── StatusConditionImpl vtable accessors ──────────────────────────────────────

test "StatusConditionImpl: default enabled mask is STATUS_MASK_ANY" {
    const a = testing.allocator;
    g_entity_status = 0;

    const sc = try StatusConditionImpl.init(a, stubEntity(), getEntityStatus);
    defer sc.deinit();

    const dds_sc = sc.toDDSStatusCondition();
    try testing.expectEqual(@as(DDS.StatusMask, 0x7FFF), dds_sc.get_enabled_statuses());
}

test "StatusConditionImpl: set_enabled_statuses narrows the trigger mask" {
    const a = testing.allocator;
    g_entity_status = 0x0001;

    const sc = try StatusConditionImpl.init(a, stubEntity(), getEntityStatus);
    defer sc.deinit();

    const dds_sc = sc.toDDSStatusCondition();

    // Default mask is 0x7FFF; entity_status bit 0x0001 is set → triggered.
    try testing.expectEqual(true, dds_sc.get_trigger_value());

    // Narrow to a mask that excludes bit 0x0001 → no longer triggered.
    _ = dds_sc.set_enabled_statuses(0x0002);
    try testing.expectEqual(@as(DDS.StatusMask, 0x0002), dds_sc.get_enabled_statuses());
    try testing.expectEqual(false, dds_sc.get_trigger_value());
}

test "StatusConditionImpl: get_entity returns the bound entity" {
    const a = testing.allocator;
    g_entity_status = 0;

    const sc = try StatusConditionImpl.init(a, stubEntity(), getEntityStatus);
    defer sc.deinit();

    const entity = sc.toDDSStatusCondition().get_entity();
    try testing.expectEqual(@intFromPtr(stubEntity().ptr), @intFromPtr(entity.ptr));
}

test "StatusConditionImpl: deinit via DDS.StatusCondition vtable" {
    const a = testing.allocator;
    g_entity_status = 0;

    const sc = try StatusConditionImpl.init(a, stubEntity(), getEntityStatus);
    sc.toDDSStatusCondition().deinit(); // exercises vtDeinit
    // No crash = pass (memory freed via allocator).
}

// ── QueryConditionImpl: init / deinit / accessors ────────────────────────────

test "QueryConditionImpl: empty expression init and deinit" {
    const a = testing.allocator;
    g_has_data = false;

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    qc.deinit();
}

test "QueryConditionImpl: vtable accessors return constructed values" {
    const a = testing.allocator;
    g_has_data = false;

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.READ_SAMPLE_STATE,
        DDS.NEW_VIEW_STATE,
        DDS.ALIVE_INSTANCE_STATE,
        "x = 1",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();

    const dds_qc = qc.toDDSQueryCondition();

    try testing.expectEqual(false, dds_qc.get_trigger_value());
    try testing.expectEqual(DDS.READ_SAMPLE_STATE, dds_qc.get_sample_state_mask());
    try testing.expectEqual(DDS.NEW_VIEW_STATE, dds_qc.get_view_state_mask());
    try testing.expectEqual(DDS.ALIVE_INSTANCE_STATE, dds_qc.get_instance_state_mask());
    try testing.expectEqual(
        @intFromPtr(stubDataReader().ptr),
        @intFromPtr(dds_qc.get_datareader().ptr),
    );
    try testing.expectEqualStrings("x = 1", dds_qc.get_query_expression());
}

test "QueryConditionImpl: get_trigger_value reflects has_data_fn" {
    const a = testing.allocator;
    g_has_data = false;

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();

    const dds_qc = qc.toDDSQueryCondition();
    try testing.expectEqual(false, dds_qc.get_trigger_value());
    g_has_data = true;
    defer {
        g_has_data = false;
    }
    try testing.expectEqual(true, dds_qc.get_trigger_value());
}

test "QueryConditionImpl: get_query_parameters and set_query_parameters" {
    const a = testing.allocator;
    g_has_data = false;

    var init_strs: [2][*:0]const u8 = .{ "hello", "world" };
    const initial_params = DDS.StringSeq{ ._buffer = @ptrCast(&init_strs), ._length = 2, ._maximum = 2, ._release = false };

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "",
        initial_params,
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();

    const dds_qc = qc.toDDSQueryCondition();

    const freeStringSeq = struct {
        fn f(seq: DDS.StringSeq, alloc: std.mem.Allocator) void {
            if (!seq._release) return;
            if (seq._buffer) |b| {
                for (b[0..seq._length]) |p| {
                    const s = std.mem.span(p);
                    alloc.free(s.ptr[0 .. s.len + 1]);
                }
                alloc.free(b[0..seq._length]);
            }
        }
    }.f;

    // get_query_parameters returns owned duped strings (dupeZ: len+1 bytes each).
    var out1 = DDS.StringSeq{};
    const rc_get = dds_qc.get_query_parameters(&out1);
    defer freeStringSeq(out1, a);
    try testing.expectEqual(DDS.RETCODE_OK, rc_get);
    try testing.expectEqual(@as(u32, 2), out1._length);
    try testing.expectEqualStrings("hello", std.mem.span(out1._buffer.?[0]));
    try testing.expectEqualStrings("world", std.mem.span(out1._buffer.?[1]));

    // Replace parameters.
    var new_strs: [1][*:0]const u8 = .{"foo"};
    const new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_strs), ._length = 1, ._maximum = 1, ._release = false };
    const rc_set = dds_qc.set_query_parameters(&new_params);
    try testing.expectEqual(DDS.RETCODE_OK, rc_set);

    var out2 = DDS.StringSeq{};
    _ = dds_qc.get_query_parameters(&out2);
    defer freeStringSeq(out2, a);
    try testing.expectEqual(@as(u32, 1), out2._length);
    try testing.expectEqualStrings("foo", std.mem.span(out2._buffer.?[0]));
}

test "QueryConditionImpl: toCondition delegates to embedded ReadConditionImpl" {
    const a = testing.allocator;
    g_has_data = false;

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();

    // toCondition returns the ReadConditionImpl's condition interface.
    const cond = qc.toCondition();
    try testing.expectEqual(false, cond.get_trigger_value());
}

test "QueryConditionImpl: deinit via DDS.QueryCondition vtable" {
    const a = testing.allocator;
    g_has_data = false;

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "y > 0",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    qc.toDDSQueryCondition().deinit(); // exercises vtDeinit
}

test "QueryConditionImpl: matchSample with simple field expression" {
    const a = testing.allocator;
    g_has_data = false;

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "x = 'hello' AND y = 'world'",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();

    var calls: usize = 0;
    const GetField = struct {
        fn batch(ctx: *anyopaque, _: []const u8, names: []const []const u8, out: []zzdds.dcps.filter.FieldResult) bool {
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
            if (names.len != 2) return false;
            out[0].value = .{ .string = "hello" };
            out[1].value = .{ .string = "other" };
            return true;
        }

        fn get(_: *anyopaque, payload: []const u8, field: []const u8, _: []u8) ?zzdds.dcps.filter.FilterValue {
            _ = payload;
            if (std.mem.eql(u8, field, "x"))
                return .{ .string = "hello" };
            return .{ .string = "world" };
        }
    };

    if (qc.parsed_expr == null) return error.SkipZigTest;
    try testing.expect(!qc.matchSample("ignored", .{ .ctx = &calls, .func = GetField.get, .get_fields = GetField.batch }));
    try testing.expectEqual(1, calls);
    // A different registration can still use single-field extraction.
    try testing.expect(qc.matchSample("ignored", .{ .ctx = undefined, .func = GetField.get }));
}

// ── Prior-buffer-free paths ───────────────────────────────────────────────────

test "WaitSet: get_conditions frees prior _release buffer on second call" {
    // Exercises the if (seq._release) free block in vtGetConditions.
    const a = testing.allocator;

    const gc1 = try GuardConditionImpl.init(a);
    defer gc1.deinit();
    const gc2 = try GuardConditionImpl.init(a);
    defer gc2.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();
    const dws = ws.toDDSWaitSet();
    _ = dws.attach_condition(gc1.toCondition());
    _ = dws.attach_condition(gc2.toCondition());

    // First call — allocates a buffer and sets _release=true.
    var seq: DDS.ConditionSeq = .{};
    _ = dws.get_conditions(&seq);
    try testing.expect(seq._release);
    try testing.expectEqual(@as(u32, 2), seq._length);

    // Second call with the same output var — vtGetConditions must free the
    // first buffer before allocating a new one (leak detector catches if not).
    _ = dws.get_conditions(&seq);
    try testing.expectEqual(@as(u32, 2), seq._length);

    // Clean up the second buffer.
    if (seq._buffer) |b| a.free(b[0..seq._maximum]);
}

test "WaitSet: vtWait with two pre-triggered conditions returns both" {
    // Exercises the grow-by-one loop in vtWait for n > 1.
    const a = testing.allocator;

    const gc1 = try GuardConditionImpl.init(a);
    defer gc1.deinit();
    const gc2 = try GuardConditionImpl.init(a);
    defer gc2.deinit();
    _ = gc1.toDDSGuardCondition().set_trigger_value(true);
    _ = gc2.toDDSGuardCondition().set_trigger_value(true);

    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();
    _ = ws.toDDSWaitSet().attach_condition(gc1.toCondition());
    _ = ws.toDDSWaitSet().attach_condition(gc2.toCondition());

    var active: DDS.ConditionSeq = .{};
    defer if (active._release) {
        if (active._buffer) |b| a.free(b[0..active._maximum]);
    };
    const rc = ws.toDDSWaitSet().wait(&active, DURATION_ZERO);
    try testing.expectEqual(DDS.RETCODE_OK, rc);
    try testing.expectEqual(@as(u32, 2), active._length);
}

test "QueryConditionImpl: get_query_parameters frees prior _release buffer on second call" {
    // Exercises the if (seq._release) free block in vtGetParams.
    const a = testing.allocator;
    g_has_data = false;

    var init_strs: [1][*:0]const u8 = .{"alpha"};
    const init_seq = DDS.StringSeq{ ._buffer = @ptrCast(&init_strs), ._length = 1, ._maximum = 1, ._release = false };

    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "",
        init_seq,
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();
    const dds_qc = qc.toDDSQueryCondition();

    const freeStringSeq = struct {
        fn f(seq: DDS.StringSeq, alloc: std.mem.Allocator) void {
            if (!seq._release) return;
            if (seq._buffer) |b| {
                for (b[0..seq._length]) |p| alloc.free(std.mem.span(p).ptr[0 .. std.mem.span(p).len + 1]);
                alloc.free(b[0..seq._maximum]);
            }
        }
    }.f;

    // First call — allocates owned strings, sets _release=true.
    var out: DDS.StringSeq = .{};
    _ = dds_qc.get_query_parameters(&out);
    try testing.expect(out._release);

    // Second call with the same output var — vtGetParams must free the first
    // buffer before allocating the second (leak detector catches if not).
    _ = dds_qc.get_query_parameters(&out);
    try testing.expectEqual(@as(u32, 1), out._length);

    defer freeStringSeq(out, a);
}

test "QueryConditionImpl: set_query_parameters OOM at first alloc preserves old params" {
    const a = testing.allocator;
    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "x = %0",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();
    const dds_qc = qc.toDDSQueryCondition();

    // Establish initial params.
    var p0_strs = [1][*:0]const u8{"7"};
    var p0 = DDS.StringSeq{ ._buffer = @ptrCast(&p0_strs), ._length = 1, ._maximum = 1, ._release = false };
    _ = dds_qc.vtable.set_query_parameters(dds_qc.ptr, &p0);
    try testing.expectEqual(@as(usize, 1), qc.query_parameters.items.len);

    // Fail on alloc 0 (first dupe) — tmp stays empty, OOM returned immediately.
    var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const saved = qc.alloc;
    qc.alloc = fa.allocator();

    var new_strs = [2][*:0]const u8{ "p1", "p2" };
    var new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_strs), ._length = 2, ._maximum = 2, ._release = false };
    const rc = dds_qc.vtable.set_query_parameters(dds_qc.ptr, &new_params);

    qc.alloc = saved;

    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, rc);
    try testing.expectEqual(@as(usize, 1), qc.query_parameters.items.len);
    try testing.expectEqualStrings("7", qc.query_parameters.items[0]);
}

test "QueryConditionImpl: set_query_parameters OOM mid-loop preserves old params" {
    const a = testing.allocator;
    const qc = try QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "x = %0",
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
    defer qc.deinit();
    const dds_qc = qc.toDDSQueryCondition();

    var p0_strs = [1][*:0]const u8{"5"};
    var p0 = DDS.StringSeq{ ._buffer = @ptrCast(&p0_strs), ._length = 1, ._maximum = 1, ._release = false };
    _ = dds_qc.vtable.set_query_parameters(dds_qc.ptr, &p0);

    // fail_index=2: first dupe+append succeed, second dupe fails.
    var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = 2 });
    const saved = qc.alloc;
    qc.alloc = fa.allocator();

    var new_strs = [2][*:0]const u8{ "q1", "q2" };
    var new_params = DDS.StringSeq{ ._buffer = @ptrCast(&new_strs), ._length = 2, ._maximum = 2, ._release = false };
    const rc = dds_qc.vtable.set_query_parameters(dds_qc.ptr, &new_params);

    qc.alloc = saved;

    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, rc);
    try testing.expectEqual(@as(usize, 1), qc.query_parameters.items.len);
    try testing.expectEqualStrings("5", qc.query_parameters.items[0]);
}

test "WaitSet: a nil condition is neither attached nor detached" {
    // A NULL condition from C arrives as the nil.
    const ws = try WaitSetImpl.init(testing.allocator);
    defer ws.deinit();
    const dws = ws.toDDSWaitSet();
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dws.attach_condition(dcps.nil_condition));
    var accepted = true;
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, ws.attachConditionWithRelease(dcps.nil_condition, null, null, &accepted));
    try testing.expect(!accepted);
    try testing.expectEqual(DDS.RETCODE_BAD_PARAMETER, dws.detach_condition(dcps.nil_condition));
    try testing.expectEqual(@as(usize, 0), ws.conditions.items.len);
}

// ── Lifetime and admission ────────────────────────────────────────────────────
//
// docs/design/concurrency/operations.md#waitset-waiting

/// Returns once a wait on `ws` has been admitted.
fn awaitAdmitted(ws: *WaitSetImpl) void {
    while (true) {
        ws.cv_mu.lock();
        const admitted = ws.waiting;
        ws.cv_mu.unlock();
        if (admitted) return;
        std.Thread.yield() catch {};
    }
}

const Waiter = struct {
    ws: DDS.WaitSet,
    timeout: DDS.Duration_t = DURATION_INFINITE,
    rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
    found: u32 = 0,

    fn run(self: *Waiter, alloc: std.mem.Allocator) void {
        var active: DDS.ConditionSeq = .{};
        self.rc = self.ws.wait(&active, self.timeout);
        self.found = active._length;
        if (active._release) if (active._buffer) |b| alloc.free(b[0..active._maximum]);
    }
};

test "WaitSet: shutdown ends a wait in progress with ALREADY_DELETED" {
    const a = testing.allocator;
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();
    var waiter: Waiter = .{ .ws = ws.toDDSWaitSet() };
    const thr = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, a });
    awaitAdmitted(ws);
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().shutdown());
    thr.join();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, waiter.rc);
}

test "WaitSet: destroying a WaitSet a thread waits on ends the wait, then frees it" {
    const a = testing.allocator;
    const ws = try WaitSetImpl.init(a);
    var waiter: Waiter = .{ .ws = ws.toDDSWaitSet() };
    const thr = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, a });
    awaitAdmitted(ws);
    // The waiter holds the WaitSet until it returns; the leak check is the
    // assertion that it is freed then.
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().destroy());
    thr.join();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, waiter.rc);
}

test "WaitSet: after shutdown every operation is ALREADY_DELETED, shutdown again is OK, and its conditions are detached, not deleted" {
    const a = testing.allocator;
    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    const Release = struct {
        var count: usize = 0;
        fn f(_: ?*anyopaque) callconv(.c) void {
            count += 1;
        }
    };
    Release.count = 0;
    try testing.expectEqual(DDS.RETCODE_OK, ws.attachConditionWithRelease(gc.toCondition(), null, Release.f, null));
    const dws = ws.toDDSWaitSet();
    try testing.expectEqual(DDS.RETCODE_OK, dws.shutdown());
    // Its release hook runs when the WaitSet is freed, not at shutdown.
    try testing.expectEqual(@as(usize, 0), Release.count);
    try testing.expectEqual(DDS.RETCODE_OK, dws.shutdown());

    var seq: DDS.ConditionSeq = .{};
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, dws.wait(&seq, DURATION_ZERO));
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, dws.attach_condition(gc.toCondition()));
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, dws.detach_condition(gc.toCondition()));
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, dws.get_conditions(&seq));
    // The condition is still usable.
    try testing.expectEqual(DDS.RETCODE_OK, gc.toDDSGuardCondition().set_trigger_value(true));
    ws.deinit();
    try testing.expectEqual(@as(usize, 1), Release.count);
}

test "WaitSet: a second wait while one is admitted is PRECONDITION_NOT_MET, even with a zero timeout" {
    const a = testing.allocator;
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();
    var waiter: Waiter = .{ .ws = ws.toDDSWaitSet() };
    const thr = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, a });
    awaitAdmitted(ws);
    var seq: DDS.ConditionSeq = .{};
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, ws.toDDSWaitSet().wait(&seq, DURATION_ZERO));
    try testing.expectEqual(DDS.RETCODE_PRECONDITION_NOT_MET, ws.toDDSWaitSet().wait(&seq, DURATION_INFINITE));
    _ = ws.toDDSWaitSet().shutdown();
    thr.join();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, waiter.rc);
}

test "WaitSet: attaching a condition already true wakes a wait in progress" {
    const a = testing.allocator;
    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    _ = gc.toDDSGuardCondition().set_trigger_value(true);
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();
    var waiter: Waiter = .{ .ws = ws.toDDSWaitSet() };
    const thr = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, a });
    awaitAdmitted(ws);
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().attach_condition(gc.toCondition()));
    thr.join();
    try testing.expectEqual(DDS.RETCODE_OK, waiter.rc);
    try testing.expectEqual(@as(u32, 1), waiter.found);
}

test "WaitSet: a condition that becomes true at the deadline or later is a timeout" {
    const a = testing.allocator;
    var sb = zzdds.runtime.ScriptedBackend.init(0);
    var runtime = zzdds.runtime.Runtime.init(sb.clock(), sb.backend(), .{ .mode = .manual });
    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.initHelping(a, &runtime);
    _ = ws.toDDSWaitSet().attach_condition(gc.toCondition());

    // Triggers the guard exactly at the deadline.
    const Trigger = struct {
        timer: zzdds.runtime.Timer,
        gc: DDS.GuardCondition,
        fn fire(t: *zzdds.runtime.Timer, _: *zzdds.runtime.Turn) void {
            const self: *@This() = @fieldParentPtr("timer", t);
            _ = self.gc.set_trigger_value(true);
        }
    };
    var context = zzdds.runtime.Context.init(&runtime, 4);
    var trigger: Trigger = .{ .timer = zzdds.runtime.Timer.init(&context, Trigger.fire), .gc = gc.toDDSGuardCondition() };
    _ = runtime.armTimer(&trigger.timer, DURATION_10MS.nanosec);

    var seq: DDS.ConditionSeq = .{};
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, ws.toDDSWaitSet().wait(&seq, DURATION_10MS));
    // True now: a fresh wait finds it at once.
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().wait(&seq, DURATION_ZERO));
    if (seq._release) if (seq._buffer) |b| a.free(b[0..seq._maximum]);

    ws.deinit();
    context.deinit();
    runtime.releaseOwner();
    while (runtime.getState() != .backend_stopped) _ = runtime.drive(64, 0) catch break;
    runtime.deinit();
}

test "WaitSet: a release hook that destroys the WaitSet while it is being destroyed is safe" {
    const a = testing.allocator;
    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    const Hook = struct {
        fn f(ctx: ?*anyopaque) callconv(.c) void {
            const w: *WaitSetImpl = @ptrCast(@alignCast(ctx.?));
            _ = w.toDDSWaitSet().destroy();
        }
    };
    try testing.expectEqual(DDS.RETCODE_OK, ws.attachConditionWithRelease(gc.toCondition(), ws, Hook.f, null));
    // Torn down once, freed once: the leak and use-after-free checks are
    // the assertions.
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().destroy());
}

test "WaitSet: shutdown runs no release hook, and destroy runs each once, after a wait in progress has returned" {
    const a = testing.allocator;
    const gc = try GuardConditionImpl.init(a);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    const Hook = struct {
        var count: usize = 0;
        fn f(_: ?*anyopaque) callconv(.c) void {
            count += 1;
        }
    };
    Hook.count = 0;
    try testing.expectEqual(DDS.RETCODE_OK, ws.attachConditionWithRelease(gc.toCondition(), null, Hook.f, null));
    var waiter: Waiter = .{ .ws = ws.toDDSWaitSet() };
    const thr = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, a });
    awaitAdmitted(ws);
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().shutdown());
    try testing.expectEqual(@as(usize, 0), Hook.count);
    thr.join();
    try testing.expectEqual(DDS.RETCODE_ALREADY_DELETED, waiter.rc);
    try testing.expectEqual(@as(usize, 0), Hook.count);
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().destroy());
    try testing.expectEqual(@as(usize, 1), Hook.count);
}

/// A StatusCondition whose status, when looked at, moves a manual clock to
/// `at_ns` and reports a status: a scan that crosses that moment.
const CrossingStatus = struct {
    var clock: ?*zzdds.util.time.ManualClock = null;
    var at_ns: i64 = 0;
    var looks: usize = 0;
    fn get(_: *anyopaque) DDS.StatusMask {
        looks += 1;
        // The wait's first look finds nothing.
        if (looks == 1) return 0;
        const c = clock.?;
        const now = c.ns.load(.acquire);
        if (now < at_ns) c.advance(at_ns - now);
        return DDS.DATA_AVAILABLE_STATUS;
    }
};

test "WaitSet: a later look that runs past the deadline is a timeout, though it found a condition true" {
    const a = testing.allocator;
    var sb = zzdds.runtime.ScriptedBackend.init(0);
    var runtime = zzdds.runtime.Runtime.init(sb.clock(), sb.backend(), .{ .mode = .manual });
    CrossingStatus.clock = &sb.clock_state;
    CrossingStatus.at_ns = DURATION_10MS.nanosec;
    CrossingStatus.looks = 0;
    const sc = try StatusConditionImpl.init(a, stubEntity(), CrossingStatus.get);
    defer sc.deinit();
    const ws = try WaitSetImpl.initHelping(a, &runtime);
    _ = ws.toDDSWaitSet().attach_condition(sc.toCondition());

    // Wakes the wait for a second look halfway to the deadline.
    const Waker = struct {
        timer: zzdds.runtime.Timer,
        sc: *StatusConditionImpl,
        fn fire(t: *zzdds.runtime.Timer, _: *zzdds.runtime.Turn) void {
            const self: *@This() = @fieldParentPtr("timer", t);
            self.sc.notifyWakeup();
        }
    };
    var context = zzdds.runtime.Context.init(&runtime, 4);
    var waker: Waker = .{ .timer = zzdds.runtime.Timer.init(&context, Waker.fire), .sc = sc };
    _ = runtime.armTimer(&waker.timer, DURATION_10MS.nanosec / 2);

    var seq: DDS.ConditionSeq = .{};
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, ws.toDDSWaitSet().wait(&seq, DURATION_10MS));
    try testing.expectEqual(@as(usize, 2), CrossingStatus.looks);

    ws.deinit();
    context.deinit();
    runtime.releaseOwner();
    while (runtime.getState() != .backend_stopped) _ = runtime.drive(64, 0) catch break;
    runtime.deinit();
}

// ── QueryCondition parameters ─────────────────────────────────────────────────

fn makeParamQC(a: std.mem.Allocator, expression: []const u8) !*QueryConditionImpl {
    return QueryConditionImpl.init(
        a,
        stubDataReader(),
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        expression,
        DDS.StringSeq{},
        readerHasData,
        &g_reader_sentinel,
        readerAddNotify,
        readerRemoveNotify,
        readerRemoveCondition,
        readerQuiesceAcquire,
        readerQuiesceRelease,
    );
}

fn stringSeq(items: [][*:0]const u8) DDS.StringSeq {
    return .{ ._buffer = items.ptr, ._length = @intCast(items.len), ._maximum = @intCast(items.len), ._release = false };
}

test "QueryCondition: set_query_parameters wakes the WaitSets it is attached to" {
    const a = testing.allocator;
    g_has_data = false;
    const qc = try makeParamQC(a, "");
    defer qc.deinit();
    const ws = try WaitSetImpl.init(a);
    defer ws.deinit();
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().attach_condition(qc.toCondition()));
    // Consumes the wake the attach sent.
    var seq: DDS.ConditionSeq = .{};
    try testing.expectEqual(DDS.RETCODE_TIMEOUT, ws.toDDSWaitSet().wait(&seq, DURATION_ZERO));
    try testing.expect(!ws.notified);

    var params = [_][*:0]const u8{"1"};
    const p = stringSeq(&params);
    try testing.expectEqual(DDS.RETCODE_OK, qc.toDDSQueryCondition().set_query_parameters(&p));
    try testing.expect(ws.notified);
}

test "QueryCondition: the query is evaluated holding the lock set_query_parameters replaces its parameters under" {
    const a = testing.allocator;
    const qc = try makeParamQC(a, "x = %0");
    defer qc.deinit();
    // Built without the content-subscription profile, no query is evaluated.
    if (qc.parsed_expr == null) return error.SkipZigTest;
    var params = [_][*:0]const u8{"1"};
    const p = stringSeq(&params);
    try testing.expectEqual(DDS.RETCODE_OK, qc.toDDSQueryCondition().set_query_parameters(&p));
    const Getter = struct {
        var held: ?bool = null;
        fn func(ctx: *anyopaque, _: []const u8, _: []const u8, _: []u8) ?zzdds.dcps.filter.FilterValue {
            const q: *QueryConditionImpl = @ptrCast(@alignCast(ctx));
            // Called mid-evaluation: the parameters' lock must be held.
            if (q.params_mu.tryLock()) {
                q.params_mu.unlock();
                held = false;
            } else held = true;
            return .{ .int = 1 };
        }
    };
    Getter.held = null;
    const getter: zzdds.dcps.filter.CdrFieldGetter = .{ .ctx = qc, .func = Getter.func };
    try testing.expect(qc.matchSample(&.{}, getter));
    try testing.expectEqual(@as(?bool, true), Getter.held);
}

// ── Leased results under allocation failure ──────────────────────────────────

test "WaitSet: a failed allocation in a hooked attach, a wait or its result holds nothing and runs no hook" {
    var fa = std.testing.FailingAllocator.init(testing.allocator, .{});
    const a = fa.allocator();
    const gc = try GuardConditionImpl.init(testing.allocator);
    defer gc.deinit();
    const ws = try WaitSetImpl.init(a);
    const Hook = struct {
        var count: usize = 0;
        fn f(_: ?*anyopaque) callconv(.c) void {
            count += 1;
        }
    };
    Hook.count = 0;
    const never = std.math.maxInt(usize);

    // The lease's allocation fails: nothing is attached.
    fa.fail_index = fa.alloc_index;
    var accepted = true;
    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, ws.attachConditionWithRelease(gc.toCondition(), null, Hook.f, &accepted));
    try testing.expect(!accepted);
    fa.fail_index = never;
    var seq: DDS.ConditionSeq = .{};
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().get_conditions(&seq));
    try testing.expectEqual(@as(u32, 0), seq._length);

    try testing.expectEqual(DDS.RETCODE_OK, ws.attachConditionWithRelease(gc.toCondition(), null, Hook.f, &accepted));
    try testing.expect(accepted);
    try testing.expectEqual(DDS.RETCODE_OK, gc.toDDSGuardCondition().set_trigger_value(true));

    // The scan's append fails, leased and plain.
    var found: std.ArrayListUnmanaged(dcps.waitset.LeasedCondition) = .empty;
    defer found.deinit(a);
    fa.fail_index = fa.alloc_index;
    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, ws.waitLeased(&found, &DURATION_ZERO));
    try testing.expectEqual(@as(usize, 0), found.items.len);
    fa.fail_index = fa.alloc_index;
    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, ws.toDDSWaitSet().wait(&seq, DURATION_ZERO));
    try testing.expectEqual(@as(u32, 0), seq._length);

    // The plain result's final copy fails after the scan found the condition.
    fa.fail_index = fa.alloc_index + 1;
    fa.resize_fail_index = fa.resize_index;
    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, ws.toDDSWaitSet().wait(&seq, DURATION_ZERO));
    try testing.expectEqual(@as(u32, 0), seq._length);
    fa.fail_index = never;
    fa.resize_fail_index = never;

    // A leased get_conditions that cannot reserve its result.
    fa.fail_index = fa.alloc_index;
    try testing.expectEqual(DDS.RETCODE_OUT_OF_RESOURCES, ws.getConditionsLeased(&found));
    fa.fail_index = never;

    // The wait succeeds: its lease outlives the detach.
    try testing.expectEqual(DDS.RETCODE_OK, ws.waitLeased(&found, &DURATION_ZERO));
    try testing.expectEqual(@as(usize, 1), found.items.len);
    try testing.expectEqual(DDS.RETCODE_OK, ws.toDDSWaitSet().detach_condition(gc.toCondition()));
    try testing.expectEqual(@as(usize, 0), Hook.count);
    dcps.waitset.releaseLeased(found.items);
    try testing.expectEqual(@as(usize, 1), Hook.count);
    ws.deinit();
    try testing.expectEqual(@as(usize, 1), Hook.count);
}
