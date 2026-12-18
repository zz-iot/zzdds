#!/usr/bin/env python3
"""integration-tests/python/liveliness-lost -- subscriber."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from liveliness_event_zzdds import LivelinessEventTypeSupport

LEASE_DURATION_SEC = 2
OBSERVE_WINDOW_S = 12.0
MATCH_TIMEOUT_S = 40.0
POLL_PERIOD_S = 0.02


class ReaderState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.matched_count = 0
        self.alive_count = 0
        self.ever_not_alive = False


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def make_listener(state: ReaderState) -> DDS.DataReaderListener:
    class Listener(DDS.DataReaderListener):
        def on_subscription_matched(self, r: DDS.DataReader | None, s: DDS.SubscriptionMatchedStatus) -> None:
            with state.lock:
                state.matched_count = s.current_count

        def on_liveliness_changed(self, r: DDS.DataReader | None, s: DDS.LivelinessChangedStatus) -> None:
            with state.lock:
                state.alive_count = s.alive_count
                if s.alive_count == 0:
                    state.ever_not_alive = True

    return Listener()


def create_reader(
    dp: DDS.DomainParticipant,
    sub: DDS.Subscriber,
    topic_name: str,
    kind: DDS.LivelinessQosPolicyKind,
    state: ReaderState,
) -> DDS.DataReader:
    topic = dp.create_topic(topic_name, "LivelinessEvent", None, None, 0)
    if topic is None:
        print(f"FAIL: create_topic({topic_name}) failed", file=sys.stderr)
        sys.exit(1)
    print(f"Create topic: {topic_name}", flush=True)

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    dr_qos.liveliness.kind = kind
    dr_qos.liveliness.lease_duration.sec = LEASE_DURATION_SEC
    dr_qos.liveliness.lease_duration.nanosec = 0

    dr = sub.create_datareader(
        topic,
        dr_qos,
        make_listener(state),
        DDS.SUBSCRIPTION_MATCHED_STATUS | DDS.LIVELINESS_CHANGED_STATUS,
    )
    if dr is None:
        print(f"FAIL: create_datareader({topic_name}) failed", file=sys.stderr)
        sys.exit(1)
    print(f"Create reader for topic: {topic_name}", flush=True)
    return dr


def main() -> int:
    domain_id = parse_domain(sys.argv[1:])

    factory = ext.DomainParticipantFactory.create()
    if factory is None:
        print("FAIL: DomainParticipantFactory.create() failed", file=sys.stderr)
        return 1

    dp = factory.create_participant(domain_id, None, None, 0)
    if dp is None:
        print(f"FAIL: create_participant() failed on domain {domain_id}", file=sys.stderr)
        return 1

    if LivelinessEventTypeSupport.register(dp, "LivelinessEvent") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    auto_state = ReaderState()
    manual_state = ReaderState()
    _auto_dr = create_reader(
        dp, sub, "AutomaticLivelinessTopic", DDS.LivelinessQosPolicyKind.AUTOMATIC_LIVELINESS_QOS, auto_state
    )
    _manual_dr = create_reader(
        dp,
        sub,
        "ManualByParticipantLivelinessTopic",
        DDS.LivelinessQosPolicyKind.MANUAL_BY_PARTICIPANT_LIVELINESS_QOS,
        manual_state,
    )

    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        with auto_state.lock, manual_state.lock:
            matched = auto_state.matched_count >= 1 and manual_state.matched_count >= 1
        if matched:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: writers never matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    print("Subscriber: both writers matched.", flush=True)

    time.sleep(OBSERVE_WINDOW_S)

    with auto_state.lock:
        auto_not_alive = auto_state.ever_not_alive
    if auto_not_alive:
        print(
            "FAIL: AUTOMATIC reader observed NOT_ALIVE (alive_count dropped to 0) at some point, expected never",
            file=sys.stderr,
        )
        return 1
    print("Subscriber: AUTOMATIC reader never observed NOT_ALIVE, as expected.", flush=True)

    with manual_state.lock:
        manual_not_alive = manual_state.ever_not_alive
    if not manual_not_alive:
        print(
            "FAIL: MANUAL_BY_PARTICIPANT reader never observed NOT_ALIVE despite the writer never asserting liveliness, expected at least once",
            file=sys.stderr,
        )
        return 1
    print("Subscriber: MANUAL_BY_PARTICIPANT reader observed NOT_ALIVE at least once, as expected.", flush=True)

    print("Subscriber: done.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
