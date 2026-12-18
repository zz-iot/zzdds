#!/usr/bin/env python3
"""integration-tests/python/enable-defer -- peer."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from config_event_zzdds import ConfigEventDataReader, ConfigEventTypeSupport

SAMPLE_TARGET = 5
PREMATURE_CHECK_WINDOW_S = 3.0
MATCH_TIMEOUT_S = 30.0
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
    if ConfigEventTypeSupport.register(dp, "ConfigEvent") != DDS.RETCODE_OK:
        print("FAIL: register ConfigEventTypeSupport failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("ConfigTopic", "ConfigEvent", None, None, 0)
    if topic is None:
        print("FAIL: create_topic(ConfigTopic) failed", file=sys.stderr)
        return 1
    print("Create topic: ConfigTopic")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    dr = sub.create_datareader(topic, dr_qos, None, 0)
    if dr is None:
        print("FAIL: create_datareader(ConfigTopic) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: ConfigTopic")

    reader = ConfigEventDataReader(dr)
    status = DDS.SubscriptionMatchedStatus()

    deadline = time.monotonic() + PREMATURE_CHECK_WINDOW_S
    while time.monotonic() < deadline:
        if dr.get_subscription_matched_status(status) != DDS.RETCODE_OK:
            print("FAIL: get_subscription_matched_status() failed", file=sys.stderr)
            return 1
        if status.current_count != 0:
            print(f"FAIL: matched before enable() was called (current_count={status.current_count})", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    print(f"Peer: no premature match during {int(PREMATURE_CHECK_WINDOW_S)}s window.")

    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while True:
        if time.monotonic() > deadline:
            print(f"FAIL: never matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        if dr.get_subscription_matched_status(status) != DDS.RETCODE_OK:
            print("FAIL: get_subscription_matched_status() failed", file=sys.stderr)
            return 1
        if status.current_count > 0:
            break
        time.sleep(POLL_PERIOD_S)

    received = 0
    last_seq = -1
    deadline = time.monotonic() + RECEIVE_TIMEOUT_S
    while received < SAMPLE_TARGET:
        if time.monotonic() > deadline:
            print(f"FAIL: did not receive all {SAMPLE_TARGET} samples (got {received})", file=sys.stderr)
            return 1
        for s in reader.take_n(SAMPLE_TARGET):
            if not s.valid_data:
                continue
            if s.data.seq != last_seq + 1:
                print(f"FAIL: out-of-order sample, expected seq={last_seq + 1} got seq={s.data.seq}", file=sys.stderr)
                return 1
            last_seq = s.data.seq
            received += 1
        if received < SAMPLE_TARGET:
            time.sleep(POLL_PERIOD_S)

    print("Peer: no premature match; matched and received cleanly after enable().")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
