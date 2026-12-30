#!/usr/bin/env python3
"""integration-tests/python/delete-contained-entities -- session."""
from __future__ import annotations

import os
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from session_event import SessionEvent
from session_event_zzdds import SessionEventDataReader, SessionEventDataWriter, SessionEventTypeSupport

SAMPLE_COUNT = 5
RECEIVE_TARGET = 2
READER_READY_TIMEOUT_S = 10.0
RECEIVE_TIMEOUT_S = 20.0
WAIT_STEP_SEC = 1
POLL_PERIOD_S = 0.02

PHASE_RUNNING = 0
PHASE_DELETING = 1
PHASE_DELETED = 2


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def main() -> int:
    domain_id = parse_domain(sys.argv[1:])
    phase = [PHASE_RUNNING]

    def fail_if_torn_down(cb: str, topic: str, s: object) -> None:
        p = phase[0]
        if p == PHASE_RUNNING:
            return
        when = "during" if p == PHASE_DELETING else "after"
        print(f"FAIL: listener fired {when} delete_contained_entities: {cb} on {topic}", file=sys.stderr)
        os._exit(1)

    factory = ext.DomainParticipantFactory.create()
    if factory is None:
        print("FAIL: DomainParticipantFactory.create() failed", file=sys.stderr)
        return 1
    dp = factory.create_participant(domain_id, None, None, 0)
    if dp is None:
        print(f"FAIL: create_participant() failed on domain {domain_id}", file=sys.stderr)
        return 1
    if SessionEventTypeSupport.register(dp, "SessionEvent") != DDS.RETCODE_OK:
        print("FAIL: register SessionEventTypeSupport failed", file=sys.stderr)
        return 1

    out1_topic = dp.create_topic("SessionOut1", "SessionEvent", None, None, 0)
    out2_topic = dp.create_topic("SessionOut2", "SessionEvent", None, None, 0)
    in_topic = dp.create_topic("SessionIn", "SessionEvent", None, None, 0)
    if out1_topic is None or out2_topic is None or in_topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: SessionOut1")
    print("Create topic: SessionOut2")
    print("Create topic: SessionIn")

    pub = dp.create_publisher(None, None, 0)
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

    out1_ready = threading.Event()
    out2_ready = threading.Event()

    def make_w_listener(ev: threading.Event, tname: str) -> ext.DataWriterListenerEx:
        class WL(ext.DataWriterListenerEx):
            def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
                fail_if_torn_down("on_publication_matched", tname, s)

            def on_reliable_reader_ready(self, reader_handle: int, is_ready: bool) -> None:
                if is_ready:
                    ev.set()

        return WL()

    out1_dw = z_pub.create_datawriter_ex(out1_topic, dw_qos, make_w_listener(out1_ready, "SessionOut1"), DDS.PUBLICATION_MATCHED_STATUS)
    out2_dw = z_pub.create_datawriter_ex(out2_topic, dw_qos, make_w_listener(out2_ready, "SessionOut2"), DDS.PUBLICATION_MATCHED_STATUS)
    if out1_dw is None or out2_dw is None:
        print("FAIL: create_datawriter_ex() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: SessionOut1")
    print("Create writer for topic: SessionOut2")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    in_matched = threading.Event()
    cft_matched = threading.Event()

    def make_r_listener(ev: threading.Event, tname: str) -> DDS.DataReaderListener:
        class RL(DDS.DataReaderListener):
            def on_subscription_matched(self, r: DDS.DataReader | None, s: DDS.SubscriptionMatchedStatus) -> None:
                fail_if_torn_down("on_subscription_matched", tname, s)
                if s.current_count > 0:
                    ev.set()

        return RL()

    in_dr = sub.create_datareader(in_topic, dr_qos, make_r_listener(in_matched, "SessionIn"), DDS.SUBSCRIPTION_MATCHED_STATUS)
    if in_dr is None:
        print("FAIL: create_datareader(SessionIn) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: SessionIn")

    cft = dp.create_contentfilteredtopic("SessionIn_cft", in_topic, "seq >= 0", [])
    if cft is None:
        print("FAIL: create_contentfilteredtopic() failed", file=sys.stderr)
        return 1
    cft_dr = sub.create_datareader(cft, dr_qos, make_r_listener(cft_matched, "SessionIn_cft"), DDS.SUBSCRIPTION_MATCHED_STATUS)
    if cft_dr is None:
        print("FAIL: create_datareader(SessionIn_cft) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: SessionIn_cft")

    ws = DDS.WaitSet.create()
    in_rc = in_dr.create_readcondition(DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE)
    if ws is None or in_rc is None or ws.attach_condition(in_rc) != DDS.RETCODE_OK:
        print("FAIL: WaitSet/ReadCondition setup failed", file=sys.stderr)
        return 1

    out1_writer = SessionEventDataWriter(out1_dw)
    out2_writer = SessionEventDataWriter(out2_dw)
    in_reader = SessionEventDataReader(in_dr)

    if not out1_ready.wait(timeout=READER_READY_TIMEOUT_S) or not out2_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1
    if not in_matched.wait(timeout=READER_READY_TIMEOUT_S) or not cft_matched.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: readers not matched within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    for seq in range(SAMPLE_COUNT):
        if out1_writer.write(SessionEvent(seq=seq), 0) != DDS.RETCODE_OK or out2_writer.write(SessionEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq={seq}", file=sys.stderr)
            return 1
    print(f"Session: wrote {SAMPLE_COUNT} samples on SessionOut1/SessionOut2")

    received = 0
    wait_step = DDS.Duration_t(sec=WAIT_STEP_SEC, nanosec=0)
    deadline = time.monotonic() + RECEIVE_TIMEOUT_S
    while received < RECEIVE_TARGET:
        if time.monotonic() > deadline:
            print(f"FAIL: session did not receive from peer (got {received})", file=sys.stderr)
            return 1
        active: list[object] = []
        wr = ws.wait(active, wait_step)
        if wr == DDS.RETCODE_TIMEOUT:
            continue
        if wr != DDS.RETCODE_OK:
            print(f"FAIL: WaitSet.wait() returned {wr}", file=sys.stderr)
            return 1
        for s in in_reader.take_n(SAMPLE_COUNT):
            if s.valid_data:
                received += 1
    print(f"Session: received {received} samples from peer.")

    # Deleting a reliable writer drops what its readers have not
    # acknowledged: wait for the peer's acks before the teardown.
    for dw in (out1_dw, out2_dw):
        ack_rc = dw.wait_for_acknowledgments(DDS.Duration_t(sec=10, nanosec=0))
        if ack_rc != DDS.RETCODE_OK:
            print(f"FAIL: wait_for_acknowledgments() returned {ack_rc}", file=sys.stderr)
            return 1

    phase[0] = PHASE_DELETING
    rc1 = dp.delete_contained_entities()
    if rc1 != DDS.RETCODE_OK:
        print(f"FAIL: delete_contained_entities() returned {rc1}", file=sys.stderr)
        return 1
    phase[0] = PHASE_DELETED

    rc2 = factory.delete_participant(dp)
    if rc2 != DDS.RETCODE_OK:
        print(f"FAIL: delete_participant() returned {rc2} after delete_contained_entities", file=sys.stderr)
        return 1

    ws.destroy()
    factory.destroy()
    print("Session: torn down via delete_contained_entities.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
