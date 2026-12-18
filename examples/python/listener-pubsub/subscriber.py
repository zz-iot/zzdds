#!/usr/bin/env python3
"""zzdds Python listener-pubsub subscriber."""
from __future__ import annotations

import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from sensor_zzdds import SensorSampleDataReader, SensorSampleTypeSupport

DOMAIN_ID = 0
EXPECTED_SAMPLES = 10


def main() -> int:
    factory = ext.DomainParticipantFactory.create()
    if factory is None:
        print("FAIL: DomainParticipantFactory.create() returned None", file=sys.stderr)
        return 1

    participant = factory.create_participant(DOMAIN_ID, None, None, 0)
    if participant is None:
        print("FAIL: create_participant() returned None", file=sys.stderr)
        return 1

    rc = SensorSampleTypeSupport.register(participant, None)
    if rc != DDS.RETCODE_OK:
        print(f"FAIL: TypeSupport.register rc={rc}", file=sys.stderr)
        return 1

    topic = participant.create_topic("SensorTopic", "SensorSample", None, None, 0)
    subscriber = participant.create_subscriber(None, None, 0)
    if topic is None or subscriber is None:
        print("FAIL: entity creation returned None", file=sys.stderr)
        return 1

    received = [0]
    done = threading.Event()

    class SensorListener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            if r is None:
                return
            reader = SensorSampleDataReader(r)
            while True:
                sample = reader.take()
                if sample is None:
                    break
                if not sample.valid_data:
                    continue
                print(
                    f"Subscriber: received sensor_id={sample.data.sensor_id} "
                    f"temperature_c={sample.data.temperature_c} label={sample.data.label}"
                )
                received[0] += 1
                if received[0] >= EXPECTED_SAMPLES:
                    done.set()

    raw_reader = subscriber.create_datareader(topic, None, SensorListener(), 0xFFFFFFFF)
    if raw_reader is None:
        print("FAIL: create_datareader() returned None", file=sys.stderr)
        return 1

    print(f"Subscriber: waiting for {EXPECTED_SAMPLES} samples...")
    done.wait(timeout=30.0)
    if received[0] < EXPECTED_SAMPLES:
        print(f"FAIL: only received {received[0]}/{EXPECTED_SAMPLES} samples within 30s", file=sys.stderr)
        return 1

    print(f"Subscriber: done, received {received[0]} samples.")
    participant.delete_contained_entities()
    factory.delete_participant(participant)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
