#!/usr/bin/env python3
"""integration-tests/python/wait-for-historical-data -- subscriber."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from history_event_zzdds import HistoryEventDataReader, HistoryEventTypeSupport

HISTORICAL_COUNT = 8
LIVE_COUNT = 4
UNMATCHED_WAIT_NSEC = 300_000_000
HISTORICAL_WAIT_TIMEOUT_S = 15
RECEIVE_TIMEOUT_S = 30.0
POLL_PERIOD_S = 0.02
UNPUBLISHED_TOPIC = "HistoryEventUnpublished"


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def reader_matched(dr: DDS.DataReader) -> int:
    status = DDS.SubscriptionMatchedStatus()
    return status.current_count if dr.get_subscription_matched_status(status) == DDS.RETCODE_OK else -1


def wait_for_match(dr: DDS.DataReader) -> bool:
    deadline = time.monotonic() + HISTORICAL_WAIT_TIMEOUT_S
    while time.monotonic() < deadline:
        if reader_matched(dr) > 0:
            return True
        time.sleep(POLL_PERIOD_S)
    return False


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

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.durability.kind = DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    # Unmatched case: no writer on UNPUBLISHED_TOPIC -> returns OK at once.
    unpublished = dp.create_topic(UNPUBLISHED_TOPIC, "HistoryEvent", None, None, 0)
    if unpublished is None:
        print(f"FAIL: create_topic({UNPUBLISHED_TOPIC}) failed", file=sys.stderr)
        return 1
    unmatched_reader = sub.create_datareader(unpublished, dr_qos, None, 0)
    if unmatched_reader is None:
        print(f"FAIL: create_datareader({UNPUBLISHED_TOPIC}) failed", file=sys.stderr)
        return 1
    unmatched_wait = DDS.Duration_t(sec=0, nanosec=UNMATCHED_WAIT_NSEC)
    unmatched_rc = unmatched_reader.wait_for_historical_data(unmatched_wait)
    if unmatched_rc != DDS.RETCODE_OK:
        print(
            f"FAIL: wait_for_historical_data() with no writer matched returned {unmatched_rc}, expected RETCODE_OK",
            file=sys.stderr,
        )
        return 1
    sub.delete_datareader(unmatched_reader)
    print("Subscriber: unmatched check (no writer on its topic) returned OK at once.", flush=True)

    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: HistoryEvent", flush=True)

    reader = HistoryEventDataReader(raw_reader)
    lock = threading.Lock()
    historical_received = [False] * HISTORICAL_COUNT
    live_received = [False] * LIVE_COUNT
    historical_confirmed = [False]
    all_done = threading.Event()
    fail_msg: list[str] = []

    def ready_to_finish() -> bool:
        return historical_confirmed[0] and all(live_received)

    def take_available() -> None:
        while True:
            sample = reader.take()
            if sample is None:
                break
            if not sample.valid_data:
                continue
            seq_num = sample.data.seq_num
            with lock:
                if 0 <= seq_num < HISTORICAL_COUNT:
                    historical_received[seq_num] = True
                elif HISTORICAL_COUNT <= seq_num < HISTORICAL_COUNT + LIVE_COUNT:
                    print(f"LIVE SAMPLE seq_num={seq_num}", flush=True)
                    live_received[seq_num - HISTORICAL_COUNT] = True
                    if ready_to_finish():
                        all_done.set()
                else:
                    fail_msg.append(f"FAIL: unexpected seq_num={seq_num}")
                    all_done.set()
                    return

    class Listener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            take_available()

    if not wait_for_match(raw_reader):
        print(f"FAIL: no writer matched within {HISTORICAL_WAIT_TIMEOUT_S} s", file=sys.stderr)
        return 1

    max_wait = DDS.Duration_t(sec=HISTORICAL_WAIT_TIMEOUT_S, nanosec=0)
    rc = raw_reader.wait_for_historical_data(max_wait)
    if rc != DDS.RETCODE_OK:
        print(f"FAIL: wait_for_historical_data() returned {rc}", file=sys.stderr)
        return 1
    print("Subscriber: wait_for_historical_data() returned", flush=True)

    take_available()
    with lock:
        if fail_msg:
            print(fail_msg[0], file=sys.stderr)
            return 1
        hist_count = sum(1 for v in historical_received if v)
    if hist_count != HISTORICAL_COUNT:
        print(
            f"FAIL: wait_for_historical_data() returned OK but only {hist_count}/{HISTORICAL_COUNT} historical samples were actually received",
            file=sys.stderr,
        )
        return 1
    print(f"HISTORICAL BATCH COMPLETE ({HISTORICAL_COUNT} samples)", flush=True)

    with lock:
        historical_confirmed[0] = True
        already_done = ready_to_finish()
    if already_done:
        all_done.set()
    elif raw_reader.set_listener(Listener(), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    if not all_done.wait(timeout=RECEIVE_TIMEOUT_S):
        print(f"  matched: reader={reader_matched(raw_reader)}", file=sys.stderr)
        print(f"FAIL: did not observe the full live batch within {int(RECEIVE_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    with lock:
        if fail_msg:
            print(fail_msg[0], file=sys.stderr)
            return 1

    sub.delete_datareader(raw_reader)
    print("Subscriber: observed historical batch then live batch correctly.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
