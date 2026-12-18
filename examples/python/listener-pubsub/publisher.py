#!/usr/bin/env python3
"""zzdds Python listener-pubsub publisher."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from sensor import SensorSample
from sensor_zzdds import SensorSampleDataWriter, SensorSampleTypeSupport

DOMAIN_ID = 0
SAMPLE_COUNT = 10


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
    publisher = participant.create_publisher(None, None, 0)
    raw_writer = publisher.create_datawriter(topic, None, None, 0) if (topic and publisher) else None
    if topic is None or publisher is None or raw_writer is None:
        print("FAIL: entity creation returned None", file=sys.stderr)
        return 1

    writer = SensorSampleDataWriter(raw_writer)

    print("Publisher: waiting for a subscriber to match...")
    status = DDS.PublicationMatchedStatus()
    for _ in range(100):
        raw_writer.get_publication_matched_status(status)
        if status.current_count > 0:
            break
        time.sleep(0.1)
    if status.current_count == 0:
        print("FAIL: no subscriber matched within 10s", file=sys.stderr)
        return 1
    print(f"Publisher: matched a subscriber, writing {SAMPLE_COUNT} samples.")

    for i in range(SAMPLE_COUNT):
        sample = SensorSample(
            sensor_id=1,
            timestamp_ms=int(time.time() * 1000),
            temperature_c=20.0 + i * 0.5,
            label="sensor-1",
        )
        wrc = writer.write(sample, 0)
        if wrc != DDS.RETCODE_OK:
            print(f"FAIL: write() rc={wrc} at sample {i}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote sample {i} temperature_c={sample.temperature_c}")
        time.sleep(1.0)

    print("Publisher: done.")
    participant.delete_contained_entities()
    factory.delete_participant(participant)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
