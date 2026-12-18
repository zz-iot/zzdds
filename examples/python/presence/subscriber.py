#!/usr/bin/env python3
"""zzdds Python presence subscriber."""
from __future__ import annotations

import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from presence_sample_zzdds import PresenceBeaconDataReader, PresenceBeaconTypeSupport

CYCLE_TIMEOUT_S = 30.0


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

    if PresenceBeaconTypeSupport.register(dp, "PresenceBeacon") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("PresenceBeacon", "PresenceBeacon", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: PresenceBeacon")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS
    dr_qos.history.depth = 1
    dr_qos.liveliness.kind = DDS.LivelinessQosPolicyKind.MANUAL_BY_TOPIC_LIVELINESS_QOS
    dr_qos.liveliness.lease_duration.sec = 2
    dr_qos.liveliness.lease_duration.nanosec = 0

    step = [0]
    cycle_complete = threading.Event()

    class PresenceListener(DDS.DataReaderListener):
        def on_liveliness_changed(self, r: DDS.DataReader | None, s: DDS.LivelinessChangedStatus) -> None:
            online = s.alive_count > 0
            if online:
                print(f"ONLINE alive_count={s.alive_count} not_alive_count={s.not_alive_count}")
            else:
                print(f"OFFLINE alive_count={s.alive_count} not_alive_count={s.not_alive_count}")

            if step[0] == 0 and online:
                step[0] = 1
            elif step[0] == 1 and not online:
                step[0] = 2
            elif step[0] == 2 and online:
                step[0] = 3
                cycle_complete.set()

        def on_data_available(self, r: DDS.DataReader | None) -> None:
            if r is None:
                return
            reader = PresenceBeaconDataReader(r)
            while True:
                sample = reader.take()
                if sample is None:
                    break
                if not sample.valid_data:
                    continue
                print(f"Subscriber: received sequence={sample.data.seq_num}")

    mask = DDS.DATA_AVAILABLE_STATUS | DDS.LIVELINESS_CHANGED_STATUS
    raw_reader = sub.create_datareader(topic, dr_qos, PresenceListener(), mask)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: PresenceBeacon")

    print("Subscriber: waiting for online -> offline -> online cycle...")
    if not cycle_complete.wait(timeout=CYCLE_TIMEOUT_S):
        print(f"FAIL: did not observe the full cycle within {int(CYCLE_TIMEOUT_S)}s (stuck at step={step[0]})", file=sys.stderr)
        return 1

    if raw_reader.set_listener(None, 0) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1
    sub.delete_datareader(raw_reader)
    print("Subscriber: observed full online -> offline -> online cycle.")

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
