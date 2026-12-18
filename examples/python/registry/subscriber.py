#!/usr/bin/env python3
"""zzdds Python registry subscriber."""
from __future__ import annotations

import sys
import threading
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from registry_sample import SensorReading
from registry_sample_zzdds import SensorReadingDataReader, SensorReadingTypeSupport

RECEIVE_TIMEOUT_S = 30.0


@dataclass
class InstanceTrack:
    sensor_id: int
    seen_alive: bool = False
    reached_terminal: bool = False
    handle: int = 0


def state_name(s: int) -> str:
    if s == DDS.ALIVE_INSTANCE_STATE:
        return "ALIVE"
    if s == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE:
        return "NOT_ALIVE_DISPOSED"
    if s == DDS.NOT_ALIVE_NO_WRITERS_INSTANCE_STATE:
        return "NOT_ALIVE_NO_WRITERS"
    return "UNKNOWN"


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

    if SensorReadingTypeSupport.register(dp, "SensorReading") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("SensorReading", "SensorReading", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: SensorReading")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    tracks = {1: InstanceTrack(1), 2: InstanceTrack(2), 3: InstanceTrack(3)}
    failed = [False]
    all_done = threading.Event()

    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: SensorReading")

    reader = SensorReadingDataReader(raw_reader)

    class RegistryListener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            became_done = False
            while True:
                sample = reader.take()
                if sample is None:
                    break
                sid = sample.data.sensor_id
                if sid not in tracks:
                    print(f"FAIL: unexpected sensor_id={sid}", file=sys.stderr)
                    failed[0] = True
                    all_done.set()
                    return
                track = tracks[sid]
                print(f"Subscriber: sensor_id={sid} instance_state={state_name(sample.instance_state)}")
                track.handle = sample.instance_handle

                if sample.instance_state == DDS.ALIVE_INSTANCE_STATE:
                    track.seen_alive = True
                    if sid == 3:
                        track.reached_terminal = True
                elif sample.instance_state == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE:
                    if sid != 1 or not track.seen_alive:
                        print(f"FAIL: unexpected NOT_ALIVE_DISPOSED for sensor_id={sid}", file=sys.stderr)
                        failed[0] = True
                        all_done.set()
                        return
                    track.reached_terminal = True
                elif sample.instance_state == DDS.NOT_ALIVE_NO_WRITERS_INSTANCE_STATE:
                    if sid != 2 or not track.seen_alive:
                        print(f"FAIL: unexpected NOT_ALIVE_NO_WRITERS for sensor_id={sid}", file=sys.stderr)
                        failed[0] = True
                        all_done.set()
                        return
                    track.reached_terminal = True
                else:
                    print(f"FAIL: unknown instance_state={sample.instance_state} for sensor_id={sid}", file=sys.stderr)
                    failed[0] = True
                    all_done.set()
                    return

                if all(t.reached_terminal for t in tracks.values()) and not all_done.is_set() and not became_done:
                    looked_up = reader.lookup_instance(SensorReading(sensor_id=3))
                    if looked_up == 0 or looked_up != tracks[3].handle:
                        print("FAIL: lookup_instance() round-trip mismatch for sensor_id=3", file=sys.stderr)
                        failed[0] = True
                        all_done.set()
                        return
                    print("Subscriber: lookup_instance round-trip OK for sensor_id=3")
                    became_done = True
            if became_done:
                all_done.set()

    if raw_reader.set_listener(RegistryListener(), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    print("Subscriber: waiting for all three instance lifecycles...")
    if not all_done.wait(timeout=RECEIVE_TIMEOUT_S) or failed[0]:
        if not failed[0]:
            print(f"FAIL: did not observe all three instance lifecycles within {int(RECEIVE_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    sub.delete_datareader(raw_reader)
    print("Subscriber: all three instance lifecycles observed correctly.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
