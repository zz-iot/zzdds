#!/usr/bin/env python3
"""integration-tests/python/shmem-payloads -- subscriber.

Python port of c/shmem-payloads/src/subscriber.c; see that file's header
comment for the modes (default, --late, --hold K, --outlive), the frame
check and the required stdout markers. Any failure path prints a line
starting "FAIL:" and exits nonzero.
"""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from payload_frame_zzdds import PayloadFrameDataReader, PayloadFrameTypeSupport

FRAME_BYTES = 256 * 1024
LATE_MIN = 10
BATCH = 64
RECEIVE_TIMEOUT_S = 60.0
HOLD_TIMEOUT_S = 120.0
POLL_PERIOD_S = 0.02


def reader_matched(dr: DDS.DataReader) -> int:
    status = DDS.SubscriptionMatchedStatus()
    return status.current_count if dr.get_subscription_matched_status(status) == DDS.RETCODE_OK else -1


class Frames:
    def __init__(self, count: int) -> None:
        self.pattern = bytes(i % 251 for i in range(FRAME_BYTES + 251))
        self.count = count
        self.seen = [False] * count
        self.seen_n = 0
        self.last_seq = -1

    def check(self, seq: int, data: bytes) -> None:
        """Exits unless `data` is frame `seq`, byte for byte."""
        if seq < 0 or seq >= self.count:
            print(f"FAIL: unexpected seq={seq}", file=sys.stderr)
            sys.exit(1)
        if len(data) != FRAME_BYTES:
            print(f"FAIL: seq={seq} is {len(data)} bytes, not {FRAME_BYTES}", file=sys.stderr)
            sys.exit(1)
        start = seq % 251
        if data != self.pattern[start : start + FRAME_BYTES]:
            print(f"FAIL: seq={seq} differs from its pattern", file=sys.stderr)
            sys.exit(1)

    def add(self, seq: int) -> None:
        self.last_seq = seq
        if self.seen[seq]:
            return
        self.seen[seq] = True
        self.seen_n += 1
        print(f"Subscriber: received seq={seq} intact.", flush=True)

    def reset(self) -> None:
        self.seen = [False] * self.count
        self.seen_n = 0

    def poll(self, reader: PayloadFrameDataReader, take: bool) -> None:
        """Checks every frame not yet read (with `take`, every frame, taken)."""
        if take:
            samples = reader.take_n(BATCH, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
        else:
            samples = reader.read_n(BATCH, DDS.NOT_READ_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
        for s in samples:
            if not s.valid_data:
                continue
            self.check(s.data.seq, bytes(s.data.data))
            self.add(s.data.seq)


def main() -> int:
    argv = sys.argv[1:]
    domain_id, count, hold = 0, 20, 5
    best_effort = "-b" in argv
    mode = "normal"
    for i, arg in enumerate(argv):
        if arg in ("-d", "--domain") and i + 1 < len(argv):
            domain_id = int(argv[i + 1])
        elif arg == "-n" and i + 1 < len(argv):
            count = int(argv[i + 1])
        elif arg == "--late":
            mode = "late"
        elif arg == "--hold" and i + 1 < len(argv):
            mode = "hold"
            hold = int(argv[i + 1])
        elif arg == "--outlive":
            mode = "outlive"
    frames = Frames(count)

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
    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1
    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = (
        DDS.ReliabilityQosPolicyKind.BEST_EFFORT_RELIABILITY_QOS
        if best_effort
        else DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    )
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: PayloadFrame", flush=True)
    print("Subscriber: ready.", flush=True)
    reader = PayloadFrameDataReader(raw_reader)

    want = LATE_MIN if mode == "late" else hold if mode == "hold" else count
    take = mode in ("normal", "late")
    deadline = time.monotonic() + RECEIVE_TIMEOUT_S
    while frames.seen_n < want or (mode == "late" and frames.last_seq != count - 1):
        if time.monotonic() > deadline:
            print(
                f"FAIL: received {frames.seen_n}/{want} frames within {int(RECEIVE_TIMEOUT_S)}s (matched: {reader_matched(raw_reader)})",
                file=sys.stderr,
            )
            return 1
        frames.poll(reader, take)
        time.sleep(POLL_PERIOD_S)

    if mode == "hold":
        print(f"Subscriber: holding {frames.seen_n} frames.", flush=True)
        time.sleep(HOLD_TIMEOUT_S)
        print(f"FAIL: not killed within {int(HOLD_TIMEOUT_S)}s", file=sys.stderr)
        return 1
    if mode == "outlive":
        print(f"Subscriber: holding {frames.seen_n} frames.", flush=True)
        # Its participant's lease expires: unmatched, while this reader still
        # holds its frames in the dead writer's segment.
        deadline = time.monotonic() + RECEIVE_TIMEOUT_S
        while reader_matched(raw_reader) != 0:
            if time.monotonic() > deadline:
                print(f"FAIL: the writer was still matched after {int(RECEIVE_TIMEOUT_S)}s", file=sys.stderr)
                return 1
            time.sleep(POLL_PERIOD_S)
        print("Subscriber: the writer is gone.", flush=True)
        held = frames.seen_n
        frames.reset()
        frames.poll(reader, True)
        if frames.seen_n != held:
            print(f"FAIL: took {frames.seen_n} of the {held} frames held", file=sys.stderr)
            return 1
        print(f"Subscriber: took {frames.seen_n} frames intact after the writer died.", flush=True)

    print("Subscriber: done.", flush=True)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
