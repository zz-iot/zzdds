//! A participant's discovery status and its readiness wait
//! (docs/design/broker/api.md "Readiness and status signatures", "What
//! ready means", "Readiness wait"). The broker client publishes a whole
//! status at a time; a reader copies the latest. A change bumps the
//! revision and settles the waits it decides: READY satisfies them, FAILED
//! fails them.

const std = @import("std");
const Mutex = @import("../util/mutex.zig").Mutex;
const Condvar = @import("../util/condvar.zig").Condvar;
const waiter_mod = @import("../protocol/waiter.zig");
const runtime_mod = @import("../runtime/core.zig");
const config_mod = @import("../config/schema.zig");

pub const Phase = enum {
    disabled,
    waiting_for_enable,
    connecting,
    introducing,
    registering,
    synchronizing,
    ready,
    /// An automatic retry is scheduled.
    backoff,
    /// Progress needs external correction, or cannot continue as things
    /// are.
    failed,
};

pub const Failure = enum {
    no_failure,
    transport_failure,
    timeout,
    incompatible,
    unauthorized,
    owner_conflict,
    limit,
    message_too_large,
    local_resource_failure,
    protocol_failure,
    backend_failure,
    registration_rejected,
};

pub const Status = struct {
    /// Bumped by each change, over the participant's lifetime.
    revision: u64 = 0,
    phase: Phase = .disabled,
    ready: bool = false,
    view: config_mod.BrokerViewPolicy = .all,
    view_complete: bool = false,
    retry_pending: bool = false,
    failure: Failure = .no_failure,
    /// Without a session, the session fields are zero.
    has_session: bool = false,
    broker_epoch: [16]u8 = @splat(0),
    session_id: [16]u8 = @splat(0),
    owner_generation: u64 = 0,
    view_generation: u64 = 0,
    pending_local_records: u64 = 0,
    rejected_local_records: u64 = 0,
};

pub const WaitResult = enum {
    ready,
    timed_out,
    /// FAILED: no automatic recovery.
    failed,
    /// FAILED for a local capacity refusal.
    out_of_resources,
    /// The participant closed.
    closed,
};

pub const Cell = struct {
    mu: Mutex = .{},
    /// Signalled as each wait leaves, for `close`.
    left: Condvar = .{},
    status: Status,
    waits: std.DoublyLinkedList = .{},
    /// Waits begun and not yet returned.
    active: usize = 0,
    closed: bool = false,

    const Wait = struct {
        node: std.DoublyLinkedList.Node = .{},
        waiter: *waiter_mod.Waiter,
        /// Set with a failed outcome: the failure that ended the wait.
        failure: Failure = .no_failure,
    };

    pub fn init(status: Status) Cell {
        return .{ .status = status };
    }

    pub fn deinit(self: *Cell) void {
        std.debug.assert(self.active == 0);
        self.mu.deinit();
    }

    /// A copy of the current status.
    pub fn get(self: *Cell) Status {
        self.mu.lock();
        defer self.mu.unlock();
        return self.status;
    }

    /// Makes `next` current, its revision aside: if it differs, the
    /// revision advances, and the waits it decides are settled. Nothing
    /// once closed.
    pub fn publish(self: *Cell, next: Status) void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.closed) return;
        var s = next;
        s.revision = self.status.revision;
        if (std.meta.eql(s, self.status)) return;
        s.revision +%= 1;
        self.status = s;
        const outcome: waiter_mod.Outcome = if (s.ready) .satisfied else if (s.phase == .failed) .part_failed else return;
        var it = self.waits.first;
        while (it) |n| : (it = n.next) {
            const w: *Wait = @fieldParentPtr("node", n);
            if (outcome == .part_failed and w.failure == .no_failure) w.failure = s.failure;
            w.waiter.settleFailure(outcome);
        }
    }

    /// Waits until the status is READY, `timeout_ns` (null: indefinitely),
    /// helping a manual `runtime` meanwhile. FAILED, already or once it
    /// comes, ends the wait; zero only checks.
    pub fn wait(self: *Cell, runtime: ?*runtime_mod.Runtime, timeout_ns: ?i64) WaitResult {
        var waiter = waiter_mod.Waiter.init(runtime, timeout_ns);
        defer waiter.deinit();
        var w: Wait = .{ .waiter = &waiter };
        {
            self.mu.lock();
            defer self.mu.unlock();
            if (self.closed) return .closed;
            if (self.status.ready) return .ready;
            if (self.status.phase == .failed) return failedResult(self.status.failure);
            self.waits.append(&w.node);
            self.active += 1;
        }
        const outcome = waiter.wait();
        self.mu.lock();
        self.waits.remove(&w.node);
        self.active -= 1;
        if (self.closed and self.active == 0) self.left.broadcast();
        self.mu.unlock();
        return switch (outcome) {
            .satisfied => .ready,
            .timed_out => .timed_out,
            .part_failed => failedResult(w.failure),
            .closed => .closed,
        };
    }

    fn failedResult(failure: Failure) WaitResult {
        return if (failure == .local_resource_failure) .out_of_resources else .failed;
    }

    /// The participant closes: waits end `closed`, and this returns once
    /// each has. Nothing is published after.
    pub fn close(self: *Cell) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.closed = true;
        var it = self.waits.first;
        while (it) |n| : (it = n.next) {
            const w: *Wait = @fieldParentPtr("node", n);
            w.waiter.settle(.closed);
        }
        while (self.active != 0) self.left.wait(&self.mu);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a change advances the revision; the same status again does not" {
    var cell: Cell = .init(.{ .phase = .waiting_for_enable });
    defer cell.deinit();
    try testing.expectEqual(@as(u64, 0), cell.get().revision);
    cell.publish(.{ .phase = .connecting });
    try testing.expectEqual(@as(u64, 1), cell.get().revision);
    // The revision a publisher passes is not taken.
    cell.publish(.{ .phase = .connecting, .revision = 40 });
    try testing.expectEqual(@as(u64, 1), cell.get().revision);
    cell.publish(.{ .phase = .introducing });
    const s = cell.get();
    try testing.expectEqual(@as(u64, 2), s.revision);
    try testing.expectEqual(Phase.introducing, s.phase);
}

test "a wait returns at once when ready or failed, and a zero wait only checks" {
    var cell: Cell = .init(.{ .phase = .connecting });
    defer cell.deinit();
    try testing.expectEqual(WaitResult.timed_out, cell.wait(null, 0));
    cell.publish(.{ .phase = .failed, .failure = .unauthorized });
    try testing.expectEqual(WaitResult.failed, cell.wait(null, 0));
    cell.publish(.{ .phase = .failed, .failure = .local_resource_failure });
    try testing.expectEqual(WaitResult.out_of_resources, cell.wait(null, null));
    cell.publish(.{ .phase = .ready, .ready = true });
    try testing.expectEqual(WaitResult.ready, cell.wait(null, 0));
}

const Publisher = struct {
    fn run(cell: *Cell, statuses: []const Status) void {
        // Until the wait is registered: it must be settled, not checked.
        while (true) {
            cell.mu.lock();
            const registered = cell.active != 0;
            cell.mu.unlock();
            if (registered) break;
            std.Thread.yield() catch {};
        }
        for (statuses) |s| cell.publish(s);
    }
};

test "a wait follows the status through recovery to READY" {
    var cell: Cell = .init(.{ .phase = .connecting });
    defer cell.deinit();
    const t = try std.Thread.spawn(.{}, Publisher.run, .{ &cell, &[_]Status{
        .{ .phase = .backoff, .failure = .timeout, .retry_pending = true },
        .{ .phase = .synchronizing, .has_session = true },
        .{ .phase = .ready, .ready = true, .has_session = true, .view_complete = true },
    } });
    defer t.join();
    try testing.expectEqual(WaitResult.ready, cell.wait(null, null));
}

test "FAILED ends a wait in progress with its failure" {
    var cell: Cell = .init(.{ .phase = .connecting });
    defer cell.deinit();
    const t = try std.Thread.spawn(.{}, Publisher.run, .{
        &cell,
        &[_]Status{
            .{ .phase = .failed, .failure = .local_resource_failure },
            // A later status does not change how the wait ended.
            .{ .phase = .failed, .failure = .incompatible },
        },
    });
    defer t.join();
    try testing.expectEqual(WaitResult.out_of_resources, cell.wait(null, null));
}

fn closeWhenWaiting(cell: *Cell) void {
    Publisher.run(cell, &.{});
    cell.close();
}

test "closing ends the waits in progress, and returns once they have left" {
    var cell: Cell = .init(.{ .phase = .connecting });
    defer cell.deinit();
    const t = try std.Thread.spawn(.{}, closeWhenWaiting, .{&cell});
    try testing.expectEqual(WaitResult.closed, cell.wait(null, null));
    t.join();
    try testing.expectEqual(@as(usize, 0), cell.active);
    // Once closed: no wait begins, and nothing is published.
    try testing.expectEqual(WaitResult.closed, cell.wait(null, 0));
    cell.publish(.{ .phase = .ready, .ready = true });
    try testing.expect(!cell.get().ready);
}

test "a wait not made ready by its deadline times out" {
    var cell: Cell = .init(.{ .phase = .connecting });
    defer cell.deinit();
    try testing.expectEqual(WaitResult.timed_out, cell.wait(null, std.time.ns_per_ms));
    try testing.expectEqual(@as(usize, 0), cell.active);
}
