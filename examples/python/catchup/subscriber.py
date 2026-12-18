#!/usr/bin/env python3
"""zzdds Python catchup subscriber."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from catchup_sample_zzdds import HistoryEventDataReader, HistoryEventTypeSupport

HISTORICAL_COUNT = 10
LIVE_COUNT = 5
HISTORICAL_WAIT_TIMEOUT_S = 10
RECEIVE_TIMEOUT_S = 30.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def wait_for_match(raw_reader: DDS.DataReader) -> bool:
    deadline = time.monotonic() + HISTORICAL_WAIT_TIMEOUT_S
    while time.monotonic() < deadline:
        matched = DDS.SubscriptionMatchedStatus()
        if raw_reader.get_subscription_matched_status(matched) == DDS.RETCODE_OK and matched.current_count > 0:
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

    lock = threading.Lock()
    historical_received = [False] * HISTORICAL_COUNT
    live_received = [False] * LIVE_COUNT
    historical_confirmed = [False]
    failed = [False]
    all_done = threading.Event()

    def ready_to_finish() -> bool:
        return historical_confirmed[0] and all(live_received)

    def take_available(reader: HistoryEventDataReader) -> bool:
        became_done = False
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
                    print(f"LIVE SAMPLE seq_num={seq_num}")
                    live_received[seq_num - HISTORICAL_COUNT] = True
                    if not all_done.is_set() and not became_done and ready_to_finish():
                        became_done = True
                else:
                    print(f"FAIL: unexpected seq_num={seq_num}", file=sys.stderr)
                    failed[0] = True
                    return True
        return became_done

    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: HistoryEvent")
    reader = HistoryEventDataReader(raw_reader)

    if not wait_for_match(raw_reader):
        print(f"FAIL: no writer matched within {HISTORICAL_WAIT_TIMEOUT_S} s", file=sys.stderr)
        return 1

    rc = raw_reader.wait_for_historical_data(DDS.Duration_t(sec=HISTORICAL_WAIT_TIMEOUT_S, nanosec=0))
    if rc != DDS.RETCODE_OK:
        print(f"FAIL: wait_for_historical_data() returned {rc}", file=sys.stderr)
        return 1
    print("Subscriber: wait_for_historical_data() returned")

    take_available(reader)
    hist_count = sum(1 for v in historical_received if v)
    if hist_count != HISTORICAL_COUNT:
        print(
            f"FAIL: wait_for_historical_data() returned OK but only {hist_count}/{HISTORICAL_COUNT} historical samples were actually received",
            file=sys.stderr,
        )
        return 1
    print(f"HISTORICAL BATCH COMPLETE ({HISTORICAL_COUNT} samples)")
    with lock:
        historical_confirmed[0] = True

    class LiveListener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            if take_available(reader):
                all_done.set()

    if raw_reader.set_listener(LiveListener(), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    with lock:
        if ready_to_finish():
            all_done.set()

    if not all_done.wait(timeout=RECEIVE_TIMEOUT_S) or failed[0]:
        if not failed[0]:
            print(f"FAIL: did not observe the full live batch within {int(RECEIVE_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    sub.delete_datareader(raw_reader)
    print("Subscriber: observed historical batch then live batch correctly.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
