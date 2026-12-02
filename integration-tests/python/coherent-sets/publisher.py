#!/usr/bin/env python3
"""integration-tests/python/coherent-sets -- publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from pose_group import (
    Position,
    PositionDataWriter,
    PositionTypeSupport,
    Velocity,
    VelocityDataWriter,
    VelocityTypeSupport,
)

GROUP_COUNT = 20
WRITE_GAP_S = 0.008
READER_READY_TIMEOUT_S = 10.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


class WriterSyncState:
    def __init__(self) -> None:
        self.reader_ready = threading.Event()
        self.ever_matched = threading.Event()
        self.lock = threading.Lock()
        self.matched_count = 0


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

    if PositionTypeSupport.register(dp, "Position") != DDS.RETCODE_OK or VelocityTypeSupport.register(dp, "Velocity") != DDS.RETCODE_OK:
        print("FAIL: register TypeSupport failed", file=sys.stderr)
        return 1

    pos_topic = dp.create_topic("Position", "Position", None, None, 0)
    vel_topic = dp.create_topic("Velocity", "Velocity", None, None, 0)
    if pos_topic is None or vel_topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: Position")
    print("Create topic: Velocity")

    pub_qos = DDS.PublisherQos()
    pub_qos.presentation.access_scope = DDS.PresentationQosPolicyAccessScopeKind.GROUP_PRESENTATION_QOS
    pub_qos.presentation.coherent_access = True
    pub_qos.presentation.ordered_access = True

    pub = dp.create_publisher(pub_qos, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    z_pub = runtime.as_zzdds_publisher(pub)
    if z_pub is None:
        print("FAIL: as_zzdds_publisher() failed", file=sys.stderr)
        return 1

    pos_state = WriterSyncState()
    vel_state = WriterSyncState()
    pos_dw = z_pub.create_datawriter_ex(pos_topic, dw_qos, make_listener(pos_state), DDS.PUBLICATION_MATCHED_STATUS)
    vel_dw = z_pub.create_datawriter_ex(vel_topic, dw_qos, make_listener(vel_state), DDS.PUBLICATION_MATCHED_STATUS)
    if pos_dw is None or vel_dw is None:
        print("FAIL: create_datawriter_ex() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: Position")
    print("Create writer for topic: Velocity")

    if not pos_state.reader_ready.wait(timeout=READER_READY_TIMEOUT_S) or not vel_state.reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    pos_writer = PositionDataWriter(pos_dw)
    vel_writer = VelocityDataWriter(vel_dw)

    for gid in range(GROUP_COUNT):
        if pub.begin_coherent_changes() != DDS.RETCODE_OK:
            print(f"FAIL: begin_coherent_changes() failed at group={gid}", file=sys.stderr)
            return 1
        if pos_writer.write(Position(group_id=gid, x=float(gid), y=float(gid) * 2.0), 0) != DDS.RETCODE_OK:
            print(f"FAIL: Position write() failed at group={gid}", file=sys.stderr)
            return 1
        time.sleep(WRITE_GAP_S)
        if vel_writer.write(Velocity(group_id=gid, vx=float(gid) * 0.5, vy=float(gid) * 1.5), 0) != DDS.RETCODE_OK:
            print(f"FAIL: Velocity write() failed at group={gid}", file=sys.stderr)
            return 1
        if pub.end_coherent_changes() != DDS.RETCODE_OK:
            print(f"FAIL: end_coherent_changes() failed at group={gid}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote group {gid}")

    print("Publisher: done.")

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with pos_state.lock, vel_state.lock:
            done = (
                pos_state.ever_matched.is_set()
                and pos_state.matched_count == 0
                and vel_state.ever_matched.is_set()
                and vel_state.matched_count == 0
            )
        if done:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: subscriber did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    if pub.delete_datawriter(pos_dw) != DDS.RETCODE_OK or pub.delete_datawriter(vel_dw) != DDS.RETCODE_OK:
        print("FAIL: delete_datawriter() did not return RETCODE_OK", file=sys.stderr)
        return 1

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
