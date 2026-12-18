#!/usr/bin/env python3
"""integration-tests/python/sample-rejected-lost -- publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from status_event import StatusEvent
from status_event_zzdds import StatusEventDataWriter, StatusEventTypeSupport

READER_READY_TIMEOUT_S = 10.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


class WriterSyncState:
    def __init__(self) -> None:
        self.reader_ready = threading.Event()
        self.ever_matched = threading.Event()
        self.lock = threading.Lock()
        self.matched_count = 0


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def make_listener(state: WriterSyncState) -> ext.DataWriterListenerEx:
    class Listener(ext.DataWriterListenerEx):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with state.lock:
                state.matched_count = s.current_count
            if s.current_count > 0:
                state.ever_matched.set()

        def on_reliable_reader_ready(self, reader_handle: int, is_ready: bool) -> None:
            if is_ready:
                state.reader_ready.set()

    return Listener()


def writer_matched(dw: DDS.DataWriter) -> int:
    status = DDS.PublicationMatchedStatus()
    return status.current_count if dw.get_publication_matched_status(status) == DDS.RETCODE_OK else -1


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

    if StatusEventTypeSupport.register(dp, "StatusEvent") != DDS.RETCODE_OK:
        print("FAIL: register StatusEventTypeSupport failed", file=sys.stderr)
        return 1

    rejected_topic = dp.create_topic("RejectedTopic", "StatusEvent", None, None, 0)
    lost_topic = dp.create_topic("LostTopic", "StatusEvent", None, None, 0)
    sync_topic = dp.create_topic("SyncTopic", "StatusEvent", None, None, 0)
    if rejected_topic is None or lost_topic is None or sync_topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: RejectedTopic")
    print("Create topic: LostTopic")
    print("Create topic: SyncTopic")

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    lost_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(lost_qos)
    lost_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    lost_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS
    lost_qos.history.depth = 1
    lost_qos.durability.kind = DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS

    z_pub = runtime.as_zzdds_publisher(pub)
    if z_pub is None:
        print("FAIL: as_zzdds_publisher() failed", file=sys.stderr)
        return 1

    rejected_state = WriterSyncState()
    sync_state = WriterSyncState()
    lost_state = WriterSyncState()

    lost_dw = z_pub.create_datawriter_ex(lost_topic, lost_qos, make_listener(lost_state), DDS.PUBLICATION_MATCHED_STATUS)
    if lost_dw is None:
        print("FAIL: create_datawriter(LostTopic) failed", file=sys.stderr)
        return 1
    print("Create writer for topic: LostTopic")

    lost_writer = StatusEventDataWriter(lost_dw)
    for seq in range(5):
        if lost_writer.write(StatusEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: LostTopic write() failed at seq={seq}", file=sys.stderr)
            return 1
    print("Publisher: wrote 5 samples on LostTopic (KEEP_LAST depth=1, no reader matched yet).")

    rejected_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(rejected_qos)
    rejected_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    rejected_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    rejected_dw = z_pub.create_datawriter_ex(
        rejected_topic, rejected_qos, make_listener(rejected_state), DDS.PUBLICATION_MATCHED_STATUS
    )
    if rejected_dw is None:
        print("FAIL: create_datawriter(RejectedTopic) failed", file=sys.stderr)
        return 1
    print("Create writer for topic: RejectedTopic")

    sync_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(sync_qos)
    sync_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    sync_dw = z_pub.create_datawriter_ex(
        sync_topic, sync_qos, make_listener(sync_state), DDS.PUBLICATION_MATCHED_STATUS
    )
    if sync_dw is None:
        print("FAIL: create_datawriter(SyncTopic) failed", file=sys.stderr)
        return 1
    print("Create writer for topic: SyncTopic", flush=True)

    deadline = time.monotonic() + READER_READY_TIMEOUT_S
    while not (rejected_state.reader_ready.is_set() and sync_state.reader_ready.is_set()):
        if time.monotonic() > deadline:
            print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    rejected_writer = StatusEventDataWriter(rejected_dw)
    for seq in range(5):
        if rejected_writer.write(StatusEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: RejectedTopic write() failed at seq={seq}", file=sys.stderr)
            return 1
    print("Publisher: wrote 5 samples on RejectedTopic (up to 2 expected rejected).")

    sync_writer = StatusEventDataWriter(sync_dw)
    if sync_writer.write(StatusEvent(seq=0), 0) != DDS.RETCODE_OK:
        print("FAIL: SyncTopic write() failed", file=sys.stderr)
        return 1
    print("Publisher: sync sent.")
    print("Publisher: done.", flush=True)

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with rejected_state.lock, sync_state.lock, lost_state.lock:
            done = (
                rejected_state.ever_matched.is_set()
                and rejected_state.matched_count == 0
                and sync_state.ever_matched.is_set()
                and sync_state.matched_count == 0
                and lost_state.ever_matched.is_set()
                and lost_state.matched_count == 0
            )
            r_mc, s_mc, l_mc = rejected_state.matched_count, sync_state.matched_count, lost_state.matched_count
        if done:
            break
        if time.monotonic() > deadline:
            print(
                f"  matched: Rejected listener={r_mc} ever={rejected_state.ever_matched.is_set()} status={writer_matched(rejected_dw)}",
                file=sys.stderr,
            )
            print(
                f"  matched: Sync listener={s_mc} ever={sync_state.ever_matched.is_set()} status={writer_matched(sync_dw)}",
                file=sys.stderr,
            )
            print(
                f"  matched: Lost listener={l_mc} ever={lost_state.ever_matched.is_set()} status={writer_matched(lost_dw)}",
                file=sys.stderr,
            )
            print(f"FAIL: subscriber did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    if (
        pub.delete_datawriter(rejected_dw) != DDS.RETCODE_OK
        or pub.delete_datawriter(lost_dw) != DDS.RETCODE_OK
        or pub.delete_datawriter(sync_dw) != DDS.RETCODE_OK
    ):
        print("FAIL: delete_datawriter() did not return RETCODE_OK", file=sys.stderr)
        return 1

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
