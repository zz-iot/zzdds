#!/usr/bin/env python3
"""integration-tests/python/delete-contained-entities -- peer."""
from __future__ import annotations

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
DISCONNECT_TIMEOUT_S = 30.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


class MatchState:
    def __init__(self) -> None:
        self.ever_matched = threading.Event()
        self.reader_ready = threading.Event()
        self.lock = threading.Lock()
        self.matched_count = 0


def make_writer_listener(state: MatchState) -> ext.DataWriterListenerEx:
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


def make_reader_listener(state: MatchState) -> DDS.DataReaderListener:
    class Listener(DDS.DataReaderListener):
        def on_subscription_matched(self, r: DDS.DataReader | None, s: DDS.SubscriptionMatchedStatus) -> None:
            with state.lock:
                state.matched_count = s.current_count
            if s.current_count > 0:
                state.ever_matched.set()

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
    sub = dp.create_subscriber(None, None, 0)
    if pub is None or sub is None:
        print("FAIL: create_publisher/create_subscriber failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    writer_state = MatchState()
    out1_state = MatchState()
    out2_state = MatchState()

    z_pub = runtime.as_zzdds_publisher(pub)
    if z_pub is None:
        print("FAIL: as_zzdds_publisher() failed", file=sys.stderr)
        return 1
    in_dw = z_pub.create_datawriter_ex(in_topic, dw_qos, make_writer_listener(writer_state), DDS.PUBLICATION_MATCHED_STATUS)
    if in_dw is None:
        print("FAIL: create_datawriter(SessionIn) failed", file=sys.stderr)
        return 1
    print("Create writer for topic: SessionIn")

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    out1_dr = sub.create_datareader(out1_topic, dr_qos, make_reader_listener(out1_state), DDS.SUBSCRIPTION_MATCHED_STATUS)
    out2_dr = sub.create_datareader(out2_topic, dr_qos, make_reader_listener(out2_state), DDS.SUBSCRIPTION_MATCHED_STATUS)
    if out1_dr is None or out2_dr is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: SessionOut1")
    print("Create reader for topic: SessionOut2")

    in_writer = SessionEventDataWriter(in_dw)
    out1_reader = SessionEventDataReader(out1_dr)
    out2_reader = SessionEventDataReader(out2_dr)

    if not writer_state.reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    for seq in range(SAMPLE_COUNT):
        if in_writer.write(SessionEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq={seq}", file=sys.stderr)
            return 1
    print(f"Peer: wrote {SAMPLE_COUNT} samples on SessionIn")

    r1 = 0
    r2 = 0
    deadline = time.monotonic() + RECEIVE_TIMEOUT_S
    while r1 < RECEIVE_TARGET or r2 < RECEIVE_TARGET:
        if time.monotonic() > deadline:
            print(f"FAIL: peer did not receive from session (out1={r1} out2={r2})", file=sys.stderr)
            return 1
        for s in out1_reader.take_n(SAMPLE_COUNT):
            if s.valid_data:
                r1 += 1
        for s in out2_reader.take_n(SAMPLE_COUNT):
            if s.valid_data:
                r2 += 1
        if r1 < RECEIVE_TARGET or r2 < RECEIVE_TARGET:
            time.sleep(POLL_PERIOD_S)
    print(f"Peer: received from session (out1={r1} out2={r2}).")

    deadline = time.monotonic() + DISCONNECT_TIMEOUT_S
    while True:
        with writer_state.lock, out1_state.lock, out2_state.lock:
            done = (
                writer_state.ever_matched.is_set()
                and writer_state.matched_count == 0
                and out1_state.ever_matched.is_set()
                and out1_state.matched_count == 0
                and out2_state.ever_matched.is_set()
                and out2_state.matched_count == 0
            )
        if done:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: peer never saw a clean disconnect within {int(DISCONNECT_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    print("Peer: session disconnected cleanly.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
