#!/usr/bin/env python3
"""integration-tests/python/source-timestamp -- subscriber."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from timestamp_event_zzdds import TimestampEventDataReader, TimestampEventTypeSupport

SAMPLE_COUNT = 5
WRITE_BASE_SEC = 1000000
DISPOSE_SEC = 2000000
DISPOSE_NSEC = 123456789
RECEIVE_TIMEOUT_S = 20.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def reader_matched(dr: DDS.DataReader) -> int:
    status = DDS.SubscriptionMatchedStatus()
    return status.current_count if dr.get_subscription_matched_status(status) == DDS.RETCODE_OK else -1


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

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: TimestampEvent", flush=True)

    reader = TimestampEventDataReader(raw_reader)
    lock = threading.Lock()
    alive_received = [False] * SAMPLE_COUNT
    alive_count = [0]
    dispose_received = [False]
    dispose_timestamp_ok = [False]
    fail_msg: list[str] = []

    class Listener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            while True:
                sample = reader.take()
                if sample is None:
                    break
                ts = sample.info.source_timestamp
                if sample.valid_data:
                    seq = sample.data.seq
                    if seq < 0 or seq >= SAMPLE_COUNT:
                        with lock:
                            fail_msg.append(f"FAIL: unexpected seq={seq}")
                        return
                    if ts.sec != WRITE_BASE_SEC + seq or ts.nanosec != 0:
                        with lock:
                            fail_msg.append(
                                f"FAIL: seq={seq} source_timestamp sec={ts.sec} nanosec={ts.nanosec} does not match expected sec={WRITE_BASE_SEC + seq} nanosec=0"
                            )
                        return
                    print(
                        f"Subscriber: received seq={seq} with source_timestamp sec={ts.sec} matching the explicit write timestamp.",
                        flush=True,
                    )
                    with lock:
                        if not alive_received[seq]:
                            alive_received[seq] = True
                            alive_count[0] += 1
                elif sample.instance_state == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE:
                    with lock:
                        dispose_received[0] = True
                        if ts.sec == DISPOSE_SEC and ts.nanosec == DISPOSE_NSEC:
                            dispose_timestamp_ok[0] = True
                        else:
                            fail_msg.append(
                                f"FAIL: disposed-instance source_timestamp sec={ts.sec} nanosec={ts.nanosec} does not match expected sec={DISPOSE_SEC} nanosec={DISPOSE_NSEC}"
                            )
                            return

    if raw_reader.set_listener(Listener(), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    print("Subscriber: ready.", flush=True)

    deadline = time.monotonic() + RECEIVE_TIMEOUT_S
    while True:
        with lock:
            if fail_msg:
                print(fail_msg[0], file=sys.stderr)
                return 1
            done = alive_count[0] >= SAMPLE_COUNT and dispose_received[0]
            ac = alive_count[0]
            dr_flag = dispose_received[0]
        if done:
            break
        if time.monotonic() > deadline:
            print(f"  matched: reader={reader_matched(raw_reader)}", file=sys.stderr)
            print(
                f"FAIL: only received {ac}/{SAMPLE_COUNT} alive samples and disposeReceived={dr_flag} within {int(RECEIVE_TIMEOUT_S)}s",
                file=sys.stderr,
            )
            return 1
        time.sleep(POLL_PERIOD_S)

    with lock:
        ts_ok = dispose_timestamp_ok[0]
    if not ts_ok:
        print("FAIL: dispose sample was received but its timestamp never matched", file=sys.stderr)
        return 1
    print(
        "Subscriber: received disposed instance with source_timestamp matching the explicit dispose timestamp.",
        flush=True,
    )
    print("Subscriber: done.", flush=True)

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
