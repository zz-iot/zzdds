#!/usr/bin/env python3
"""integration-tests/python/wait-for-historical-data -- publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from history_event import HistoryEvent
from history_event_zzdds import HistoryEventDataWriter, HistoryEventTypeSupport

HISTORICAL_COUNT = 8
LIVE_COUNT = 4
MATCH_TIMEOUT_S = 20.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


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

    if HistoryEventTypeSupport.register(dp, "HistoryEvent") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("HistoryEvent", "HistoryEvent", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: HistoryEvent")

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.durability.kind = DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    ever_matched = threading.Event()
    lock = threading.Lock()
    matched_count = [0]

    class Listener(DDS.DataWriterListener):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with lock:
                matched_count[0] = s.current_count
            if s.current_count > 0:
                ever_matched.set()
            print(f"on_publication_matched() current_count={s.current_count}")

    dw = pub.create_datawriter(topic, dw_qos, Listener(), DDS.PUBLICATION_MATCHED_STATUS)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: HistoryEvent")

    writer = HistoryEventDataWriter(dw)

    seq = 0
    for _ in range(HISTORICAL_COUNT):
        if writer.write(HistoryEvent(seq_num=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq_num={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote historical seq_num={seq}")
        seq += 1

    with lock:
        mc = matched_count[0]
    if mc != 0:
        print(
            "FAIL: reader matched before the historical batch finished writing -- not exercising late-join replay",
            file=sys.stderr,
        )
        return 1
    print("Publisher: historical batch written.", flush=True)

    if not ever_matched.wait(timeout=MATCH_TIMEOUT_S):
        with lock:
            mc = matched_count[0]
        print(f"  matched: writer listener={mc} status={writer_matched(dw)}", file=sys.stderr)
        print(f"FAIL: no reader matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
        return 1
    print("Publisher: reader matched, writing live batch", flush=True)

    for _ in range(LIVE_COUNT):
        if writer.write(HistoryEvent(seq_num=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq_num={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote live seq_num={seq}")
        seq += 1

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with lock:
            mc = matched_count[0]
        if ever_matched.is_set() and mc == 0:
            break
        if time.monotonic() > deadline:
            print(
                f"  matched: writer listener={mc} ever={ever_matched.is_set()} status={writer_matched(dw)}",
                file=sys.stderr,
            )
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
