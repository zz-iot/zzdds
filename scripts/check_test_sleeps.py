#!/usr/bin/env python3
"""Reject wall-clock sleeps in deterministic tests.

Existing socket/full-stack tests have a small audited allowlist because they still
depend on real receive threads or SPDP timer ticks. New model/unit tests should
not add sleep loops; use MockTransport delivery rounds or ManualClock instead.
"""

from __future__ import annotations

import pathlib
import sys


ROOT = pathlib.Path(__file__).resolve().parents[1]

ALLOWLIST = {
    # Full UDP loopback tests use receive threads and real sockets. Third
    # sleep added with the same-participant self-matching regression test
    # (a real writer+reader on one participant, waiting for real SPDP/SEDP
    # discovery to complete before writing) -- same category as the other
    # two, not a new one. Two more sleeps added with the generic
    # DDS.DataWriter.write_raw/DDS.DataReader.take_raw diagnostic tests (real
    # SPDP/SEDP match polling, real take_raw polling) -- both consolidated
    # into one shared helper each (waitForRawOpMatch/waitForRawOpTake),
    # called from both of that pair's tests, so this is 2 new call sites for
    # 2 tests rather than 4.
    "test/dcps/loopback_test.zig": (5, "UDP loopback receive/discovery polling"),
    # The generated Zig take_view over a live reader on the real stack (the
    # Zig counterpart of the C and C++ view smoke tests): one poll for the
    # same-participant reader to match before writing, one for the sample
    # to arrive.
    "test/dcps/view_take_test.zig": (2, "real-stack match and take_view polling"),
    # Real UDP loopback TypeLookup tests: polling for the TypeLookup client's
    # comparison, which follows SPDP discovery and a request/reply round trip
    # on the real background threads, then for the endpoints to match; and,
    # for a type registered late, for SEDP to discover the remote writer
    # first, then for the comparison.
    "test/dcps/type_lookup_loopback_test.zig": (5, "UDP loopback TypeLookup comparison, match and INCONSISTENT_TOPIC polling"),
    # Real UDP loopback WLP tests: polling for SEDP match completion, and
    # polling get_liveliness_changed_status while the real background
    # checkTimers() thread (real wall-clock, not ManualClock -- WLP's
    # periodic driver and the reader-side lease-expiry check both need a
    # real timer thread ticking to prove the wire mechanism actually works,
    # not just the local bookkeeping) drives WLP sends and lease expiry.
    # 3 positive-test assert loops were consolidated into one shared
    # assertUntilAlive() poll helper (Valgrind-slowdown robustness), reducing
    # this file's raw sleepNs count from 6 to 4 despite adding a 3rd positive
    # test (BEST_EFFORT-matched-reader, a Greptile-reported regression).
    "test/dcps/wlp_loopback_test.zig": (4, "UDP loopback WLP match/liveliness-status polling"),
    # MockTransport avoids sockets, but SPDP timer threads still announce on
    # intervals. 15th sleep added with the writer-discovered-before-reader
    # retroactive-match regression test (polling discovered_writers via real
    # SPDP/SEDP timer-thread announcements) -- same category as the rest.
    # 16th sleep added with the on_reliable_writer_ready full-stack test
    # (test_service_round_trip.zig's zzdds-side counterpart): same
    # net.deliverAll()-in-a-loop SPDP/SEDP polling pattern as every other
    # test in this file, not a new category. 17th/18th added with the
    # reentrancy regression test for the participant.mu-held-during-callback
    # bug (PR #90 Greptile review): one in its background-thread discovery
    # driver (same net.deliverAll()-in-a-loop pattern), one in the main
    # thread's bounded wait for that thread to finish -- a real background
    # thread is required here (the callback's reentrant call runs
    # synchronously inside net.deliverAll(), so driving discovery on the
    # test's own thread would hang it forever if the fix ever regresses).
    # 19th/20th added with the onParticipantLost coverage test (kcov showed
    # 0% on that whole sweep): same match-then-wait polling pattern as the
    # on_reliable_writer_ready test above, plus a second wait for the
    # reader's own checkLeases() to notice the (deliberately shortened)
    # remote lease expiring after the writer participant is deleted.
    # 21st/22nd/23rd added with the disabled-DataWriter-never-announces
    # regression test (PR #91, Entity::enable()): a window proving no
    # spurious match occurs while disabled, a second window proving a
    # control (enabled-by-default) writer on the same participant DOES match
    # in that same window (so the first window's lack of a match is real,
    # not a broken mock network), and a third window proving enable()
    # retroactively triggers the deferred announce and a real match follows
    # -- same net.deliverAll()-in-a-loop SPDP/SEDP polling pattern as every
    # other test in this file.
    # 24th added with the create-again-after-deleting tests: one shared
    # pumpUntil() helper, the same net.deliverAll()-in-a-loop polling.
    "test/dcps/mock_loopback_test.zig": (24, "SPDP timer-thread discovery polling"),
    # Same MockNetwork/MockTransport-with-real-SPDP-timer-thread pattern as
    # mock_loopback_test.zig above -- see that file's own rationale. This
    # file's 5 sleeps, across its two full-stack scenarios: the baseline
    # write-after-match test has 2 (a match-wait polling loop, a
    # data-delivery polling loop); the genuinely-late-VOLATILE-joiner guard
    # has 3 (an added fixed 5-round idle-settle loop before the reader is
    # created, so the "late" join is genuinely late rather than a timing
    # artifact, plus its own match-wait and data-delivery polling loops).
    "test/dcps/discovery_race_test.zig": (5, "SPDP timer-thread discovery polling"),
    # API and WaitSet tests intentionally wake waits from another thread.
    "test/dcps/api_test.zig": (1, "threaded WaitSet wakeup"),
    "test/dcps/waitset_test.zig": (1, "threaded WaitSet wakeup"),
    # set_listener replacement completion: a callback really blocks on the
    # writer's thread while set_listener on another thread must wait for it,
    # so the test polls, with a bound, for each thread to reach its step.
    # One shared helper (awaitTrue).
    "test/dcps/listener_replacement_test.zig": (1, "threaded set_listener-waits-for-callback polling"),
    # set_qos ordering: a listener's set_qos really runs on another thread
    # (as on a hosted worker) while the outer set_qos is paused after
    # preparing; with the fix it blocks until the outer one finishes, so the
    # outer waits for it only up to a bound before continuing. One shared
    # helper (awaitFlag).
    "test/dcps/match_generation_test.zig": (1, "threaded set_qos-during-set_qos bounded wait"),
    # TCP transport tests exercise real listener/connection threads.
    "test/transport/tcp_transport_test.zig": (1, "TCP listener thread startup"),
    # Regression test for deinit() reentrancy from the participant's own
    # background timer thread: needs the real timer thread to notice a real
    # DEADLINE expiry (ManualClock only ever advances from the calling test
    # thread, so it can't reach this path), polled with a bounded timeout.
    # Second sleep in the same test: a fixed post-completion delay giving
    # the detached timer thread (see deinit()'s self-reentrant/detach path)
    # real time to finish its own deferred alloc.destroy() before this test
    # function returns -- without it, that still-in-flight background
    # thread activity can race the next test (or this file's own final leak
    # check) on testing.allocator's shared state. See that sleep's own
    # comment for the full story (confirmed via repeated local Valgrind
    # reproduction, not just theory).
    "test/dcps/participant_vtable_test.zig": (2, "timer-thread self-delete polling + post-detach settle"),
    # Concurrent wait()-vs-attach/delete-entity/detach cycling test: a real
    # (if small) backoff, not a pure busy-spin, so its worker thread doesn't
    # hammer ws.mu at native CPU-bound frequency. Confirmed necessary, not
    # just nice-to-have -- under Valgrind (20-50x slower), the zero-backoff
    # version combined with 50 real DDS entity lifecycles blew through CI's
    # Valgrind job timeout without even finishing this one test.
    "test/dcps/waitset_lifecycle_test.zig": (1, "concurrent wait()-vs-entity-cycling backoff, avoids Valgrind CI timeout"),
}

PATTERNS = (
    "time_mod.sleepNs",
    "zzdds.util.time.sleepNs",
    "std.time.sleep",
    "std.Thread.sleep",
)


def code_before_line_comment(line: str) -> str:
    return line.split("//", 1)[0]


def main() -> int:
    offenders: list[str] = []
    allowed_counts = {rel: 0 for rel in ALLOWLIST}
    for path in sorted((ROOT / "test").rglob("*.zig")):
        rel = path.relative_to(ROOT).as_posix()
        for lineno, line in enumerate(path.read_text().splitlines(), 1):
            code = code_before_line_comment(line)
            if any(pattern in code for pattern in PATTERNS):
                if rel in ALLOWLIST:
                    allowed_counts[rel] += 1
                else:
                    offenders.append(f"{rel}:{lineno}: {line.strip()}")

    for rel, (expected, reason) in ALLOWLIST.items():
        got = allowed_counts[rel]
        if got != expected:
            offenders.append(
                f"{rel}: expected {expected} audited sleep(s), found {got} ({reason})"
            )

    if offenders:
        print("Wall-clock sleep found in deterministic tests:", file=sys.stderr)
        for offender in offenders:
            print(f"  {offender}", file=sys.stderr)
        print(
            "\nUse ManualClock/MockTransport delivery, or update the audited allowlist count with a rationale.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
