#!/usr/bin/env python3
"""zzdds Python catchup publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from catchup_sample import HistoryEvent
from catchup_sample_zzdds import HistoryEventDataWriter, HistoryEventTypeSupport

HISTORICAL_COUNT = 10
LIVE_COUNT = 5
MATCH_TIMEOUT_S = 15.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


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
    matched_lock = threading.Lock()
    matched_count = [0]

    class WriterListener(DDS.DataWriterListener):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with matched_lock:
                matched_count[0] = s.current_count
            if s.current_count > 0:
                ever_matched.set()
            print(f"on_publication_matched() current_count={s.current_count}")

    raw_writer = pub.create_datawriter(topic, dw_qos, WriterListener(), DDS.PUBLICATION_MATCHED_STATUS)
    if raw_writer is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: HistoryEvent")

    writer = HistoryEventDataWriter(raw_writer)

    for seq in range(HISTORICAL_COUNT):
        if writer.write(HistoryEvent(seq_num=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq_num={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote historical seq_num={seq}")

    if not ever_matched.wait(timeout=MATCH_TIMEOUT_S):
        print(f"FAIL: no reader matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
        return 1
    print("Publisher: reader matched, writing live batch")

    for seq in range(HISTORICAL_COUNT, HISTORICAL_COUNT + LIVE_COUNT):
        if writer.write(HistoryEvent(seq_num=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq_num={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote live seq_num={seq}")

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with matched_lock:
            done = ever_matched.is_set() and matched_count[0] == 0
        if done:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: subscriber did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    print("Publisher: done.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
