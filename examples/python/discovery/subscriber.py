#!/usr/bin/env python3
"""zzdds Python discovery subscriber."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from discovery_ping_zzdds import DiscoveryPingDataReader, DiscoveryPingTypeSupport

EXPECTED_SAMPLES = 3
MATCH_TIMEOUT_S = 10.0
RECEIVE_TIMEOUT_S = 30.0
POLL_PERIOD_S = 0.02
TOPIC_NAME = "DiscoveryPing"
TYPE_NAME = "DiscoveryPing"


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

    if DiscoveryPingTypeSupport.register(dp, TOPIC_NAME) != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic(TOPIC_NAME, TYPE_NAME, None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print(f"Create topic: {TOPIC_NAME}")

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

    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print(f"Create reader for topic: {TOPIC_NAME}")

    reader = DiscoveryPingDataReader(raw_reader)

    class ReaderListener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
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
                print(f"Subscriber: received count={count}")
                expected_next[0] += 1
                if expected_next[0] == EXPECTED_SAMPLES:
                    all_received.set()

    if raw_reader.set_listener(ReaderListener(), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    pub_handles: list[int] = []
    match_deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        if raw_reader.get_matched_publications(pub_handles) != DDS.RETCODE_OK:
            print("FAIL: get_matched_publications() failed", file=sys.stderr)
            return 1
        if pub_handles:
            break
        if time.monotonic() > match_deadline:
            print(f"FAIL: no matched publication within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    pub_data = DDS.PublicationBuiltinTopicData()
    if raw_reader.get_matched_publication_data(pub_data, pub_handles[0]) != DDS.RETCODE_OK:
        print("FAIL: get_matched_publication_data() failed", file=sys.stderr)
        return 1
    if pub_data.topic_name != TOPIC_NAME or pub_data.type_name != TYPE_NAME:
        print(
            f"FAIL: matched publication topic_name/type_name mismatch: got '{pub_data.topic_name}'/'{pub_data.type_name}'",
            file=sys.stderr,
        )
        return 1
    print(f"Discovery OK (reader): matched_publication.topic_name='{pub_data.topic_name}' type_name='{pub_data.type_name}'")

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
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
