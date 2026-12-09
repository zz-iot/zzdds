//! Phase 32 on_publication_matched / on_subscription_matched tests.
//!
//! Covers the polling path (get_publication/subscription_matched_status) and the
//! listener path (on_publication/subscription_matched callbacks).  Uses
//! IntraProcessDelivery + DirectDiscovery, which fires discovery callbacks
//! synchronously, on a ManualRuntime that tests settle so the listeners it
//! raises have run: every assertion is deterministic.

const std = @import("std");
const test_domain = @import("test_domain");
const ManualRuntime = @import("manual_runtime").ManualRuntime;
const zzdds = @import("zzdds");
const DDS = @import("zzdds_generated").DDS;
const ZZDDS = zzdds.ZZDDS;

const IntraProcessDelivery = zzdds.intraprocess.IntraProcessDelivery;
const DomainParticipantFactoryImpl = zzdds.dcps.DomainParticipantFactoryImpl;
const DataWriterImpl = zzdds.dcps.DataWriterImpl;
const DataReaderImpl = zzdds.dcps.DataReaderImpl;
const TopicImpl = zzdds.dcps.TopicImpl;
const nil = zzdds.dcps;
const noop_security = zzdds.noop_security.noop_security_plugins;

fn topicDesc(t: DDS.Topic) DDS.TopicDescription {
    return (@as(*TopicImpl, @ptrCast(@alignCast(t.ptr)))).toTopicDescription();
}

const testing = std.testing;

// ── Fixture ───────────────────────────────────────────────────────────────────
// Two separate participants: one on the writer side, one on the reader side.

const Fixture = struct {
    alloc: std.mem.Allocator,
    mr: *ManualRuntime,
    delivery: IntraProcessDelivery,

    t_w: *zzdds.intraprocess.MemoryTransport,
    d_w: *zzdds.intraprocess.DirectDiscovery,
    factory_w: *DomainParticipantFactoryImpl,
    dp_w: DDS.DomainParticipant,
    pub_w: DDS.Publisher,
    topic_w: DDS.Topic,

    t_r: *zzdds.intraprocess.MemoryTransport,
    d_r: *zzdds.intraprocess.DirectDiscovery,
    factory_r: *DomainParticipantFactoryImpl,
    dp_r: DDS.DomainParticipant,
    sub_r: DDS.Subscriber,
    topic_r: DDS.Topic,

    fn init(alloc: std.mem.Allocator) !Fixture {
        const mr = try std.heap.page_allocator.create(ManualRuntime);
        errdefer std.heap.page_allocator.destroy(mr);
        mr.init();
        errdefer mr.deinit();
        var delivery = try IntraProcessDelivery.init(alloc);
        errdefer delivery.deinit();
        const t_w = try delivery.newTransport();
        errdefer t_w.deinit();
        const d_w = try delivery.newDiscovery();
        errdefer d_w.deinit();
        const factory_w = try DomainParticipantFactoryImpl.init(alloc, t_w.transport(), d_w.toDiscovery(), noop_security, .spec_random, .{});
        errdefer factory_w.deinit();
        const dp_w = factory_w.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const pub_w = dp_w.create_publisher(.{}, null, 0);
        const topic_w = dp_w.create_topic("MatchTopic", "MatchType", .{}, null, 0);

        const t_r = try delivery.newTransport();
        errdefer t_r.deinit();
        const d_r = try delivery.newDiscovery();
        errdefer d_r.deinit();
        const factory_r = try DomainParticipantFactoryImpl.init(alloc, t_r.transport(), d_r.toDiscovery(), noop_security, .spec_random, .{});
        errdefer factory_r.deinit();
        const dp_r = factory_r.toDDSFactory().create_participant(test_domain.get(), .{}, null, 0);
        const sub_r = dp_r.create_subscriber(.{}, null, 0);
        const topic_r = dp_r.create_topic("MatchTopic", "MatchType", .{}, null, 0);

        return .{
            .mr = mr,
            .alloc = alloc,
            .delivery = delivery,
            .t_w = t_w,
            .d_w = d_w,
            .factory_w = factory_w,
            .dp_w = dp_w,
            .pub_w = pub_w,
            .topic_w = topic_w,
            .t_r = t_r,
            .d_r = d_r,
            .factory_r = factory_r,
            .dp_r = dp_r,
            .sub_r = sub_r,
            .topic_r = topic_r,
        };
    }

    fn deinit(self: *Fixture) void {
        _ = self.factory_w.toDDSFactory().delete_participant(self.dp_w);
        _ = self.factory_r.toDDSFactory().delete_participant(self.dp_r);
        self.mr.settle();
        self.factory_w.deinit();
        self.factory_r.deinit();
        self.d_w.deinit();
        self.d_r.deinit();
        self.t_w.deinit();
        self.t_r.deinit();
        self.delivery.deinit();
        self.mr.deinit();
        std.heap.page_allocator.destroy(self.mr);
    }

    /// Delivers what was sent so far (a no-op on the default build).
    fn settle(self: *Fixture) void {
        self.mr.settle();
    }
};

// ── Listener helpers ──────────────────────────────────────────────────────────

fn dwOnPubMatched(_: *anyopaque, s: *const DDS.PublicationMatchedStatus, ld: ?*anyopaque) callconv(.c) void {
    @as(*DDS.PublicationMatchedStatus, @ptrCast(@alignCast(ld))).* = s.*;
}
fn drOnSubMatched(_: *anyopaque, s: *const DDS.SubscriptionMatchedStatus, ld: ?*anyopaque) callconv(.c) void {
    @as(*DDS.SubscriptionMatchedStatus, @ptrCast(@alignCast(ld))).* = s.*;
}

fn dwMatchedListener(ctx: *DDS.PublicationMatchedStatus) DDS.DataWriterListener {
    return .{ .listener_data = ctx, .on_publication_matched = dwOnPubMatched };
}
fn drMatchedListener(ctx: *DDS.SubscriptionMatchedStatus) DDS.DataReaderListener {
    return .{ .listener_data = ctx, .on_subscription_matched = drOnSubMatched };
}

// ── Tests: polling path ───────────────────────────────────────────────────────

test "pub_matched: status populated when reader is created after writer" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // Create the writer first; no readers yet.
    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    // No match yet.
    var s = DDS.PublicationMatchedStatus{};
    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 0), s.total_count);
    try testing.expectEqual(@as(i32, 0), s.current_count);

    // Create a matching reader — DirectDiscovery fires synchronously.
    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.current_count);
    try testing.expect(s.last_subscription_handle != 0);
}

test "sub_matched: status populated when writer is created after reader" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // Create the reader first.
    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    var s = DDS.SubscriptionMatchedStatus{};
    _ = dr_raw.vtable.get_subscription_matched_status(dr_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 0), s.total_count);

    // Now create the writer.
    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    _ = dr_raw.vtable.get_subscription_matched_status(dr_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.current_count);
    try testing.expect(s.last_publication_handle != 0);
}

test "pub_matched: total_count accumulates; change resets after read" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    // First reader matches.
    const dr1_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr1_raw);

    var s = DDS.PublicationMatchedStatus{};
    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.total_count_change);
    try testing.expectEqual(@as(i32, 1), s.current_count);
    try testing.expectEqual(@as(i32, 1), s.current_count_change);

    // Reading again resets the change fields.
    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 0), s.total_count_change);
    try testing.expectEqual(@as(i32, 1), s.current_count);
    try testing.expectEqual(@as(i32, 0), s.current_count_change);

    // Second reader matches: total goes to 2.
    const dr2_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr2_raw);

    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 2), s.total_count);
    try testing.expectEqual(@as(i32, 1), s.total_count_change);
    try testing.expectEqual(@as(i32, 2), s.current_count);
    try testing.expectEqual(@as(i32, 1), s.current_count_change);
}

test "pub_matched: current_count decrements when reader is deleted" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();

    // Confirm match.
    var s = DDS.PublicationMatchedStatus{};
    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.current_count);

    // Delete the reader — retracts from discovery, fires onReaderLost.
    _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);
    fx.settle();

    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.total_count); // total never decrements
    try testing.expectEqual(@as(i32, 0), s.current_count);
    try testing.expectEqual(@as(i32, -1), s.current_count_change);
}

test "sub_matched: current_count decrements when writer is deleted" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();

    var s = DDS.SubscriptionMatchedStatus{};
    _ = dr_raw.vtable.get_subscription_matched_status(dr_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.current_count);

    _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);
    fx.settle();

    _ = dr_raw.vtable.get_subscription_matched_status(dr_raw.ptr, &s);
    try testing.expectEqual(@as(i32, 1), s.total_count);
    try testing.expectEqual(@as(i32, 0), s.current_count);
    try testing.expectEqual(@as(i32, -1), s.current_count_change);
}

// ── Tests: listener path ──────────────────────────────────────────────────────

test "pub_matched: listener fires with correct status on match" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var captured = DDS.PublicationMatchedStatus{};
    const listener = dwMatchedListener(&captured);
    const dw_raw = fx.pub_w.create_datawriter(
        fx.topic_w,
        .{},
        listener,
        DDS.PUBLICATION_MATCHED_STATUS,
    );
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    // Listener not yet fired (no reader exists).
    try testing.expectEqual(@as(i32, 0), captured.total_count);

    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    // Listener fired for the match DirectDiscovery made.
    try testing.expectEqual(@as(i32, 1), captured.total_count);
    try testing.expectEqual(@as(i32, 1), captured.total_count_change);
    try testing.expectEqual(@as(i32, 1), captured.current_count);
    try testing.expectEqual(@as(i32, 1), captured.current_count_change);
    try testing.expect(captured.last_subscription_handle != 0);
}

test "pub_matched: listener fires on unmatch when reader deleted" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var captured = DDS.PublicationMatchedStatus{};
    const listener = dwMatchedListener(&captured);
    const dw_raw = fx.pub_w.create_datawriter(
        fx.topic_w,
        .{},
        listener,
        DDS.PUBLICATION_MATCHED_STATUS,
    );
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    try testing.expectEqual(@as(i32, 1), captured.total_count);

    // Reset the capture, then delete the reader.
    captured = .{};
    _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);
    fx.settle();

    // Listener fires with current_count = 0, change = -1.
    try testing.expectEqual(@as(i32, 0), captured.total_count_change); // no new matches
    try testing.expectEqual(@as(i32, 0), captured.current_count);
    try testing.expectEqual(@as(i32, -1), captured.current_count_change);
}

test "sub_matched: listener fires with correct status on match" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var captured = DDS.SubscriptionMatchedStatus{};
    const listener = drMatchedListener(&captured);
    const dr_raw = fx.sub_r.create_datareader(
        topicDesc(fx.topic_r),
        .{},
        listener,
        DDS.SUBSCRIPTION_MATCHED_STATUS,
    );
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    try testing.expectEqual(@as(i32, 0), captured.total_count);

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    try testing.expectEqual(@as(i32, 1), captured.total_count);
    try testing.expectEqual(@as(i32, 1), captured.total_count_change);
    try testing.expectEqual(@as(i32, 1), captured.current_count);
    try testing.expectEqual(@as(i32, 1), captured.current_count_change);
    try testing.expect(captured.last_publication_handle != 0);
}

test "sub_matched: listener fires on unmatch when writer deleted" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var captured = DDS.SubscriptionMatchedStatus{};
    const listener = drMatchedListener(&captured);
    const dr_raw = fx.sub_r.create_datareader(
        topicDesc(fx.topic_r),
        .{},
        listener,
        DDS.SUBSCRIPTION_MATCHED_STATUS,
    );
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    try testing.expectEqual(@as(i32, 1), captured.total_count);

    captured = .{};
    _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);
    fx.settle();

    try testing.expectEqual(@as(i32, 0), captured.total_count_change);
    try testing.expectEqual(@as(i32, 0), captured.current_count);
    try testing.expectEqual(@as(i32, -1), captured.current_count_change);
}

test "pub_matched: last_subscription_handle matches get_matched_subscriptions handle" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);
    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    var s = DDS.PublicationMatchedStatus{};
    _ = dw_raw.vtable.get_publication_matched_status(dw_raw.ptr, &s);

    var handles = DDS.InstanceHandleSeq{};
    defer if (handles._release) {
        if (handles._buffer) |b| alloc.free(b[0..handles._length]);
    };
    _ = dw_raw.vtable.get_matched_subscriptions(dw_raw.ptr, &handles);

    try testing.expectEqual(@as(u32, 1), handles._length);
    try testing.expectEqual(handles._buffer.?[0], s.last_subscription_handle);
}

// ── Listeners installed at creation (zzdds create_datawriter_ex/_ex) ─────────
//
// DirectDiscovery matches synchronously, so an endpoint created after its
// remote counterpart is already known matches *inside* create_datawriter /
// create_datareader (on the shared runtime, its listener is raised once
// settled). A listener installed afterwards (set_listener /
// set_listener_ex) misses that status change: DDS does not report earlier
// status changes to a newly attached listener. These tests pin both halves:
// the race, and that a listener passed at creation (standard or extended)
// sees the match.

fn matchedSubscriptionCount(dw: DDS.DataWriter) !usize {
    var handles = DDS.InstanceHandleSeq{};
    defer handles.deinit(testing.allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dw.vtable.get_matched_subscriptions(dw.ptr, &handles));
    return handles._length;
}

fn matchedPublicationCount(dr: DDS.DataReader) !usize {
    var handles = DDS.InstanceHandleSeq{};
    defer handles.deinit(testing.allocator);
    try testing.expectEqual(DDS.RETCODE_OK, dr.vtable.get_matched_publications(dr.ptr, &handles));
    return handles._length;
}

const ExWriterState = struct {
    matched: DDS.PublicationMatchedStatus = .{},
    ready_calls: usize = 0,
    last_ready: bool = false,
};

fn exOnPubMatched(_: *anyopaque, s: *const DDS.PublicationMatchedStatus, ld: ?*anyopaque) callconv(.c) void {
    @as(*ExWriterState, @ptrCast(@alignCast(ld))).matched = s.*;
}
fn exOnReaderReady(_: DDS.InstanceHandle_t, ready: bool, ld: ?*anyopaque) callconv(.c) void {
    const state: *ExWriterState = @ptrCast(@alignCast(ld));
    state.ready_calls += 1;
    state.last_ready = ready;
}

const ExReaderState = struct {
    matched: DDS.SubscriptionMatchedStatus = .{},
    ready_calls: usize = 0,
    last_ready: bool = false,
};

fn exOnSubMatched(_: *anyopaque, s: *const DDS.SubscriptionMatchedStatus, ld: ?*anyopaque) callconv(.c) void {
    @as(*ExReaderState, @ptrCast(@alignCast(ld))).matched = s.*;
}
fn exOnWriterReady(_: DDS.InstanceHandle_t, ready: bool, ld: ?*anyopaque) callconv(.c) void {
    const state: *ExReaderState = @ptrCast(@alignCast(ld));
    state.ready_calls += 1;
    state.last_ready = ready;
}

fn bestEffortReaderQos() DDS.DataReaderQos {
    var q = DDS.DataReaderQos{};
    q.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    return q;
}

fn bestEffortWriterQos() DDS.DataWriterQos {
    var q = DDS.DataWriterQos{};
    q.reliability.kind = .BEST_EFFORT_RELIABILITY_QOS;
    return q;
}

test "pub_matched: a listener attached after create_datawriter misses a match made during creation" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    // Late listener: the match already happened inside create_datawriter.
    var late = DDS.PublicationMatchedStatus{};
    const dw_late = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_late);
    _ = dw_late.set_listener(dwMatchedListener(&late), DDS.PUBLICATION_MATCHED_STATUS);
    fx.settle();
    try testing.expectEqual(@as(usize, 1), try matchedSubscriptionCount(dw_late));
    try testing.expectEqual(@as(i32, 0), late.total_count);

    // Listener passed at creation: sees it.
    var early = DDS.PublicationMatchedStatus{};
    const dw_early = fx.pub_w.create_datawriter(fx.topic_w, .{}, dwMatchedListener(&early), DDS.PUBLICATION_MATCHED_STATUS);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_early);
    try testing.expectEqual(@as(usize, 1), try matchedSubscriptionCount(dw_early));
    try testing.expectEqual(@as(i32, 1), early.current_count);
}

test "create_datawriter_ex: extended listener sees the match and readiness from creation" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // BEST_EFFORT reader: on_reliable_reader_ready fires at match (no handshake).
    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), bestEffortReaderQos(), null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);

    const zpub = zzdds.asZzddsPublisher(fx.pub_w) orelse return error.TestUnexpectedResult;
    var state = ExWriterState{};
    const dw = zpub.create_datawriter_ex(fx.topic_w, .{}, .{
        .listener_data = &state,
        .on_publication_matched = exOnPubMatched,
        .on_reliable_reader_ready = exOnReaderReady,
    }, DDS.PUBLICATION_MATCHED_STATUS);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw);

    try testing.expect(dw.ptr != zzdds.dcps.NIL_PTR);
    try testing.expectEqual(@as(usize, 1), try matchedSubscriptionCount(dw));
    try testing.expectEqual(@as(i32, 1), state.matched.current_count);
    try testing.expectEqual(@as(usize, 1), state.ready_calls);
    try testing.expect(state.last_ready);
    // The writer is an ordinary DataWriter of this Publisher.
    try testing.expectEqual(fx.pub_w.ptr, dw.get_publisher().ptr);
}

test "create_datareader_ex: extended listener sees the match and readiness from creation" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // BEST_EFFORT writer: on_reliable_writer_ready fires at match (no handshake).
    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, bestEffortWriterQos(), null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);

    const zsub = zzdds.asZzddsSubscriber(fx.sub_r) orelse return error.TestUnexpectedResult;
    var state = ExReaderState{};
    const dr = zsub.create_datareader_ex(topicDesc(fx.topic_r), bestEffortReaderQos(), .{
        .listener_data = &state,
        .on_subscription_matched = exOnSubMatched,
        .on_reliable_writer_ready = exOnWriterReady,
    }, DDS.SUBSCRIPTION_MATCHED_STATUS);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr);

    try testing.expect(dr.ptr != zzdds.dcps.NIL_PTR);
    try testing.expectEqual(@as(usize, 1), try matchedPublicationCount(dr));
    try testing.expectEqual(@as(i32, 1), state.matched.current_count);
    try testing.expectEqual(@as(usize, 1), state.ready_calls);
    try testing.expect(state.last_ready);
    try testing.expectEqual(fx.sub_r.ptr, dr.get_subscriber().ptr);
}

test "asZzddsPublisher/asZzddsSubscriber reject foreign handles; null listener is allowed" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    try testing.expect(zzdds.asZzddsPublisher(zzdds.dcps.nil_publisher) == null);
    try testing.expect(zzdds.asZzddsSubscriber(zzdds.dcps.nil_subscriber) == null);

    const zpub = zzdds.asZzddsPublisher(fx.pub_w).?;
    const dw = zpub.create_datawriter_ex(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw);
    try testing.expect(dw.ptr != zzdds.dcps.NIL_PTR);
    try testing.expectEqual(fx.pub_w.ptr, zpub.as_Publisher().ptr);
}

// ── A re-reported match is counted once ──────────────────────────────────────
//
// The participant can report one writer/reader pair more than once:
// DirectDiscovery re-delivers every known reader whenever a writer is
// announced, and SEDP re-delivers an endpoint whose discovery data changes.
// The matched status must count the pair once, and still drop to zero when
// the remote endpoint goes away.

test "pub_matched: a writer created after a known reader counts it once, and unmatch returns to zero" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dr_raw = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    const dw_a = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_a);
    // A second writer's announcement re-delivers the reader to this participant.
    const dw_b = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_b);

    for ([_]DDS.DataWriter{ dw_a, dw_b }) |dw| {
        var s = DDS.PublicationMatchedStatus{};
        _ = dw.vtable.get_publication_matched_status(dw.ptr, &s);
        try testing.expectEqual(@as(i32, 1), s.current_count);
        try testing.expectEqual(@as(i32, 1), s.total_count);
    }

    _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_raw);
    fx.settle();
    for ([_]DDS.DataWriter{ dw_a, dw_b }) |dw| {
        var s = DDS.PublicationMatchedStatus{};
        _ = dw.vtable.get_publication_matched_status(dw.ptr, &s);
        try testing.expectEqual(@as(i32, 0), s.current_count);
        try testing.expectEqual(@as(i32, 1), s.total_count);
    }
}

test "sub_matched: a reader created after a known writer counts it once, and unmatch returns to zero" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const dw_raw = fx.pub_w.create_datawriter(fx.topic_w, .{}, null, 0);
    fx.settle();
    const dr_a = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_a);
    const dr_b = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr_b);

    for ([_]DDS.DataReader{ dr_a, dr_b }) |dr| {
        var s = DDS.SubscriptionMatchedStatus{};
        _ = dr.vtable.get_subscription_matched_status(dr.ptr, &s);
        try testing.expectEqual(@as(i32, 1), s.current_count);
        try testing.expectEqual(@as(i32, 1), s.total_count);
    }

    _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw_raw);
    fx.settle();
    for ([_]DDS.DataReader{ dr_a, dr_b }) |dr| {
        var s = DDS.SubscriptionMatchedStatus{};
        _ = dr.vtable.get_subscription_matched_status(dr.ptr, &s);
        try testing.expectEqual(@as(i32, 0), s.current_count);
        try testing.expectEqual(@as(i32, 1), s.total_count);
    }
}

// ── Discovery waits for a writer's matched notify ────────────────────────────
//
// create_datawriter makes the protocol writer (which joins the participant's
// active writers) before it registers the writer's matched notify, and only
// then announces it, which is when the writer is matched. A remote reader
// discovered in between must not be matched yet: the RTPS match would be
// added with no notify, the announce's add would then only refresh it, and
// the writer's matched status would never count that reader.

test "pub_matched: a reader discovered while create_datawriter runs is matched by its announce and counted" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    // create_datawriter's first step: the protocol writer joins the
    // participant's active writers.
    const pub_impl: *zzdds.dcps.PublisherImpl = @ptrCast(@alignCast(fx.pub_w.ptr));
    const qos = DDS.DataWriterQos{};
    const parts = try pub_impl.createProtoWriter(fx.topic_w, &qos);

    // DirectDiscovery delivers the new reader to the writer's participant
    // synchronously, inside create_datareader, before the writer's matched
    // notify is registered: discovery must not match it yet.
    const dr = fx.sub_r.create_datareader(topicDesc(fx.topic_r), .{}, null, 0);
    fx.settle();
    try testing.expect(dr.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr);
    try testing.expectEqual(@as(usize, 0), parts.pw.matchedReaderCount());

    // create_datawriter's second step registers the notify and announces the
    // writer, which matches the reader and counts it once.
    var status = DDS.PublicationMatchedStatus{};
    const dw = pub_impl.finishDataWriter(fx.topic_w, &qos, .{
        .listener_data = &status,
        .on_publication_matched = dwOnPubMatched,
    }, DDS.PUBLICATION_MATCHED_STATUS, parts);
    fx.settle();
    try testing.expect(dw.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw);
    try testing.expectEqual(@as(usize, 1), parts.pw.matchedReaderCount());
    try testing.expectEqual(@as(usize, 1), try matchedSubscriptionCount(dw));
    try testing.expectEqual(@as(i32, 1), status.current_count);
    try testing.expectEqual(@as(i32, 1), status.total_count);
}

// ── A sample's publication handle resolves while it can be taken ─────────────
//
// Samples that reach a reader before it has matched their writer are
// buffered, and adding the match delivers them -- before the writer-matched
// callback runs. The publisher GUID must already resolve then.

const GuidCheck = struct {
    dr: DDS.DataReader,
    zdr: ZZDDS.DataReader,
    calls: usize = 0,
    taken: u32 = 0,
    publication_handle: DDS.InstanceHandle_t = DDS.HANDLE_NIL,
    rc: DDS.ReturnCode_t = DDS.RETCODE_ERROR,
    guid: ZZDDS.RtpsGuid = .{},
};

// Takes the sample while it is being delivered and resolves the publisher
// GUID from its own SampleInfo.publication_handle, as an application would.
fn guidCheckOnDataAvailable(check: *GuidCheck, _: DDS.DataReader) void {
    check.calls += 1;
    var payloads = DDS.OctetSeqSeq{};
    var hashes = DDS.OctetSeq{};
    var infos = DDS.SampleInfoSeq{};
    if (check.dr.vtable.take_raw(check.dr.ptr, &payloads, &hashes, &infos, DDS.HANDLE_NIL, zzdds.dcps.nil_readcondition, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, -1) != DDS.RETCODE_OK) return;
    defer _ = check.dr.vtable.return_loan_raw(check.dr.ptr, &payloads, &hashes, &infos);
    check.taken = infos._length;
    if (infos._length == 0) return;
    check.publication_handle = infos._buffer.?[0].publication_handle;
    check.rc = check.zdr.vtable.get_matched_publication_rtps_guid(check.zdr.ptr, check.publication_handle, &check.guid);
}

test "sub data: a sample delivered when its writer is matched already resolves its publisher GUID" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const writer_guid = zzdds.protocol.Guid{
        .prefix = .{ .bytes = @as([12]u8, @splat(0x5a)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 9 }, .entity_kind = 0x03 },
    };
    var check = GuidCheck{ .dr = undefined, .zdr = undefined };
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = fx.sub_r.create_datareader(topicDesc(fx.topic_r), dr_qos, DDS.dataReaderListener(&check, .{
        .on_data_available = guidCheckOnDataAvailable,
    }), DDS.DATA_AVAILABLE_STATUS);
    fx.settle();
    try testing.expect(dr.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr);
    check.dr = dr;
    check.zdr = zzdds.asZzddsDataReader(dr) orelse return error.TestUnexpectedResult;

    // DATA from a writer this reader has not matched yet: ignored by the
    // reader, held (as the participant would) for the match.
    const pr = @as(*zzdds.dcps.DataReaderImpl, @ptrCast(@alignCast(dr.ptr))).proto_reader;
    pr.handleIncomingChange(writer_guid, 1, .{ .seconds = 0, .fraction = 0 }, std.mem.zeroes([16]u8), .borrowed(&.{ 0x00, 0x01, 0x00, 0x00 }), .alive, null, null, null, null);
    fx.settle();
    try testing.expectEqual(@as(usize, 0), check.calls);
    var held = zzdds.rtps.unmatched_cache.UnmatchedCache.init(alloc, .{ .max_bytes = 1 << 20, .max_writers = 8, .max_samples_per_writer = 64, .max_partials_per_writer = 4 });
    defer held.deinit();
    held.put(writer_guid, zzdds.rtps.EntityIds.unknown, &.{
        .kind = .alive,
        .writer_guid = writer_guid,
        .sequence_number = 1,
        .source_timestamp = .{ .seconds = 0, .fraction = 0 },
        .instance_handle = zzdds.rtps.history.INSTANCE_HANDLE_NIL,
        .key_hash = std.mem.zeroes([16]u8),
        .data = &.{ 0x00, 0x01, 0x00, 0x00 },
    }, true, 0, std.time.ns_per_s);

    // Matching the writer delivers it, before the writer-matched callback.
    _ = try pr.addMatchedWriter(&.{
        .guid = writer_guid,
        .handle = 42,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .reliable,
        .prematch = .{ .cache = &held },
    });
    fx.settle();
    try testing.expectEqual(@as(usize, 1), check.calls);
    try testing.expectEqual(@as(u32, 1), check.taken);
    try testing.expectEqual(@as(DDS.InstanceHandle_t, 42), check.publication_handle);
    try testing.expectEqual(DDS.RETCODE_OK, check.rc);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&writer_guid), &check.guid.value);
}

// ── on_sample_lost runs outside the protocol reader's lock ────────────────────
//
// A listener may call back into its own reader. get_matched_publications
// takes the protocol reader's lock, so it deadlocked when on_sample_lost was
// raised while that lock was held (GAP and Heartbeat processing).

const LostCheck = struct {
    dr: DDS.DataReader,
    lost_total: i32 = 0,
    matched_seen: usize = 0,
};

fn lostCheckOnSampleLost(check: *LostCheck, _: DDS.DataReader, status: DDS.SampleLostStatus) void {
    check.lost_total = status.total_count;
    var handles = DDS.InstanceHandleSeq{};
    if (check.dr.vtable.get_matched_publications(check.dr.ptr, &handles) == DDS.RETCODE_OK) {
        check.matched_seen = handles._length;
    }
    // Allocated with the reader's allocator (testing.allocator here).
    if (handles._buffer) |b| testing.allocator.free(b[0..handles._maximum]);
}

test "sample lost: listener may call back into its reader for GAP and Heartbeat losses" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var check = LostCheck{ .dr = undefined };
    var dr_qos = DDS.DataReaderQos{};
    dr_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    const dr = fx.sub_r.create_datareader(topicDesc(fx.topic_r), dr_qos, DDS.dataReaderListener(&check, .{
        .on_sample_lost = lostCheckOnSampleLost,
    }), DDS.SAMPLE_LOST_STATUS);
    fx.settle();
    try testing.expect(dr.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr);
    check.dr = dr;

    const writer_guid = zzdds.protocol.Guid{
        .prefix = .{ .bytes = @as([12]u8, @splat(0x6b)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 7 }, .entity_kind = 0x03 },
    };
    const pr = @as(*zzdds.dcps.DataReaderImpl, @ptrCast(@alignCast(dr.ptr))).proto_reader;
    _ = try pr.addMatchedWriter(&.{
        .guid = writer_guid,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .reliable,
    });
    fx.settle();

    // GAP: SNs 1-2 are irreversibly gone.
    pr.handleGap(writer_guid, 1, .{ .base = 3, .num_bits = 0, .bitmap = std.mem.zeroes([8]u32) });
    fx.settle();
    try testing.expectEqual(@as(i32, 2), check.lost_total);
    try testing.expectEqual(@as(usize, 1), check.matched_seen);

    // Heartbeat whose firstSN is past SNs 3-4: they are gone too.
    const reader_eid = @as(*zzdds.dcps.DataReaderImpl, @ptrCast(@alignCast(dr.ptr))).guid.entity_id;
    pr.handleHeartbeat(writer_guid, reader_eid, 5, 6, 1, true, false);
    fx.settle();
    try testing.expectEqual(@as(i32, 4), check.lost_total);
}

// ── Non-coalescing per-peer match transitions & post-unmatch GUID lookup ─────

const PeerEventRecord = struct {
    kind: enum { match, ready },
    handle: DDS.InstanceHandle_t,
    flag: bool,
    guid: ZZDDS.RtpsGuid = .{ .value = @splat(0) },
    guid_rc: DDS.ReturnCode_t = DDS.RETCODE_NO_DATA,
};

const PeerEventLog = struct {
    dw: ?ZZDDS.DataWriter = null,
    dr: ?ZZDDS.DataReader = null,
    items: [32]PeerEventRecord = undefined,
    len: usize = 0,

    fn record(self: *PeerEventLog, kind: @FieldType(PeerEventRecord, "kind"), handle: DDS.InstanceHandle_t, flag: bool) void {
        if (self.len >= self.items.len) return;
        var entry = PeerEventRecord{
            .kind = kind,
            .handle = handle,
            .flag = flag,
        };
        if (self.dw) |zdw| {
            entry.guid_rc = zdw.vtable.get_matched_subscription_rtps_guid(zdw.ptr, handle, &entry.guid);
        } else if (self.dr) |zdr| {
            entry.guid_rc = zdr.vtable.get_matched_publication_rtps_guid(zdr.ptr, handle, &entry.guid);
        }
        self.items[self.len] = entry;
        self.len += 1;
    }

    fn slice(self: *const PeerEventLog) []const PeerEventRecord {
        return self.items[0..self.len];
    }

    fn onMatch(handle: DDS.InstanceHandle_t, matched: bool, ud: ?*anyopaque) callconv(.c) void {
        const self: *PeerEventLog = @ptrCast(@alignCast(ud.?));
        self.record(.match, handle, matched);
    }

    fn onReady(handle: DDS.InstanceHandle_t, is_ready: bool, ud: ?*anyopaque) callconv(.c) void {
        const self: *PeerEventLog = @ptrCast(@alignCast(ud.?));
        self.record(.ready, handle, is_ready);
    }
};

fn indexOfEvent(events: []const PeerEventRecord, kind: @FieldType(PeerEventRecord, "kind"), guid: ZZDDS.RtpsGuid, flag: bool) ?usize {
    for (events, 0..) |ev, i| {
        if (ev.kind == kind and ev.flag == flag and std.mem.eql(u8, &ev.guid.value, &guid.value)) return i;
    }
    return null;
}

test "on_reader_match_changed: burst matches/unmatches do not coalesce, order with ready, and resolve GUIDs after unmatch" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const zpub = zzdds.asZzddsPublisher(fx.pub_w).?;
    var log = PeerEventLog{};
    const dw = zpub.create_datawriter_ex(fx.topic_w, bestEffortWriterQos(), .{
        .listener_data = &log,
        .on_reader_match_changed = PeerEventLog.onMatch,
        .on_reliable_reader_ready = PeerEventLog.onReady,
    }, 0);
    try testing.expect(dw.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw);
    const zdw = zzdds.asZzddsDataWriter(dw).?;
    log.dw = zdw;
    fx.settle();

    // Burst-create 4 readers before settling: all 4 match before the writer's
    // listener lane drains once, so every peer must still get its own event.
    var readers: [4]DDS.DataReader = undefined;
    var reader_guids: [4]ZZDDS.RtpsGuid = undefined;
    for (0..4) |i| {
        readers[i] = fx.sub_r.create_datareader(topicDesc(fx.topic_r), bestEffortReaderQos(), null, 0);
        try testing.expect(readers[i].ptr != zzdds.dcps.NIL_PTR);
        const zdr = zzdds.asZzddsDataReader(readers[i]).?;
        try testing.expectEqual(DDS.RETCODE_OK, zdr.vtable.get_rtps_guid(zdr.ptr, &reader_guids[i]));
    }
    fx.settle();

    try testing.expectEqual(@as(usize, 8), log.len);
    for (reader_guids) |rg| {
        const m_idx = indexOfEvent(log.slice(), .match, rg, true) orelse return error.TestUnexpectedResult;
        const r_idx = indexOfEvent(log.slice(), .ready, rg, true) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(DDS.RETCODE_OK, log.items[m_idx].guid_rc);
        try testing.expectEqual(DDS.RETCODE_OK, log.items[r_idx].guid_rc);
        try testing.expect(m_idx < r_idx);
    }

    // Burst-delete all 4 readers before settling: ready(false) precedes
    // match(false) for each peer, and GUID lookup still works inside and after
    // the unmatch callback.
    const before_unmatch = log.len;
    for (readers) |dr| {
        try testing.expectEqual(DDS.RETCODE_OK, fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr));
    }
    fx.settle();

    try testing.expectEqual(@as(usize, 16), log.len);
    const unmatch_events = log.slice()[before_unmatch..];
    for (reader_guids) |rg| {
        const r_idx = indexOfEvent(unmatch_events, .ready, rg, false) orelse return error.TestUnexpectedResult;
        const m_idx = indexOfEvent(unmatch_events, .match, rg, false) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(DDS.RETCODE_OK, unmatch_events[r_idx].guid_rc);
        try testing.expectEqual(DDS.RETCODE_OK, unmatch_events[m_idx].guid_rc);
        try testing.expect(r_idx < m_idx);
        var resolved: ZZDDS.RtpsGuid = undefined;
        try testing.expectEqual(
            DDS.RETCODE_OK,
            zdw.vtable.get_matched_subscription_rtps_guid(zdw.ptr, unmatch_events[m_idx].handle, &resolved),
        );
        try testing.expectEqualSlices(u8, &rg.value, &resolved.value);
    }
}

test "on_writer_match_changed: burst matches/unmatches do not coalesce, order with ready, and resolve GUIDs after unmatch" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const zsub = zzdds.asZzddsSubscriber(fx.sub_r).?;
    var log = PeerEventLog{};
    const dr = zsub.create_datareader_ex(topicDesc(fx.topic_r), bestEffortReaderQos(), .{
        .listener_data = &log,
        .on_writer_match_changed = PeerEventLog.onMatch,
        .on_reliable_writer_ready = PeerEventLog.onReady,
    }, 0);
    try testing.expect(dr.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr);
    const zdr = zzdds.asZzddsDataReader(dr).?;
    log.dr = zdr;
    fx.settle();

    var writers: [4]DDS.DataWriter = undefined;
    var writer_guids: [4]ZZDDS.RtpsGuid = undefined;
    for (0..4) |i| {
        writers[i] = fx.pub_w.create_datawriter(fx.topic_w, bestEffortWriterQos(), null, 0);
        try testing.expect(writers[i].ptr != zzdds.dcps.NIL_PTR);
        const zdw = zzdds.asZzddsDataWriter(writers[i]).?;
        try testing.expectEqual(DDS.RETCODE_OK, zdw.vtable.get_rtps_guid(zdw.ptr, &writer_guids[i]));
    }
    fx.settle();

    try testing.expectEqual(@as(usize, 8), log.len);
    for (writer_guids) |wg| {
        const m_idx = indexOfEvent(log.slice(), .match, wg, true) orelse return error.TestUnexpectedResult;
        const r_idx = indexOfEvent(log.slice(), .ready, wg, true) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(DDS.RETCODE_OK, log.items[m_idx].guid_rc);
        try testing.expectEqual(DDS.RETCODE_OK, log.items[r_idx].guid_rc);
        try testing.expect(m_idx < r_idx);
    }

    const before_unmatch = log.len;
    for (writers) |dw| {
        try testing.expectEqual(DDS.RETCODE_OK, fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw));
    }
    fx.settle();

    try testing.expectEqual(@as(usize, 16), log.len);
    const unmatch_events = log.slice()[before_unmatch..];
    for (writer_guids) |wg| {
        const r_idx = indexOfEvent(unmatch_events, .ready, wg, false) orelse return error.TestUnexpectedResult;
        const m_idx = indexOfEvent(unmatch_events, .match, wg, false) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(DDS.RETCODE_OK, unmatch_events[r_idx].guid_rc);
        try testing.expectEqual(DDS.RETCODE_OK, unmatch_events[m_idx].guid_rc);
        try testing.expect(r_idx < m_idx);
    }
}

test "on_reader_match_changed / on_writer_match_changed: set_listener_ex enables and disables per-peer callbacks" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    var w_qos = DDS.DataWriterQos{};
    w_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;
    var r_qos = DDS.DataReaderQos{};
    r_qos.reliability.kind = .RELIABLE_RELIABILITY_QOS;

    const dw = fx.pub_w.create_datawriter(fx.topic_w, w_qos, null, 0);
    var dw_deleted = false;
    defer if (!dw_deleted) {
        _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw);
    };
    const zdw = zzdds.asZzddsDataWriter(dw).?;

    var w_log = PeerEventLog{ .dw = zdw };
    var r_log = PeerEventLog{};

    try testing.expectEqual(DDS.RETCODE_OK, zdw.vtable.set_listener_ex(zdw.ptr, &.{
        .listener_data = &w_log,
        .on_reader_match_changed = PeerEventLog.onMatch,
    }, 0));

    const dr = fx.sub_r.create_datareader(topicDesc(fx.topic_r), r_qos, null, 0);
    const zdr = zzdds.asZzddsDataReader(dr).?;
    r_log.dr = zdr;
    try testing.expectEqual(DDS.RETCODE_OK, zdr.vtable.set_listener_ex(zdr.ptr, &.{
        .listener_data = &r_log,
        .on_writer_match_changed = PeerEventLog.onMatch,
    }, 0));
    fx.settle();

    // Writer saw the reader match; reader had its listener installed after
    // creation, so it sees the subsequent unmatch when dw is deleted.
    try testing.expectEqual(@as(usize, 1), w_log.len);
    try testing.expect(w_log.items[0].flag);
    try testing.expectEqual(DDS.RETCODE_OK, w_log.items[0].guid_rc);

    // Clear the writer's match callback before deleting dr: writer should not
    // record the unmatch, while reader (which still has its callback) records
    // nothing until its own deletion.
    try testing.expectEqual(DDS.RETCODE_OK, zdw.vtable.set_listener_ex(zdw.ptr, &ZZDDS.noop_DataWriterListenerEx, 0));
    try testing.expectEqual(DDS.RETCODE_OK, fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr));
    fx.settle();
    try testing.expectEqual(@as(usize, 1), w_log.len);

    // Re-create a reader with match callback installed from creation, then
    // remove the writer before any handshake completes: reader gets match(true)
    // and match(false) with no spurious ready events.
    r_log = .{};
    const zsub = zzdds.asZzddsSubscriber(fx.sub_r).?;
    const dr2 = zsub.create_datareader_ex(topicDesc(fx.topic_r), r_qos, .{
        .listener_data = &r_log,
        .on_writer_match_changed = PeerEventLog.onMatch,
        .on_reliable_writer_ready = PeerEventLog.onReady,
    }, 0);
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr2);
    r_log.dr = zzdds.asZzddsDataReader(dr2).?;
    fx.settle();

    try testing.expectEqual(DDS.RETCODE_OK, fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw));
    dw_deleted = true;
    fx.settle();

    var dw_guid: ZZDDS.RtpsGuid = undefined;
    // Check both match(true) and match(false) fired for the writer handle.
    var matched_true: usize = 0;
    var matched_false: usize = 0;
    for (r_log.slice()) |ev| {
        if (ev.kind == .match and ev.flag) {
            matched_true += 1;
            dw_guid = ev.guid;
        }
        if (ev.kind == .match and !ev.flag) {
            matched_false += 1;
            try testing.expectEqual(DDS.RETCODE_OK, ev.guid_rc);
            try testing.expectEqualSlices(u8, &dw_guid.value, &ev.guid.value);
        }
    }
    try testing.expectEqual(@as(usize, 1), matched_true);
    try testing.expectEqual(@as(usize, 1), matched_false);
}

test "on_reader_match_changed: peer B handshake cannot flush peer A unmatch ahead of peer A ready(false)" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const zpub = zzdds.asZzddsPublisher(fx.pub_w).?;
    var log = PeerEventLog{};
    const dw = zpub.create_datawriter_ex(fx.topic_w, bestEffortWriterQos(), .{
        .listener_data = &log,
        .on_reader_match_changed = PeerEventLog.onMatch,
        .on_reliable_reader_ready = PeerEventLog.onReady,
    }, 0);
    try testing.expect(dw.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.pub_w.vtable.delete_datawriter(fx.pub_w.ptr, dw);
    const dw_impl: *DataWriterImpl = @ptrCast(@alignCast(dw.ptr));
    const zdw = zzdds.asZzddsDataWriter(dw).?;
    log.dw = zdw;
    fx.settle();

    const guid_a = zzdds.protocol.Guid{
        .prefix = .{ .bytes = @as([12]u8, @splat(0x71)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x04 },
    };
    const guid_b = zzdds.protocol.Guid{
        .prefix = .{ .bytes = @as([12]u8, @splat(0x72)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x04 },
    };
    const rtps_a: ZZDDS.RtpsGuid = .{ .value = std.mem.asBytes(&guid_a).* };
    const rtps_b: ZZDDS.RtpsGuid = .{ .value = std.mem.asBytes(&guid_b).* };

    // Match A (best-effort -> immediately ready) and B (reliable -> awaits handshake).
    _ = try dw_impl.proto_writer.addMatchedReader(&.{
        .guid = guid_a,
        .handle = 101,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .expects_inline_qos = false,
        .reliability = .best_effort,
    });
    _ = try dw_impl.proto_writer.addMatchedReader(&.{
        .guid = guid_b,
        .handle = 102,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .expects_inline_qos = false,
        .reliability = .reliable,
    });
    DataWriterImpl.notifyPublicationMatched(dw_impl);
    fx.settle();
    const start_len = log.len;

    // Remove A deferred (records match(A, false, awaiting_not_ready=true)) without
    // firing ready(A, false) yet, then interleave both B's handshake and A
    // rematching as best-effort (which immediately signals ready(A, true)).
    const deferred_a = dw_impl.proto_writer.removeMatchedReaderDeferred(guid_a) orelse return error.TestUnexpectedResult;
    _ = try dw_impl.proto_writer.addMatchedReader(&.{
        .guid = guid_a,
        .handle = 103,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .expects_inline_qos = false,
        .reliability = .best_effort,
    });
    DataWriterImpl.notifyReaderProtocolReady(dw_impl, guid_b, true);
    DataWriterImpl.notifyPublicationMatched(dw_impl);
    fx.settle();

    // B's ready(true) must have fired, while A's unmatch and subsequent rematch
    // (including its immediate ready(true)) remain held back until ready(A, false).
    try testing.expect(indexOfEvent(log.slice()[start_len..], .ready, rtps_b, true) != null);
    try testing.expect(indexOfEvent(log.slice()[start_len..], .match, rtps_a, false) == null);
    try testing.expect(indexOfEvent(log.slice()[start_len..], .match, rtps_a, true) == null);
    try testing.expect(indexOfEvent(log.slice()[start_len..], .ready, rtps_a, true) == null);

    // Now deliver deferred ready(A, false): order must be ready(A, false) ->
    // match(A, false) -> match(A, true) -> ready(A, true).
    deferred_a.on_ready(deferred_a.ctx, guid_a, false);
    DataWriterImpl.notifyPublicationMatched(dw_impl);
    fx.settle();

    const tail = log.slice()[start_len..];
    const r_false = indexOfEvent(tail, .ready, rtps_a, false) orelse return error.TestUnexpectedResult;
    const m_false = indexOfEvent(tail, .match, rtps_a, false) orelse return error.TestUnexpectedResult;
    const m_rematch = indexOfEvent(tail, .match, rtps_a, true) orelse return error.TestUnexpectedResult;
    const r_rematch = indexOfEvent(tail, .ready, rtps_a, true) orelse return error.TestUnexpectedResult;
    try testing.expect(r_false < m_false);
    try testing.expect(m_false < m_rematch);
    try testing.expect(m_rematch < r_rematch);
}

test "on_writer_match_changed: peer B handshake cannot flush peer A unmatch ahead of peer A ready(false)" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();

    const zsub = zzdds.asZzddsSubscriber(fx.sub_r).?;
    var log = PeerEventLog{};
    const dr = zsub.create_datareader_ex(topicDesc(fx.topic_r), bestEffortReaderQos(), .{
        .listener_data = &log,
        .on_writer_match_changed = PeerEventLog.onMatch,
        .on_reliable_writer_ready = PeerEventLog.onReady,
    }, 0);
    try testing.expect(dr.ptr != zzdds.dcps.NIL_PTR);
    defer _ = fx.sub_r.vtable.delete_datareader(fx.sub_r.ptr, dr);
    const dr_impl: *DataReaderImpl = @ptrCast(@alignCast(dr.ptr));
    const zdr = zzdds.asZzddsDataReader(dr).?;
    log.dr = zdr;
    fx.settle();

    const guid_a = zzdds.protocol.Guid{
        .prefix = .{ .bytes = @as([12]u8, @splat(0x81)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 1 }, .entity_kind = 0x03 },
    };
    const guid_b = zzdds.protocol.Guid{
        .prefix = .{ .bytes = @as([12]u8, @splat(0x82)) },
        .entity_id = .{ .entity_key = .{ 0, 0, 2 }, .entity_kind = 0x03 },
    };
    const rtps_a: ZZDDS.RtpsGuid = .{ .value = std.mem.asBytes(&guid_a).* };
    const rtps_b: ZZDDS.RtpsGuid = .{ .value = std.mem.asBytes(&guid_b).* };

    _ = try dr_impl.proto_reader.addMatchedWriter(&.{
        .guid = guid_a,
        .handle = 201,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .best_effort,
    });
    _ = try dr_impl.proto_reader.addMatchedWriter(&.{
        .guid = guid_b,
        .handle = 202,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .reliable,
    });
    DataReaderImpl.notifySubscriptionMatched(dr_impl);
    fx.settle();
    const start_len = log.len;

    const deferred_a = dr_impl.proto_reader.removeMatchedWriterDeferred(guid_a);
    const ready_a = deferred_a.ready orelse return error.TestUnexpectedResult;
    _ = try dr_impl.proto_reader.addMatchedWriter(&.{
        .guid = guid_a,
        .handle = 203,
        .unicast_locators = &.{},
        .multicast_locators = &.{},
        .reliability = .best_effort,
    });
    DataReaderImpl.notifyWriterProtocolReady(dr_impl, guid_b, true);
    DataReaderImpl.notifySubscriptionMatched(dr_impl);
    fx.settle();

    try testing.expect(indexOfEvent(log.slice()[start_len..], .ready, rtps_b, true) != null);
    try testing.expect(indexOfEvent(log.slice()[start_len..], .match, rtps_a, false) == null);
    try testing.expect(indexOfEvent(log.slice()[start_len..], .match, rtps_a, true) == null);
    try testing.expect(indexOfEvent(log.slice()[start_len..], .ready, rtps_a, true) == null);

    ready_a.on_ready(ready_a.ctx, guid_a, false);
    if (deferred_a.unmatched_fn) |f| f(deferred_a.unmatched_ctx.?, guid_a);
    DataReaderImpl.notifySubscriptionMatched(dr_impl);
    fx.settle();

    const tail = log.slice()[start_len..];
    const r_false = indexOfEvent(tail, .ready, rtps_a, false) orelse return error.TestUnexpectedResult;
    const m_false = indexOfEvent(tail, .match, rtps_a, false) orelse return error.TestUnexpectedResult;
    const m_rematch = indexOfEvent(tail, .match, rtps_a, true) orelse return error.TestUnexpectedResult;
    const r_rematch = indexOfEvent(tail, .ready, rtps_a, true) orelse return error.TestUnexpectedResult;
    try testing.expect(r_false < m_false);
    try testing.expect(m_false < m_rematch);
    try testing.expect(m_rematch < r_rematch);
}
