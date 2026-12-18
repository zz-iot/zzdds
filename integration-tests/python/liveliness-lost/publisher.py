#!/usr/bin/env python3
"""integration-tests/python/liveliness-lost -- publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from liveliness_event import LivelinessEvent
from liveliness_event_zzdds import LivelinessEventDataWriter, LivelinessEventTypeSupport

LEASE_DURATION_SEC = 2
WRITE_PERIOD_S = 0.5
WRITE_COUNT = 16
MATCH_TIMEOUT_S = 40.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


class WriterState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.matched_count = 0
        self.liveliness_lost_count = 0


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def make_listener(state: WriterState) -> DDS.DataWriterListener:
    class Listener(DDS.DataWriterListener):
        def on_liveliness_lost(self, w: DDS.DataWriter | None, s: DDS.LivelinessLostStatus) -> None:
            with state.lock:
                state.liveliness_lost_count += 1

        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with state.lock:
                state.matched_count = s.current_count

    return Listener()


def create_writer(
    dp: DDS.DomainParticipant,
    pub: DDS.Publisher,
    topic_name: str,
    kind: DDS.LivelinessQosPolicyKind,
    state: WriterState,
) -> DDS.DataWriter:
    topic = dp.create_topic(topic_name, "LivelinessEvent", None, None, 0)
    if topic is None:
        print(f"FAIL: create_topic({topic_name}) failed", file=sys.stderr)
        sys.exit(1)
    print(f"Create topic: {topic_name}", flush=True)

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    dw_qos.liveliness.kind = kind
    dw_qos.liveliness.lease_duration.sec = LEASE_DURATION_SEC
    dw_qos.liveliness.lease_duration.nanosec = 0

    dw = pub.create_datawriter(
        topic,
        dw_qos,
        make_listener(state),
        DDS.PUBLICATION_MATCHED_STATUS | DDS.LIVELINESS_LOST_STATUS,
    )
    if dw is None:
        print(f"FAIL: create_datawriter({topic_name}) failed", file=sys.stderr)
        sys.exit(1)
    print(f"Create writer for topic: {topic_name}", flush=True)
    return dw


def writer_matched(dw: DDS.DataWriter) -> int:
    status = DDS.PublicationMatchedStatus()
    return status.current_count if dw.get_publication_matched_status(status) == DDS.RETCODE_OK else -1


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

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    auto_state = WriterState()
    manual_state = WriterState()
    auto_dw = create_writer(
        dp, pub, "AutomaticLivelinessTopic", DDS.LivelinessQosPolicyKind.AUTOMATIC_LIVELINESS_QOS, auto_state
    )
    manual_dw = create_writer(
        dp,
        pub,
        "ManualByParticipantLivelinessTopic",
        DDS.LivelinessQosPolicyKind.MANUAL_BY_PARTICIPANT_LIVELINESS_QOS,
        manual_state,
    )

    auto_writer = LivelinessEventDataWriter(auto_dw)
    manual_writer = LivelinessEventDataWriter(manual_dw)

    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        with auto_state.lock, manual_state.lock:
            matched = auto_state.matched_count >= 1 and manual_state.matched_count >= 1
        if matched:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: readers never matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    print("Publisher: both readers matched.", flush=True)

    for i in range(WRITE_COUNT):
        ev = LivelinessEvent(seq=i)
        if auto_writer.write(ev, 0) != DDS.RETCODE_OK:
            print(f"FAIL: write(AUTOMATIC) failed at seq={i}", file=sys.stderr)
            return 1
        if manual_writer.write(ev, 0) != DDS.RETCODE_OK:
            print(f"FAIL: write(MANUAL_BY_PARTICIPANT) failed at seq={i}", file=sys.stderr)
            return 1
        time.sleep(WRITE_PERIOD_S)
    print("Publisher: write loop done.", flush=True)

    auto_status = DDS.LivelinessLostStatus()
    if auto_dw.get_liveliness_lost_status(auto_status) != DDS.RETCODE_OK:
        print("FAIL: get_liveliness_lost_status(AUTOMATIC) failed", file=sys.stderr)
        return 1
    manual_status = DDS.LivelinessLostStatus()
    if manual_dw.get_liveliness_lost_status(manual_status) != DDS.RETCODE_OK:
        print("FAIL: get_liveliness_lost_status(MANUAL_BY_PARTICIPANT) failed", file=sys.stderr)
        return 1

    with auto_state.lock:
        auto_lost_cb = auto_state.liveliness_lost_count
    if auto_lost_cb != 0 or auto_status.total_count != 0:
        print(
            f"FAIL: AUTOMATIC writer lost liveliness (listener_count={auto_lost_cb}, status.total_count={auto_status.total_count}), expected never",
            file=sys.stderr,
        )
        return 1
    print("Publisher: AUTOMATIC writer never lost liveliness (total_count=0), as expected.", flush=True)

    with manual_state.lock:
        manual_lost_cb = manual_state.liveliness_lost_count
    if manual_lost_cb < 1 or manual_status.total_count < 1:
        print(
            f"FAIL: MANUAL_BY_PARTICIPANT writer never lost liveliness (listener_count={manual_lost_cb}, status.total_count={manual_status.total_count}) despite never asserting it, expected >=1",
            file=sys.stderr,
        )
        return 1
    print(
        f"Publisher: MANUAL_BY_PARTICIPANT writer lost liveliness (total_count={manual_status.total_count}) despite continuous writing, as expected.",
        flush=True,
    )

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with auto_state.lock, manual_state.lock:
            done = auto_state.matched_count == 0 and manual_state.matched_count == 0
            a_mc = auto_state.matched_count
            m_mc = manual_state.matched_count
        if done:
            break
        if time.monotonic() > deadline:
            print(f"  matched: automatic listener={a_mc} status={writer_matched(auto_dw)}", file=sys.stderr)
            print(f"  matched: manual listener={m_mc} status={writer_matched(manual_dw)}", file=sys.stderr)
            print(f"FAIL: subscriber did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    print("Publisher: done.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
