#!/usr/bin/env python3
"""integration-tests/python/ignore-entities -- ignorer."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from ignore_event import IgnoreEvent
from ignore_event_zzdds import IgnoreEventDataReader, IgnoreEventDataWriter, IgnoreEventTypeSupport

SAMPLE_COUNT = 5
DISCOVER_BYSTANDER_TIMEOUT_S = 15.0
PROBE_MATCH_TIMEOUT_S = 45.0
SETTLE_WINDOW_S = 3.0
MATCH_TIMEOUT_S = 20.0
RECEIVE_TIMEOUT_S = 20.0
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
    participant_ignored_topic = dp.create_topic("ParticipantIgnoredTopic", "IgnoreEvent", None, None, 0)
    if (
        control_topic is None
        or topic_ignored_topic is None
        or pub_ignored_topic is None
        or sub_ignored_topic is None
        or participant_ignored_topic is None
    ):
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1

    topic_ignored_handle = topic_ignored_topic.get_instance_handle()
    if dp.ignore_topic(topic_ignored_handle) != DDS.RETCODE_OK:
        print("FAIL: ignore_topic() failed", file=sys.stderr)
        return 1
    print("Ignorer: ignore_topic() applied to TopicIgnoredTopic.")

    sub = dp.create_subscriber(None, None, 0)
    pub = dp.create_publisher(None, None, 0)
    if sub is None or pub is None:
        print("FAIL: create_subscriber()/create_publisher() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    topic_ignored_dr = sub.create_datareader(topic_ignored_topic, dr_qos, None, 0)
    participant_ignored_dr = sub.create_datareader(participant_ignored_topic, dr_qos, None, 0)
    control_dr = sub.create_datareader(control_topic, dr_qos, None, 0)
    if topic_ignored_dr is None or participant_ignored_dr is None or control_dr is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1

    print("Ignorer: ready for bystander.", flush=True)

    # ignore_participant(): discover bystander's participant and ignore it.
    found_bystander = False
    deadline = time.monotonic() + DISCOVER_BYSTANDER_TIMEOUT_S
    while not found_bystander:
        if time.monotonic() > deadline:
            print(
                f"FAIL: bystander's participant never appeared within {int(DISCOVER_BYSTANDER_TIMEOUT_S)}s",
                file=sys.stderr,
            )
            return 1
        handles: list[int] = []
        dp.get_discovered_participants(handles)
        if handles:
            rc = dp.ignore_participant(handles[0])
            if rc != DDS.RETCODE_OK:
                print(f"FAIL: ignore_participant() returned {rc}", file=sys.stderr)
                return 1
            found_bystander = True
        else:
            time.sleep(POLL_PERIOD_S)
    print("Ignorer: ignore_participant() applied to bystander.", flush=True)

    # ignore_publication(): probe, learn peer's writer handle, ignore, then create real reader.
    probe_dr = sub.create_datareader(pub_ignored_topic, dr_qos, None, 0)
    if probe_dr is None:
        print("FAIL: create_datareader(probe, PublicationIgnoredTopic) failed", file=sys.stderr)
        return 1
    probe_sub_status = DDS.SubscriptionMatchedStatus()
    probe_deadline = time.monotonic() + PROBE_MATCH_TIMEOUT_S
    while True:
        if time.monotonic() > probe_deadline:
            print(
                f"FAIL: probe reader never matched peer's PublicationIgnoredTopic writer within {int(PROBE_MATCH_TIMEOUT_S)}s",
                file=sys.stderr,
            )
            return 1
        if probe_dr.get_subscription_matched_status(probe_sub_status) != DDS.RETCODE_OK:
            print("FAIL: get_subscription_matched_status(probe) failed", file=sys.stderr)
            return 1
        if probe_sub_status.current_count > 0:
            break
        time.sleep(POLL_PERIOD_S)

    pub_handles: list[int] = []
    if probe_dr.get_matched_publications(pub_handles) != DDS.RETCODE_OK or not pub_handles:
        print("FAIL: get_matched_publications(probe) returned no handles", file=sys.stderr)
        return 1
    if dp.ignore_publication(pub_handles[0]) != DDS.RETCODE_OK:
        print("FAIL: ignore_publication() failed", file=sys.stderr)
        return 1
    sub.delete_datareader(probe_dr)
    print("Ignorer: ignore_publication() applied via probe.", flush=True)

    pub_ignored_dr = sub.create_datareader(pub_ignored_topic, dr_qos, None, 0)
    if pub_ignored_dr is None:
        print("FAIL: create_datareader(real, PublicationIgnoredTopic) failed", file=sys.stderr)
        return 1

    # ignore_subscription(): probe, learn peer's reader handle, ignore, then create real writer.
    probe_dw = pub.create_datawriter(sub_ignored_topic, dw_qos, None, 0)
    if probe_dw is None:
        print("FAIL: create_datawriter(probe, SubscriptionIgnoredTopic) failed", file=sys.stderr)
        return 1
    probe_pub_status = DDS.PublicationMatchedStatus()
    probe_deadline = time.monotonic() + PROBE_MATCH_TIMEOUT_S
    while True:
        if time.monotonic() > probe_deadline:
            print(
                f"FAIL: probe writer never matched peer's SubscriptionIgnoredTopic reader within {int(PROBE_MATCH_TIMEOUT_S)}s",
                file=sys.stderr,
            )
            return 1
        if probe_dw.get_publication_matched_status(probe_pub_status) != DDS.RETCODE_OK:
            print("FAIL: get_publication_matched_status(probe) failed", file=sys.stderr)
            return 1
        if probe_pub_status.current_count > 0:
            break
        time.sleep(POLL_PERIOD_S)

    sub_handles: list[int] = []
    if probe_dw.get_matched_subscriptions(sub_handles) != DDS.RETCODE_OK or not sub_handles:
        print("FAIL: get_matched_subscriptions(probe) returned no handles", file=sys.stderr)
        return 1
    if dp.ignore_subscription(sub_handles[0]) != DDS.RETCODE_OK:
        print("FAIL: ignore_subscription() failed", file=sys.stderr)
        return 1
    pub.delete_datawriter(probe_dw)
    print("Ignorer: ignore_subscription() applied via probe.", flush=True)

    sub_ignored_dw = pub.create_datawriter(sub_ignored_topic, dw_qos, None, 0)
    if sub_ignored_dw is None:
        print("FAIL: create_datawriter(real, SubscriptionIgnoredTopic) failed", file=sys.stderr)
        return 1
    sub_ignored_writer = IgnoreEventDataWriter(sub_ignored_dw)
    for seq in range(SAMPLE_COUNT):
        if sub_ignored_writer.write(IgnoreEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write(SubscriptionIgnoredTopic) failed at seq={seq}", file=sys.stderr)
            return 1

    time.sleep(SETTLE_WINDOW_S)

    topic_status = DDS.SubscriptionMatchedStatus()
    if topic_ignored_dr.get_subscription_matched_status(topic_status) != DDS.RETCODE_OK or topic_status.current_count != 0:
        print(
            f"FAIL: TopicIgnoredTopic reader matched despite ignore_topic() (current_count={topic_status.current_count})",
            file=sys.stderr,
        )
        return 1

    participant_status = DDS.SubscriptionMatchedStatus()
    if (
        participant_ignored_dr.get_subscription_matched_status(participant_status) != DDS.RETCODE_OK
        or participant_status.current_count != 0
    ):
        print(
            f"FAIL: ParticipantIgnoredTopic reader matched despite ignore_participant() (current_count={participant_status.current_count})",
            file=sys.stderr,
        )
        return 1

    pub_status = DDS.SubscriptionMatchedStatus()
    if pub_ignored_dr.get_subscription_matched_status(pub_status) != DDS.RETCODE_OK or pub_status.current_count != 0:
        print(
            f"FAIL: PublicationIgnoredTopic reader matched despite ignore_publication() (current_count={pub_status.current_count})",
            file=sys.stderr,
        )
        return 1

    topic_ignored_reader = IgnoreEventDataReader(topic_ignored_dr)
    topic_samples = topic_ignored_reader.take_n(
        SAMPLE_COUNT, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE
    )
    topic_taken = sum(1 for s in topic_samples if s.valid_data)
    if topic_taken != 0:
        print(f"FAIL: TopicIgnoredTopic reader received {topic_taken} samples, expected 0", file=sys.stderr)
        return 1

    pub_ignored_reader = IgnoreEventDataReader(pub_ignored_dr)
    pub_samples = pub_ignored_reader.take_n(
        SAMPLE_COUNT, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE
    )
    pub_taken = sum(1 for s in pub_samples if s.valid_data)
    if pub_taken != 0:
        print(f"FAIL: PublicationIgnoredTopic reader received {pub_taken} samples, expected 0", file=sys.stderr)
        return 1

    print("Ignorer: all ignore checks passed.", flush=True)

    # Control: prove an unignored reader matches and receives normally.
    control_status = DDS.SubscriptionMatchedStatus()
    match_deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        if time.monotonic() > match_deadline:
            print(f"FAIL: ControlTopic reader never matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        if control_dr.get_subscription_matched_status(control_status) != DDS.RETCODE_OK:
            print("FAIL: get_subscription_matched_status(control) failed", file=sys.stderr)
            return 1
        if control_status.current_count > 0:
            break
        time.sleep(POLL_PERIOD_S)

    control_reader = IgnoreEventDataReader(control_dr)
    received = 0
    last_seq = -1
    receive_deadline = time.monotonic() + RECEIVE_TIMEOUT_S
    while received < SAMPLE_COUNT:
        if time.monotonic() > receive_deadline:
            print(
                f"FAIL: ControlTopic did not receive all {SAMPLE_COUNT} samples within {int(RECEIVE_TIMEOUT_S)}s (got {received})",
                file=sys.stderr,
            )
            return 1
        samples = control_reader.take_n(
            SAMPLE_COUNT, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE
        )
        for s in samples:
            if not s.valid_data:
                continue
            if s.data.seq != last_seq + 1:
                print(
                    f"FAIL: ControlTopic out-of-order sample, expected seq={last_seq + 1} got seq={s.data.seq}",
                    file=sys.stderr,
                )
                return 1
            last_seq = s.data.seq
            received += 1
        if received < SAMPLE_COUNT:
            time.sleep(POLL_PERIOD_S)

    print(f"Ignorer: ControlTopic received all {SAMPLE_COUNT} samples.")
    print("Ignorer: done.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
