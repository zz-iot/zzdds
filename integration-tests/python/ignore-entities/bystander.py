#!/usr/bin/env python3
"""integration-tests/python/ignore-entities -- bystander."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from ignore_event import IgnoreEvent
from ignore_event_zzdds import IgnoreEventDataWriter, IgnoreEventTypeSupport

SAMPLE_COUNT = 5
PRE_WRITER_DELAY_S = 22.0
POST_WRITE_SETTLE_S = 6.0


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
    print("Bystander: ready.", flush=True)

    time.sleep(PRE_WRITER_DELAY_S)

    if IgnoreEventTypeSupport.register(dp, "IgnoreEvent") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("ParticipantIgnoredTopic", "IgnoreEvent", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw = pub.create_datawriter(topic, dw_qos, None, 0)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Bystander: created writer for ParticipantIgnoredTopic.", flush=True)

    writer = IgnoreEventDataWriter(dw)
    for seq in range(SAMPLE_COUNT):
        writer.write(IgnoreEvent(seq=seq), 0)

    time.sleep(POST_WRITE_SETTLE_S)

    print("Bystander: done.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
