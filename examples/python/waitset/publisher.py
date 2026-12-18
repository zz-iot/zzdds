#!/usr/bin/env python3
"""zzdds Python waitset publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS
from waitset_sample import WaitsetSample
from waitset_sample_zzdds import WaitsetSampleDataWriter, WaitsetSampleTypeSupport

SAMPLE_COUNT = 10
WAIT_STEP_SEC = 1
OVERALL_DEADLINE_S = 25.0
WATCHDOG_POLL_S = 0.05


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

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    dw = pub.create_datawriter(topic, dw_qos, None, 0)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: WaitsetSample")

    ws = DDS.WaitSet.create()
    if ws is None:
        print("FAIL: WaitSet.create() failed", file=sys.stderr)
        return 1

    sc = dw.get_statuscondition()
    if sc is None or sc.set_enabled_statuses(DDS.PUBLICATION_MATCHED_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_enabled_statuses() failed", file=sys.stderr)
        return 1
    if ws.attach_condition(sc) != DDS.RETCODE_OK:
        print("FAIL: attach_condition(StatusCondition) failed", file=sys.stderr)
        return 1

    gc = DDS.GuardCondition.create()
    if gc is None:
        print("FAIL: GuardCondition.create() failed", file=sys.stderr)
        return 1
    if ws.attach_condition(gc) != DDS.RETCODE_OK:
        print("FAIL: attach_condition(GuardCondition) failed", file=sys.stderr)
        return 1

    stop_ev = threading.Event()
    watchdog_th = start_watchdog(gc, stop_ev)

    wait_step = DDS.Duration_t(sec=WAIT_STEP_SEC, nanosec=0)

    matched = False
    while not matched:
        active: list[object] = []
        rc = ws.wait(active, wait_step)
        if rc == DDS.RETCODE_TIMEOUT:
            continue
        if rc != DDS.RETCODE_OK:
            print(f"FAIL: WaitSet.wait() returned {rc}", file=sys.stderr)
            return 1
        if any(c is gc for c in active):
            print("FAIL: watchdog fired before any reader matched", file=sys.stderr)
            return 1
        if any(c is sc for c in active):
            status = DDS.PublicationMatchedStatus()
            dw.get_publication_matched_status(status)
            if status.current_count > 0:
                print("Publisher: reader matched")
                matched = True

    writer = WaitsetSampleDataWriter(dw)
    for i in range(SAMPLE_COUNT):
        sample = WaitsetSample(count=i, priority=i, message="Hello waitset!")
        if writer.write(sample, 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at count={i}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote count={i} priority={i}")

    disconnected = False
    while not disconnected:
        active = []
        rc = ws.wait(active, wait_step)
        if rc == DDS.RETCODE_TIMEOUT:
            continue
        if rc != DDS.RETCODE_OK:
            print(f"FAIL: WaitSet.wait() returned {rc}", file=sys.stderr)
            return 1
        if any(c is gc for c in active):
            print("FAIL: watchdog fired before the reader disconnected", file=sys.stderr)
            return 1
        if any(c is sc for c in active):
            status = DDS.PublicationMatchedStatus()
            dw.get_publication_matched_status(status)
            if status.current_count == 0:
                print("Publisher: reader disconnected")
                disconnected = True

    stop_ev.set()
    watchdog_th.join()

    ws.detach_condition(gc)
    print("Publisher: StatusCondition remained attached through delete_datawriter (safe).")
    pub.delete_datawriter(dw)

    gc.destroy()
    ws.destroy()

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
