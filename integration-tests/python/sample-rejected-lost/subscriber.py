#!/usr/bin/env python3
"""integration-tests/python/sample-rejected-lost -- subscriber."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from status_event_zzdds import StatusEventDataReader, StatusEventTypeSupport

SYNC_TIMEOUT_S = 20.0
STATUS_TIMEOUT_S = 20.0
POLL_PERIOD_S = 0.02
MAX_SAMPLES = 8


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

    if StatusEventTypeSupport.register(dp, "StatusEvent") != DDS.RETCODE_OK:
        print("FAIL: register StatusEventTypeSupport failed", file=sys.stderr)
        return 1

    rejected_topic = dp.create_topic("RejectedTopic", "StatusEvent", None, None, 0)
    lost_topic = dp.create_topic("LostTopic", "StatusEvent", None, None, 0)
    sync_topic = dp.create_topic("SyncTopic", "StatusEvent", None, None, 0)
    if rejected_topic is None or lost_topic is None or sync_topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: RejectedTopic")
    print("Create topic: LostTopic")
    print("Create topic: SyncTopic")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    rejected_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(rejected_qos)
    rejected_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    rejected_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    rejected_qos.resource_limits.max_samples = 3
    rejected_qos.resource_limits.max_instances = 1
    rejected_qos.resource_limits.max_samples_per_instance = 3
    rejected_dr = sub.create_datareader(rejected_topic, rejected_qos, None, 0)
    if rejected_dr is None:
        print("FAIL: create_datareader(RejectedTopic) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: RejectedTopic")

    sync_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(sync_qos)
    sync_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    sync_dr = sub.create_datareader(sync_topic, sync_qos, None, 0)
    if sync_dr is None:
        print("FAIL: create_datareader(SyncTopic) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: SyncTopic", flush=True)

    rejected_reader = StatusEventDataReader(rejected_dr)
    sync_reader = StatusEventDataReader(sync_dr)

    deadline = time.monotonic() + SYNC_TIMEOUT_S
    while True:
        if time.monotonic() > deadline:
            print(f"FAIL: sync sample never arrived within {int(SYNC_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        s = sync_reader.take_n(MAX_SAMPLES, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
        if s:
            break
        time.sleep(POLL_PERIOD_S)

    lost_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(lost_qos)
    lost_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    lost_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS
    lost_qos.history.depth = 1
    lost_qos.durability.kind = DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS
    lost_dr = sub.create_datareader(lost_topic, lost_qos, None, 0)
    if lost_dr is None:
        print("FAIL: create_datareader(LostTopic) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: LostTopic", flush=True)
    lost_reader = StatusEventDataReader(lost_dr)

    rejected_status = DDS.SampleRejectedStatus()
    deadline = time.monotonic() + STATUS_TIMEOUT_S
    while True:
        if rejected_dr.get_sample_rejected_status(rejected_status) != DDS.RETCODE_OK:
            print("FAIL: get_sample_rejected_status() failed", file=sys.stderr)
            return 1
        if rejected_status.total_count > 0:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: no sample ever rejected on RejectedTopic within {int(STATUS_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    rejected_taken = rejected_reader.take_n(
        MAX_SAMPLES, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE
    )
    rejected_total = rejected_status.total_count + len(rejected_taken)
    if rejected_total != 5:
        print(
            f"FAIL: RejectedTopic count mismatch -- rejected={rejected_status.total_count} buffered={len(rejected_taken)} total={rejected_total}, expected 5",
            file=sys.stderr,
        )
        return 1
    if len(rejected_taken) == 0:
        print("FAIL: RejectedTopic: nothing was ever successfully buffered (rejected everything)", file=sys.stderr)
        return 1
    print(f"Subscriber: sample_rejected confirmed (count={rejected_status.total_count}, buffered={len(rejected_taken)}).")

    lost_status = DDS.SampleLostStatus()
    deadline = time.monotonic() + STATUS_TIMEOUT_S
    while True:
        if lost_dr.get_sample_lost_status(lost_status) != DDS.RETCODE_OK:
            print("FAIL: get_sample_lost_status() failed", file=sys.stderr)
            return 1
        if lost_status.total_count > 0:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: no sample ever lost on LostTopic within {int(STATUS_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    max_seq = -1
    deadline = time.monotonic() + STATUS_TIMEOUT_S
    while True:
        lost_taken = lost_reader.take_n(
            MAX_SAMPLES, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE
        )
        for s in lost_taken:
            if s.valid_data and s.data.seq > max_seq:
                max_seq = s.data.seq
        if max_seq == 4 or time.monotonic() > deadline:
            break
        time.sleep(POLL_PERIOD_S)

    if max_seq != 4:
        print(f"FAIL: LostTopic did not deliver the writer's last sample (seq=4) -- last seen={max_seq}", file=sys.stderr)
        return 1
    print(f"Subscriber: sample_lost confirmed (count={lost_status.total_count}, last seq={max_seq}).")
    print("Subscriber: SAMPLE_REJECTED/SAMPLE_LOST both verified.", flush=True)

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
