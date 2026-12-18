#!/usr/bin/env python3
"""zzdds Python raw-loan publisher (zero-copy WriterLoan memoryview)."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

import zidl_cdr
from zzdds import DDS, ext, runtime
from loaned_ping import LoanedPing
from loaned_ping_zzdds import LoanedPingTypeSupport

SAMPLE_COUNT = 5
CANCELLED_SEQ_NUM = -1
READER_READY_TIMEOUT_S = 10.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def encode_payload(value: LoanedPing) -> bytes:
    w = zidl_cdr.CdrWriter(version=zidl_cdr.XcdrVersion.XCDR1, order=zidl_cdr.ByteOrder.LITTLE)
    w.write_encap_header(LoanedPing.EXTENSIBILITY)
    value.serialize(w)
    return w.to_bytes()


def publish_loaned(writer: DDS.DataWriter, value: LoanedPing) -> bool:
    payload = encode_payload(value)
    rc, loan = runtime.loan_raw(writer, len(payload))
    if rc != DDS.RETCODE_OK or loan is None:
        return False
    with loan.view() as mv:
        mv[:] = payload
    return loan.publish(value.compute_key_hash(), 0, int(DDS.WriteKind.ALIVE_WRITE_KIND), -1, 0xFFFFFFFF) == DDS.RETCODE_OK


def loan_and_cancel(writer: DDS.DataWriter, value: LoanedPing) -> bool:
    payload = encode_payload(value)
    rc, loan = runtime.loan_raw(writer, len(payload))
    if rc != DDS.RETCODE_OK or loan is None:
        return False
    with loan.view() as mv:
        mv[:] = payload
    return loan.return_loan() == DDS.RETCODE_OK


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

    if LoanedPingTypeSupport.register(dp, "LoanedPing") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("LoanedPing", "LoanedPing", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: LoanedPing")

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    reader_ready = threading.Event()
    ever_matched = threading.Event()
    matched_lock = threading.Lock()
    matched_count = [0]

    zd_pub = runtime.as_zzdds_publisher(pub)
    if zd_pub is None:
        print("FAIL: as_zzdds_publisher() failed", file=sys.stderr)
        return 1

    class WriterListener(ext.DataWriterListenerEx):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with matched_lock:
                matched_count[0] = s.current_count
            if s.current_count > 0:
                ever_matched.set()
            print(f"on_publication_matched() current_count={s.current_count}")

        def on_reliable_reader_ready(self, reader_handle: int, is_ready: bool) -> None:
            if is_ready:
                reader_ready.set()
            print(f"on_reliable_reader_ready() is_ready={str(is_ready).lower()}")

    raw_writer = zd_pub.create_datawriter_ex(topic, dw_qos, WriterListener(), DDS.PUBLICATION_MATCHED_STATUS)
    if raw_writer is None:
        print("FAIL: create_datawriter_ex() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: LoanedPing")

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    for seq in range(SAMPLE_COUNT):
        if not publish_loaned(raw_writer, LoanedPing(seq_num=seq)):
            print(f"FAIL: publish_loaned() failed at sequence={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: published (loan) sequence={seq}")

    if not loan_and_cancel(raw_writer, LoanedPing(seq_num=CANCELLED_SEQ_NUM)):
        print("FAIL: loan_and_cancel() failed", file=sys.stderr)
        return 1
    print(f"Publisher: cancelling loan for sequence={CANCELLED_SEQ_NUM} (never published)")

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while True:
        with matched_lock:
            done = ever_matched.is_set() and matched_count[0] == 0
        if done:
            break
        if time.monotonic() > deadline:
            print(f"FAIL: subscriber did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    if pub.delete_datawriter(raw_writer) != DDS.RETCODE_OK:
        print("FAIL: delete_datawriter() did not return RETCODE_OK -- an outstanding loan leaked", file=sys.stderr)
        return 1

    print("Publisher: done.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
