#!/usr/bin/env python3
"""integration-tests/python/shmem-payloads -- publisher.

Python port of c/shmem-payloads/src/publisher.c; see that file's header
comment for the scenario, the frame pattern, the options (-d, -n,
--period-ms, -b, --hang) and the required stdout markers. Any failure path
prints a line starting "FAIL:" and exits nonzero.
"""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from payload_frame import PayloadFrame
from payload_frame_zzdds import PayloadFrameDataWriter, PayloadFrameTypeSupport

FRAME_BYTES = 256 * 1024
MATCH_TIMEOUT_S = 30.0
SETTLE_S = 1.0
DRAIN_TIMEOUT_S = 60.0
HANG_TIMEOUT_S = 120.0
POLL_PERIOD_S = 0.02


def writer_matched(dw: DDS.DataWriter) -> int:
    status = DDS.PublicationMatchedStatus()
    return status.current_count if dw.get_publication_matched_status(status) == DDS.RETCODE_OK else -1


def main() -> int:
    argv = sys.argv[1:]
    domain_id, count, period_ms = 0, 20, 20
    best_effort = "-b" in argv
    hang = "--hang" in argv
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            domain_id = int(argv[i + 1])
        elif argv[i] == "-n":
            count = int(argv[i + 1])
        elif argv[i] == "--period-ms":
            period_ms = int(argv[i + 1])

    # PayloadFrame seq is FRAME_BYTES of this, from seq % 251 on.
    pattern = bytes(i % 251 for i in range(FRAME_BYTES + 251))

    factory = ext.DomainParticipantFactory.create()
    if factory is None:
        print("FAIL: DomainParticipantFactory.create() failed", file=sys.stderr)
        return 1
    dp = factory.create_participant(domain_id, None, None, 0)
    if dp is None:
        print(f"FAIL: create_participant() failed on domain {domain_id}", file=sys.stderr)
        return 1
    if PayloadFrameTypeSupport.register(dp, "PayloadFrame") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1
    topic = dp.create_topic("PayloadFrame", "PayloadFrame", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = (
        DDS.ReliabilityQosPolicyKind.BEST_EFFORT_RELIABILITY_QOS
        if best_effort
        else DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    )
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    dw = pub.create_datawriter(topic, dw_qos, None, 0)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: PayloadFrame", flush=True)
    writer = PayloadFrameDataWriter(dw)

    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while writer_matched(dw) < 1:
        if time.monotonic() > deadline:
            print(f"FAIL: no reader matched within {int(MATCH_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    time.sleep(SETTLE_S)

    for seq in range(count):
        start = seq % 251
        if writer.write(PayloadFrame(seq=seq, data=pattern[start : start + FRAME_BYTES])) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote seq={seq}", flush=True)
        if period_ms > 0:
            time.sleep(period_ms / 1000)

    if hang:
        print("Publisher: wrote all; waiting to be killed.", flush=True)
        time.sleep(HANG_TIMEOUT_S)
        print(f"FAIL: not killed within {int(HANG_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while writer_matched(dw) != 0:
        if time.monotonic() > deadline:
            print(f"FAIL: readers did not leave within {int(DRAIN_TIMEOUT_S)}s (matched: {writer_matched(dw)})", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    print("Publisher: done.", flush=True)

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
