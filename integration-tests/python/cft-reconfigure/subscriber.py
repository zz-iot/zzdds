#!/usr/bin/env python3
"""integration-tests/python/cft-reconfigure -- subscriber."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from cft_event import CftEvent
from cft_event_zzdds import CftEventDataReader, CftEventDataWriter, CftEventTypeSupport

TOTAL_COUNT = 10
PHASE1_COUNT = 5
PHASE2_COUNT = 5
WITNESS_TIMEOUT_S = 45.0
SETTLE_WINDOW_S = 3.0
FINAL_TIMEOUT_S = 20.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


class ReaderState:
    def __init__(self, reader: CftEventDataReader) -> None:
        self.reader = reader
        self.lock = threading.Lock()
        self.received = [False] * TOTAL_COUNT
        self.count = 0
        self.failed = False


def make_listener(state: ReaderState) -> DDS.DataReaderListener:
    class Listener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            while True:
                sample = state.reader.take()
                if sample is None:
                    break
                if not sample.valid_data:
                    continue
                seq = sample.data.seq
                if seq < 0 or seq >= TOTAL_COUNT:
                    print(f"FAIL: unexpected seq={seq}", file=sys.stderr)
                    state.failed = True
                    return
                with state.lock:
                    if not state.received[seq]:
                        state.received[seq] = True
                        state.count += 1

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
    if CftEventTypeSupport.register(dp, "CftEvent") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("CftEvent", "CftEvent", None, None, 0)
    go_topic = dp.create_topic("GoTopic", "CftEvent", None, None, 0)
    if topic is None or go_topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: CftEvent")
    print("Create topic: GoTopic")

    sub = dp.create_subscriber(None, None, 0)
    pub = dp.create_publisher(None, None, 0)
    if sub is None or pub is None:
        print("FAIL: create_subscriber()/create_publisher() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    witness_dr = sub.create_datareader(topic, dr_qos, None, 0)
    if witness_dr is None:
        print("FAIL: create_datareader(witness) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: CftEvent (witness)")

    cft = dp.create_contentfilteredtopic("CftEvent_Filtered", topic, "seq >= %0", ["1000"])
    if cft is None:
        print("FAIL: create_contentfilteredtopic() failed", file=sys.stderr)
        return 1

    filter_expr = cft.get_filter_expression()
    if filter_expr != "seq >= %0":
        print(f'FAIL: get_filter_expression() returned "{filter_expr}", expected "seq >= %0"', file=sys.stderr)
        return 1
    readback_params: list[str] = []
    if cft.get_expression_parameters(readback_params) != DDS.RETCODE_OK or readback_params != ["1000"]:
        print(f'FAIL: get_expression_parameters() at creation returned {readback_params!r}, expected ["1000"]', file=sys.stderr)
        return 1
    related = cft.get_related_topic()
    if related is None or related.get_name() != "CftEvent":
        print("FAIL: get_related_topic() did not return the CftEvent topic", file=sys.stderr)
        return 1
    print("Subscriber: CFT introspection (filter_expression/expression_parameters/related_topic) verified at creation.")

    filtered_dr = sub.create_datareader(cft, dr_qos, None, 0)
    if filtered_dr is None:
        print("FAIL: create_datareader(filtered) failed", file=sys.stderr)
        return 1
    print("Create reader for topic: CftEvent_Filtered")

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    go_dw = pub.create_datawriter(go_topic, dw_qos, None, 0)
    if go_dw is None:
        print("FAIL: create_datawriter(GoTopic) failed", file=sys.stderr)
        return 1
    print("Create writer for topic: GoTopic")

    witness_state = ReaderState(CftEventDataReader(witness_dr))
    filtered_state = ReaderState(CftEventDataReader(filtered_dr))
    if (
        witness_dr.set_listener(make_listener(witness_state), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK
        or filtered_dr.set_listener(make_listener(filtered_state), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK
    ):
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    go_writer = CftEventDataWriter(go_dw)
    print("Subscriber: ready.")

    deadline = time.monotonic() + WITNESS_TIMEOUT_S
    while witness_state.count < PHASE1_COUNT:
        if witness_state.failed or filtered_state.failed:
            return 1
        if time.monotonic() > deadline:
            print(f"FAIL: witness reader only saw {witness_state.count}/{PHASE1_COUNT} phase1 samples", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    print(f"Subscriber: witnessed all {PHASE1_COUNT} phase1 samples via unfiltered reader.")

    time.sleep(SETTLE_WINDOW_S)
    if filtered_state.count != 0:
        print(f"FAIL: filtered reader received {filtered_state.count} phase1 samples despite threshold=1000", file=sys.stderr)
        return 1
    print("Subscriber: filtered reader correctly received zero phase1 samples (threshold=1000).")

    if cft.set_expression_parameters(["3"]) != DDS.RETCODE_OK:
        print("FAIL: set_expression_parameters() failed", file=sys.stderr)
        return 1
    readback2: list[str] = []
    if cft.get_expression_parameters(readback2) != DDS.RETCODE_OK or readback2 != ["3"]:
        print(f'FAIL: get_expression_parameters() after reconfigure returned {readback2!r}, expected ["3"]', file=sys.stderr)
        return 1
    print("Subscriber: set_expression_parameters() reconfigured threshold to 3, read-back verified.")

    if go_writer.write(CftEvent(seq=0), 0) != DDS.RETCODE_OK:
        print("FAIL: write(GoTopic) failed", file=sys.stderr)
        return 1
    print("Subscriber: sent go-ahead signal.")

    deadline = time.monotonic() + FINAL_TIMEOUT_S
    while witness_state.count < TOTAL_COUNT:
        if time.monotonic() > deadline:
            print(f"FAIL: witness reader only saw {witness_state.count}/{TOTAL_COUNT} total samples", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)
    print(f"Subscriber: witnessed all {TOTAL_COUNT} total samples via unfiltered reader.")

    deadline = time.monotonic() + FINAL_TIMEOUT_S
    while filtered_state.count < PHASE2_COUNT:
        if time.monotonic() > deadline:
            print(f"FAIL: filtered reader only saw {filtered_state.count}/{PHASE2_COUNT} phase2 samples", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    for seq in range(PHASE1_COUNT):
        if filtered_state.received[seq]:
            print(f"FAIL: filtered reader retroactively received phase1 seq={seq} after reconfigure", file=sys.stderr)
            return 1
    for seq in range(PHASE1_COUNT, TOTAL_COUNT):
        if not filtered_state.received[seq]:
            print(f"FAIL: filtered reader never received phase2 seq={seq} despite threshold=3", file=sys.stderr)
            return 1
    if filtered_state.count != PHASE2_COUNT:
        print(f"FAIL: filtered reader received {filtered_state.count} samples total, expected exactly {PHASE2_COUNT}", file=sys.stderr)
        return 1
    print("Subscriber: filtered reader received exactly the post-reconfigure samples {5..9}, confirming live re-filtering without CFT recreation.")
    print("Subscriber: done.")

    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
