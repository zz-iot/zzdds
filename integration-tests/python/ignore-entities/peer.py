#!/usr/bin/env python3
"""integration-tests/python/ignore-entities -- peer."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from ignore_event import IgnoreEvent
from ignore_event_zzdds import IgnoreEventDataReader, IgnoreEventDataWriter, IgnoreEventTypeSupport

SAMPLE_COUNT = 5
SETTLE_WINDOW_S = 20.0
MATCH_TIMEOUT_S = 20.0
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

    if IgnoreEventTypeSupport.register(dp, "IgnoreEvent") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    control_topic = dp.create_topic("ControlTopic", "IgnoreEvent", None, None, 0)
    topic_ignored_topic = dp.create_topic("TopicIgnoredTopic", "IgnoreEvent", None, None, 0)
    pub_ignored_topic = dp.create_topic("PublicationIgnoredTopic", "IgnoreEvent", None, None, 0)
    sub_ignored_topic = dp.create_topic("SubscriptionIgnoredTopic", "IgnoreEvent", None, None, 0)
    if (
        control_topic is None
        or topic_ignored_topic is None
        or pub_ignored_topic is None
        or sub_ignored_topic is None
    ):
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1

    pub = dp.create_publisher(None, None, 0)
    sub = dp.create_subscriber(None, None, 0)
    if pub is None or sub is None:
        print("FAIL: create_publisher()/create_subscriber() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    control_dw = pub.create_datawriter(control_topic, dw_qos, None, 0)
    topic_ignored_dw = pub.create_datawriter(topic_ignored_topic, dw_qos, None, 0)
    pub_ignored_dw = pub.create_datawriter(pub_ignored_topic, dw_qos, None, 0)
    sub_ignored_dr = sub.create_datareader(sub_ignored_topic, dr_qos, None, 0)
    if control_dw is None or topic_ignored_dw is None or pub_ignored_dw is None or sub_ignored_dr is None:
        print("FAIL: create_datawriter()/create_datareader() failed", file=sys.stderr)
        return 1
    print("Peer: ready.", flush=True)

    topic_ignored_writer = IgnoreEventDataWriter(topic_ignored_dw)
    pub_ignored_writer = IgnoreEventDataWriter(pub_ignored_dw)
    for seq in range(SAMPLE_COUNT):
        ev = IgnoreEvent(seq=seq)
        topic_ignored_writer.write(ev, 0)
        pub_ignored_writer.write(ev, 0)

    time.sleep(SETTLE_WINDOW_S)

    sub_ignored_reader = IgnoreEventDataReader(sub_ignored_dr)
    samples = sub_ignored_reader.take_n(
        SAMPLE_COUNT, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE
    )
    taken_count = sum(1 for s in samples if s.valid_data)
    if taken_count != 0:
        print(f"FAIL: SubscriptionIgnoredTopic reader received {taken_count} samples, expected 0", file=sys.stderr)
        return 1
    print("Peer: SubscriptionIgnoredTopic reader received zero samples from the real (post-ignore) writer.", flush=True)

    control_status = DDS.PublicationMatchedStatus()
    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        if time.monotonic() > deadline:
            print(f"FAIL: ControlTopic writer never matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        if control_dw.get_publication_matched_status(control_status) != DDS.RETCODE_OK:
            print("FAIL: get_publication_matched_status(control) failed", file=sys.stderr)
            return 1
        if control_status.current_count > 0:
            break
        time.sleep(POLL_PERIOD_S)

    control_writer = IgnoreEventDataWriter(control_dw)
    for seq in range(SAMPLE_COUNT):
        if control_writer.write(IgnoreEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write(ControlTopic) failed at seq={seq}", file=sys.stderr)
            return 1

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        if control_dw.get_publication_matched_status(control_status) != DDS.RETCODE_OK:
            print("FAIL: get_publication_matched_status(control) failed", file=sys.stderr)
            return 1
        if control_status.current_count == 0:
            break
        if time.monotonic() > deadline:
            print(f"  matched: control writer status={control_status.current_count}", file=sys.stderr)
            print(f"FAIL: ignorer did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    print("Peer: done.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
