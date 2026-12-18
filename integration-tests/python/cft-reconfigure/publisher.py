#!/usr/bin/env python3
"""integration-tests/python/cft-reconfigure -- publisher."""
from __future__ import annotations

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext
from cft_event import CftEvent
from cft_event_zzdds import CftEventDataReader, CftEventDataWriter, CftEventTypeSupport

PHASE1_COUNT = 5
PHASE2_COUNT = 5
MATCH_TIMEOUT_S = 40.0
GO_TIMEOUT_S = 20.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


def parse_domain(argv: list[str]) -> int:
    for i in range(len(argv) - 1):
        if argv[i] in ("-d", "--domain"):
            return int(argv[i + 1])
    return 0


def writer_matched(dw: DDS.DataWriter) -> int:
    s = DDS.PublicationMatchedStatus()
    return s.current_count if dw.get_publication_matched_status(s) == DDS.RETCODE_OK else -1


def reader_matched(dr: DDS.DataReader) -> int:
    s = DDS.SubscriptionMatchedStatus()
    return s.current_count if dr.get_subscription_matched_status(s) == DDS.RETCODE_OK else -1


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

    pub = dp.create_publisher(None, None, 0)
    sub = dp.create_subscriber(None, None, 0)
    if pub is None or sub is None:
        print("FAIL: create_publisher()/create_subscriber() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    matched_count = [0]

    class PubListener(DDS.DataWriterListener):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            matched_count[0] = s.current_count

    dw = pub.create_datawriter(topic, dw_qos, PubListener(), DDS.PUBLICATION_MATCHED_STATUS)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: CftEvent")

    dr_qos = DDS.DataReaderQos()
    sub.get_default_datareader_qos(dr_qos)
    dr_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dr_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    go_dr = sub.create_datareader(go_topic, dr_qos, None, 0)
    if go_dr is None:
        print("FAIL: create_datareader(GoTopic) failed", file=sys.stderr)
        return 1

    writer = CftEventDataWriter(dw)
    go_reader = CftEventDataReader(go_dr)

    deadline = time.monotonic() + MATCH_TIMEOUT_S
    while writer_matched(dw) < 2:
        if time.monotonic() > deadline:
            print(f"  matched: writer listener={matched_count[0]} status={writer_matched(dw)} GoTopic_reader={reader_matched(go_dr)}", file=sys.stderr)
            print(f"FAIL: fewer than 2 readers matched within {int(MATCH_TIMEOUT_S)}s (got {writer_matched(dw)})", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    for seq in range(PHASE1_COUNT):
        if writer.write(CftEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write(phase1) failed at seq={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote phase1 seq={seq}")

    got_go = False
    deadline = time.monotonic() + GO_TIMEOUT_S
    while not got_go:
        if time.monotonic() > deadline:
            print(f"FAIL: go-ahead signal never arrived within {int(GO_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        sample = go_reader.take()
        if sample is not None and sample.valid_data:
            got_go = True
            break
        time.sleep(POLL_PERIOD_S)
    print("Publisher: received go-ahead signal.")

    for seq in range(PHASE1_COUNT, PHASE1_COUNT + PHASE2_COUNT):
        if writer.write(CftEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write(phase2) failed at seq={seq}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote phase2 seq={seq}")

    deadline = time.monotonic() + DRAIN_TIMEOUT_S
    while writer_matched(dw) != 0:
        if time.monotonic() > deadline:
            print(f"FAIL: subscriber did not disconnect within {int(DRAIN_TIMEOUT_S)}s", file=sys.stderr)
            return 1
        time.sleep(POLL_PERIOD_S)

    print("Publisher: done.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
