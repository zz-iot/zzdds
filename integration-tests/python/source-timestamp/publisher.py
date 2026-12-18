#!/usr/bin/env python3
"""integration-tests/python/source-timestamp -- publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from timestamp_event import TimestampEvent
from timestamp_event_zzdds import TimestampEventDataWriter, TimestampEventTypeSupport

SAMPLE_COUNT = 5
WRITE_BASE_SEC = 1000000
DISPOSE_SEC = 2000000
DISPOSE_NSEC = 123456789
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

    if TimestampEventTypeSupport.register(dp, "TimestampEvent") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("TimestampEvent", "TimestampEvent", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: TimestampEvent", flush=True)

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    lock = threading.Lock()
    matched_count = [0]

    class Listener(DDS.DataWriterListener):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with lock:
                matched_count[0] = s.current_count

    dw = pub.create_datawriter(topic, dw_qos, Listener(), DDS.PUBLICATION_MATCHED_STATUS)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: TimestampEvent", flush=True)

    writer = TimestampEventDataWriter(dw)

    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        with lock:
            mc = matched_count[0]
        if mc >= 1:
            break
        if time.monotonic() > deadline:
            print(f"  matched: writer listener={mc} status={writer_matched(dw)}", file=sys.stderr)
            print(f"FAIL: no reader matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    key = TimestampEvent(id=0, seq=0)
    for seq in range(SAMPLE_COUNT):
        ev = TimestampEvent(id=0, seq=seq)
        if writer.write_w_timestamp(ev, 0, WRITE_BASE_SEC + seq, 0) != DDS.RETCODE_OK:
            print(f"FAIL: write_w_timestamp() failed at seq={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote seq={seq} with explicit timestamp sec={WRITE_BASE_SEC + seq}", flush=True)

    if writer.dispose_w_timestamp(key, 0, DISPOSE_SEC, DISPOSE_NSEC) != DDS.RETCODE_OK:
        print("FAIL: dispose_w_timestamp() failed", file=sys.stderr)
        return 1
    print(f"Publisher: disposed instance with explicit timestamp sec={DISPOSE_SEC} nanosec={DISPOSE_NSEC}", flush=True)

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with lock:
            mc = matched_count[0]
        if mc == 0:
            break
        if time.monotonic() > deadline:
            print(f"  matched: writer listener={mc} status={writer_matched(dw)}", file=sys.stderr)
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
