#!/usr/bin/env python3
"""zzdds Python presence publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from presence_sample import PresenceBeacon
from presence_sample_zzdds import PresenceBeaconDataWriter, PresenceBeaconTypeSupport

ONLINE_BEACON_COUNT = 8
BEACON_PERIOD_S = 0.5
LEASE_DURATION_S = 2
OFFLINE_DURATION_S = 5.0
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

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS
    dw_qos.history.depth = 1
    dw_qos.liveliness.kind = DDS.LivelinessQosPolicyKind.MANUAL_BY_TOPIC_LIVELINESS_QOS
    dw_qos.liveliness.lease_duration.sec = LEASE_DURATION_S
    dw_qos.liveliness.lease_duration.nanosec = 0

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
    print("Create writer for topic: PresenceBeacon")

    writer = PresenceBeaconDataWriter(raw_writer)

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    seq = 0
    for _ in range(ONLINE_BEACON_COUNT):
        if writer.write(PresenceBeacon(seq_num=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at sequence={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote sequence={seq}")
        seq += 1
        time.sleep(BEACON_PERIOD_S)

    print(f"Publisher: going offline (no writes/asserts for {int(OFFLINE_DURATION_S)}s, lease is {LEASE_DURATION_S}s)")
    time.sleep(OFFLINE_DURATION_S)

    print("Publisher: asserting liveliness and resuming")
    if raw_writer.assert_liveliness() != DDS.RETCODE_OK:
        print("FAIL: assert_liveliness() failed", file=sys.stderr)
        return 1

    for _ in range(ONLINE_BEACON_COUNT):
        if writer.write(PresenceBeacon(seq_num=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at sequence={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote sequence={seq}")
        seq += 1
        time.sleep(BEACON_PERIOD_S)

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
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
