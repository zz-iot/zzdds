#!/usr/bin/env python3
"""zzdds Python waitset subscriber."""
from __future__ import annotations

import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS
from waitset_sample_zzdds import WaitsetSampleDataReader, WaitsetSampleTypeSupport

EXPECTED_SAMPLES = 10
HIGH_PRIORITY_THRESHOLD = "4"
WAIT_STEP_SEC = 1
OVERALL_DEADLINE_S = 30.0


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def start_watchdog(gc: DDS.GuardCondition, stop_ev: threading.Event) -> threading.Thread:
    def _run() -> None:
        if not stop_ev.wait(timeout=OVERALL_DEADLINE_S):
            print("Watchdog: overall deadline exceeded, triggering GuardCondition")
            gc.set_trigger_value(True)

    th = threading.Thread(target=_run, daemon=True)
    th.start()
    return th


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

    if WaitsetSampleTypeSupport.register(dp, "WaitsetSample") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("WaitsetSample", "WaitsetSample", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: WaitsetSample")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    dr = sub.create_datareader(topic, dr_qos, None, 0)
    if dr is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: WaitsetSample")

    ws = DDS.WaitSet.create()
    if ws is None:
        print("FAIL: WaitSet.create() failed", file=sys.stderr)
        return 1

    sc = dr.get_statuscondition()
    if sc is None or sc.set_enabled_statuses(DDS.SUBSCRIPTION_MATCHED_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_enabled_statuses() failed", file=sys.stderr)
        return 1

    rc_cond = dr.create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
    if rc_cond is None:
        print("FAIL: create_readcondition() failed", file=sys.stderr)
        return 1

    qc_cond = dr.create_querycondition(
        DDS.ANY_SAMPLE_STATE,
        DDS.ANY_VIEW_STATE,
        DDS.ANY_INSTANCE_STATE,
        "priority > %0",
        [HIGH_PRIORITY_THRESHOLD],
    )
    if qc_cond is None:
        print("FAIL: create_querycondition() failed", file=sys.stderr)
        return 1

    gc = DDS.GuardCondition.create()
    if gc is None:
        print("FAIL: GuardCondition.create() failed", file=sys.stderr)
        return 1

    if (
        ws.attach_condition(sc) != DDS.RETCODE_OK
        or ws.attach_condition(rc_cond) != DDS.RETCODE_OK
        or ws.attach_condition(qc_cond) != DDS.RETCODE_OK
        or ws.attach_condition(gc) != DDS.RETCODE_OK
    ):
        print("FAIL: attach_condition() failed", file=sys.stderr)
        return 1

    attached: list[object] = []
    if ws.get_conditions(attached) != DDS.RETCODE_OK:
        print("FAIL: WaitSet.get_conditions() failed", file=sys.stderr)
        return 1
    if len(attached) != 4:
        print(f"FAIL: WaitSet.get_conditions() returned {len(attached)} conditions, expected 4", file=sys.stderr)
        return 1

    stop_ev = threading.Event()
    watchdog_th = start_watchdog(gc, stop_ev)

    reader = WaitsetSampleDataReader(dr)
    wait_step = DDS.Duration_t(sec=WAIT_STEP_SEC, nanosec=0)

    received = 0
    matched_logged = False
    while received < EXPECTED_SAMPLES:
        active: list[object] = []
        wr = ws.wait(active, wait_step)
        if wr == DDS.RETCODE_TIMEOUT:
            continue
        if wr != DDS.RETCODE_OK:
            print(f"FAIL: WaitSet.wait() returned {wr}", file=sys.stderr)
            return 1
        if any(c is gc for c in active):
            print(f"FAIL: watchdog fired -- only received {received}/{EXPECTED_SAMPLES} samples", file=sys.stderr)
            return 1
        if not matched_logged and any(c is sc for c in active):
            status = DDS.SubscriptionMatchedStatus()
            dr.get_subscription_matched_status(status)
            if status.current_count > 0:
                print("Subscriber: writer matched")
                matched_logged = True

        if not any(c is qc_cond or c is rc_cond for c in active):
            continue

        high_samples = reader.take_w_condition(qc_cond, EXPECTED_SAMPLES)
        low_samples = reader.take_n(EXPECTED_SAMPLES, DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
        for s in [*high_samples, *low_samples]:
            if not s.valid_data:
                continue
            if s.data.priority > 4:
                print(f"Subscriber: high-priority count={s.data.count} priority={s.data.priority}")
            else:
                print(f"Subscriber: low-priority count={s.data.count} priority={s.data.priority}")
            received += 1

    print(f"Subscriber: received all {EXPECTED_SAMPLES} samples.")

    stop_ev.set()
    watchdog_th.join()

    ws.detach_condition(sc)
    ws.detach_condition(rc_cond)
    ws.detach_condition(qc_cond)
    ws.detach_condition(gc)
    dr.delete_readcondition(rc_cond)
    dr.delete_readcondition(qc_cond)
    sub.delete_datareader(dr)

    gc.destroy()
    ws.destroy()

    print("Subscriber: done.")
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
