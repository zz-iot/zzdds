#!/usr/bin/env python3
"""zzdds Python hello_world publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from hello_world import HelloWorld
from hello_world_zzdds import HelloWorldDataWriter, HelloWorldTypeSupport

SAMPLE_COUNT = 10
READER_READY_TIMEOUT_S = 10.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def main() -> int:
    domain_id = parse_domain(sys.argv[1:])

    factory = DDS.DomainParticipantFactory.get_instance()
    if factory is None:
        print("FAIL: DomainParticipantFactory.get_instance() failed", file=sys.stderr)
        return 1

    dp = factory.create_participant(domain_id, None, None, 0)
    if dp is None:
        print(f"FAIL: create_participant() failed on domain {domain_id}", file=sys.stderr)
        return 1

    if HelloWorldTypeSupport.register(dp, "HelloWorld") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("HelloWorld", "HelloWorld", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: HelloWorld")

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
    print("Create writer for topic: HelloWorld")

    writer = HelloWorldDataWriter(raw_writer)

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    for i in range(SAMPLE_COUNT):
        sample = HelloWorld(count=i, message="Hello world!")
        if writer.write(sample, 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at count={i}", file=sys.stderr)
            return 1
        print(f'Publisher: wrote count={i} message="Hello world!"')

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
    if (
        dp.delete_contained_entities() != DDS.RETCODE_OK
        or factory.delete_participant(dp) != DDS.RETCODE_OK
        or DDS.DomainParticipantFactory.delete_instance() != DDS.RETCODE_OK
    ):
        print("FAIL: deleting the participant or the factory failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
