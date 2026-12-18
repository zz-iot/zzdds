#!/usr/bin/env python3
"""zzdds Python hello_world subscriber."""
from __future__ import annotations

import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS
from hello_world_zzdds import HelloWorldDataReader, HelloWorldTypeSupport

EXPECTED_SAMPLES = 10
RECEIVE_TIMEOUT_S = 30.0


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def main() -> int:
    domain_id = parse_domain(sys.argv[1:])

    factory = DDS.DomainParticipantFactory.get_instance()
    if factory is None:
        print("FAIL: DomainParticipantFactory.get_instance() failed", file=sys.stderr)
        return 1

    dp = factory.create_participant(domain_id, None, None, 0)
    if dp is None:
        print(f"FAIL: create_participant() failed on domain {domain_id}", file=sys.stderr)
        return 1

    if HelloWorldTypeSupport.register(dp, "HelloWorld") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("HelloWorld", "HelloWorld", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: HelloWorld")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    expected_next = [0]
    failed = [False]
    all_received = threading.Event()

    class ReaderListener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            if r is None:
                return
            reader = HelloWorldDataReader(r)
            while True:
                sample = reader.take()
                if sample is None:
                    break
                if not sample.valid_data:
                    continue
                count = sample.data.count
                if count != expected_next[0]:
                    print(f"FAIL: expected count={expected_next[0]} but got count={count}", file=sys.stderr)
                    failed[0] = True
                    all_received.set()
                    return
                print(f'Subscriber: received count={count} message="{sample.data.message}"')
                expected_next[0] += 1
                if expected_next[0] == EXPECTED_SAMPLES:
                    all_received.set()

    raw_reader = sub.create_datareader(topic, dr_qos, ReaderListener(), DDS.DATA_AVAILABLE_STATUS)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: HelloWorld")

    print(f"Subscriber: waiting for {EXPECTED_SAMPLES} samples...")
    if not all_received.wait(timeout=RECEIVE_TIMEOUT_S) or failed[0]:
        if not failed[0]:
            print(
                f"FAIL: only received {expected_next[0]}/{EXPECTED_SAMPLES} samples within {int(RECEIVE_TIMEOUT_S)}s",
                file=sys.stderr,
            )
        return 1

    sub.delete_datareader(raw_reader)
    print(f"Subscriber: received all {EXPECTED_SAMPLES} samples in order.")

    if (
        dp.delete_contained_entities() != DDS.RETCODE_OK
        or factory.delete_participant(dp) != DDS.RETCODE_OK
        or DDS.DomainParticipantFactory.delete_instance() != DDS.RETCODE_OK
    ):
        print("FAIL: deleting the participant or the factory failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
