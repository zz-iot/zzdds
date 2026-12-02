#!/usr/bin/env python3
"""integration-tests/python/coherent-sets -- subscriber."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from pose_group import (
    PositionDataReader,
    PositionTypeSupport,
    VelocityDataReader,
    VelocityTypeSupport,
)

GROUP_COUNT = 20
WAIT_STEP_SEC = 1
OVERALL_DEADLINE_S = 30.0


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

    sub_qos = DDS.SubscriberQos()
    sub_qos.presentation.access_scope = DDS.PresentationQosPolicyAccessScopeKind.GROUP_PRESENTATION_QOS
    sub_qos.presentation.coherent_access = True
    sub_qos.presentation.ordered_access = True

    sub = dp.create_subscriber(sub_qos, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    pos_dr = sub.create_datareader(pos_topic, dr_qos, None, 0)
    vel_dr = sub.create_datareader(vel_topic, dr_qos, None, 0)
    if pos_dr is None or vel_dr is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: Position")
    print("Create reader for topic: Velocity")

    pos_reader = PositionDataReader(pos_dr)
    vel_reader = VelocityDataReader(vel_dr)

    ws = DDS.WaitSet.create()
    pos_rc = pos_dr.create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
    vel_rc = vel_dr.create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
    if ws is None or pos_rc is None or vel_rc is None:
        print("FAIL: WaitSet/ReadCondition creation failed", file=sys.stderr)
        return 1
    if ws.attach_condition(pos_rc) != DDS.RETCODE_OK or ws.attach_condition(vel_rc) != DDS.RETCODE_OK:
        print("FAIL: attach_condition() failed", file=sys.stderr)
        return 1

    pos_order: list[int] = []
    vel_order: list[int] = []
    wait_step = DDS.Duration_t(sec=WAIT_STEP_SEC, nanosec=0)
    deadline = time.monotonic() + OVERALL_DEADLINE_S

    while len(pos_order) < GROUP_COUNT or len(vel_order) < GROUP_COUNT:
        if time.monotonic() > deadline:
            print(f"FAIL: only received position={len(pos_order)} velocity={len(vel_order)}/{GROUP_COUNT}", file=sys.stderr)
            return 1
        active: list[object] = []
        wr = ws.wait(active, wait_step)
        if wr == DDS.RETCODE_TIMEOUT:
            continue
        if wr != DDS.RETCODE_OK:
            print(f"FAIL: WaitSet.wait() returned {wr}", file=sys.stderr)
            return 1

        if sub.begin_access() != DDS.RETCODE_OK:
            print("FAIL: begin_access() failed", file=sys.stderr)
            return 1
        for s in pos_reader.take_n(GROUP_COUNT):
            if s.valid_data:
                pos_order.append(s.data.group_id)
        for s in vel_reader.take_n(GROUP_COUNT):
            if s.valid_data:
                vel_order.append(s.data.group_id)
        if sub.end_access() != DDS.RETCODE_OK:
            print("FAIL: end_access() failed", file=sys.stderr)
            return 1

        if len(pos_order) != len(vel_order):
            print(
                f"FAIL: atomicity violated -- position count={len(pos_order)} velocity count={len(vel_order)}",
                file=sys.stderr,
            )
            return 1
        for i in range(len(pos_order)):
            if pos_order[i] != vel_order[i]:
                print(
                    f"FAIL: atomicity violated at index {i} -- position={pos_order[i]} velocity={vel_order[i]}",
                    file=sys.stderr,
                )
                return 1
        if pos_order:
            print(f"Subscriber: group {pos_order[-1]} paired (position+velocity).")

    for i in range(GROUP_COUNT):
        if pos_order[i] != i or vel_order[i] != i:
            print(f"FAIL: ordered_access violated at index {i}", file=sys.stderr)
            return 1

    print(f"Subscriber: received all {GROUP_COUNT} groups, atomic and ordered.")

    ws.detach_condition(pos_rc)
    ws.detach_condition(vel_rc)
    pos_dr.delete_readcondition(pos_rc)
    vel_dr.delete_readcondition(vel_rc)
    sub.delete_datareader(pos_dr)
    sub.delete_datareader(vel_dr)
    ws.destroy()
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
