#!/usr/bin/env python3
"""zzdds Python discovery publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from discovery_ping import DiscoveryPing
from discovery_ping_zzdds import DiscoveryPingDataWriter, DiscoveryPingTypeSupport

SAMPLE_COUNT = 3
READER_READY_TIMEOUT_S = 10.0
DRAIN_TIMEOUT_S = 15.0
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

    handles: list[int] = []
    if dp.get_discovered_topics(handles) != DDS.RETCODE_OK:
        print("FAIL: get_discovered_topics() failed", file=sys.stderr)
        return 1
    found = False
    topic_data = DDS.TopicBuiltinTopicData()
    for h in handles:
        if dp.get_discovered_topic_data(topic_data, h) != DDS.RETCODE_OK:
            continue
        if topic_data.name == TOPIC_NAME:
            found = True
            break
    if not found:
        print(f"FAIL: get_discovered_topic_data() never returned '{TOPIC_NAME}'", file=sys.stderr)
        return 1
    if topic_data.type_name != TYPE_NAME:
        print(f"FAIL: discovered topic type_name mismatch: expected '{TYPE_NAME}', got '{topic_data.type_name}'", file=sys.stderr)
        return 1
    print(f"Discovery OK (participant): topic.name='{topic_data.name}' topic.type_name='{topic_data.type_name}'")

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    reader_ready = threading.Event()
    ever_matched = threading.Event()
    matched_lock = threading.Lock()
    matched_count = [0]

    zd_pub = runtime.as_zzdds_publisher(pub)
    if zd_pub is None:
        print("FAIL: as_zzdds_publisher() failed", file=sys.stderr)
        return 1

    class WriterListener(ext.DataWriterListenerEx):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with matched_lock:
                matched_count[0] = s.current_count
            if s.current_count > 0:
                ever_matched.set()
            print(f"on_publication_matched() current_count={s.current_count}")

        def on_reliable_reader_ready(self, reader_handle: int, is_ready: bool) -> None:
            if is_ready:
                reader_ready.set()
            print(f"on_reliable_reader_ready() is_ready={str(is_ready).lower()}")

    raw_writer = zd_pub.create_datawriter_ex(topic, dw_qos, WriterListener(), DDS.PUBLICATION_MATCHED_STATUS)
    if raw_writer is None:
        print("FAIL: create_datawriter_ex() failed", file=sys.stderr)
        return 1
    print(f"Create writer for topic: {TOPIC_NAME}")

    writer = DiscoveryPingDataWriter(raw_writer)

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    sub_handles: list[int] = []
    if raw_writer.get_matched_subscriptions(sub_handles) != DDS.RETCODE_OK:
        print("FAIL: get_matched_subscriptions() failed", file=sys.stderr)
        return 1
    if not sub_handles:
        print("FAIL: get_matched_subscriptions() returned no matches", file=sys.stderr)
        return 1
    sub_data = DDS.SubscriptionBuiltinTopicData()
    if raw_writer.get_matched_subscription_data(sub_data, sub_handles[0]) != DDS.RETCODE_OK:
        print("FAIL: get_matched_subscription_data() failed", file=sys.stderr)
        return 1
    if sub_data.topic_name != TOPIC_NAME or sub_data.type_name != TYPE_NAME:
        print(
            f"FAIL: matched subscription topic_name/type_name mismatch: got '{sub_data.topic_name}'/'{sub_data.type_name}'",
            file=sys.stderr,
        )
        return 1
    print(f"Discovery OK (writer): matched_subscription.topic_name='{sub_data.topic_name}' type_name='{sub_data.type_name}'")

    for i in range(SAMPLE_COUNT):
        if writer.write(DiscoveryPing(count=i), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at count={i}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote count={i}")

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
