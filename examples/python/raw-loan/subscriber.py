#!/usr/bin/env python3
"""zzdds Python raw-loan subscriber (zero-copy ReaderLoan memoryview)."""
from __future__ import annotations

import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

import zidl_cdr
from zzdds import DDS, ext, runtime
from loaned_ping import LoanedPing
from loaned_ping_zzdds import LoanedPingTypeSupport

SAMPLE_COUNT = 5
RECEIVE_TIMEOUT_S = 30.0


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

    if LoanedPingTypeSupport.register(dp, "LoanedPing") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("LoanedPing", "LoanedPing", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: LoanedPing")

    sub = dp.create_subscriber(None, None, 0)
    if sub is None:
        print("FAIL: create_subscriber() failed", file=sys.stderr)
        return 1

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    expected_next = [0]
    failed = [False]
    all_received = threading.Event()

    class LoanListener(DDS.DataReaderListener):
        def on_data_available(self, reader: DDS.DataReader | None) -> None:
            if reader is None:
                return
            while True:
                rc, loan = runtime.take_raw_loan(
                    reader,
                    DDS.HANDLE_NIL,
                    None,
                    DDS.ANY_SAMPLE_STATE,
                    DDS.ANY_VIEW_STATE,
                    DDS.ANY_INSTANCE_STATE,
                    1,
                    False,
                    False,
                )
                if rc == DDS.RETCODE_NO_DATA:
                    break
                if rc != DDS.RETCODE_OK or loan is None:
                    print(f"FAIL: take_raw() returned {rc}", file=sys.stderr)
                    failed[0] = True
                    all_received.set()
                    return
                if loan.count == 0:
                    loan.return_loan()
                    break

                info = loan.info(0)
                if info.valid_data:
                    with loan.payload_view(0) as mv:
                        r = zidl_cdr.CdrReader.from_bytes(mv)
                        try:
                            value = LoanedPing.deserialize(r)
                        finally:
                            del r
                    if value.seq_num != expected_next[0]:
                        print(
                            f"FAIL: expected sequence={expected_next[0]} but got sequence={value.seq_num}",
                            file=sys.stderr,
                        )
                        loan.return_loan()
                        failed[0] = True
                        all_received.set()
                        return
                    print(f"Subscriber: received (loan) sequence={value.seq_num}")
                    expected_next[0] += 1

                if loan.return_loan() != DDS.RETCODE_OK:
                    print("FAIL: return_loan_raw() failed", file=sys.stderr)
                    failed[0] = True
                    all_received.set()
                    return

                if expected_next[0] == SAMPLE_COUNT:
                    all_received.set()
                    break

    dr = sub.create_datareader(topic, dr_qos, LoanListener(), DDS.DATA_AVAILABLE_STATUS)
    if dr is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: LoanedPing")

    print(f"Subscriber: waiting for {SAMPLE_COUNT} samples...")
    if not all_received.wait(timeout=RECEIVE_TIMEOUT_S) or failed[0]:
        if not failed[0]:
            print(
                f"FAIL: only received {expected_next[0]}/{SAMPLE_COUNT} samples within {int(RECEIVE_TIMEOUT_S)}s",
                file=sys.stderr,
            )
        return 1

    if sub.delete_datareader(dr) != DDS.RETCODE_OK:
        print("FAIL: delete_datareader() did not return RETCODE_OK -- an outstanding loan leaked", file=sys.stderr)
        return 1

    print(f"Subscriber: received all {SAMPLE_COUNT} samples in order.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
