#!/usr/bin/env python3
"""integration-tests/python/enable-defer -- configurer."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from config_event import ConfigEvent
from config_event_zzdds import ConfigEventDataWriter, ConfigEventTypeSupport

SAMPLE_COUNT = 5
PRE_ENABLE_DELAY_S = 4.0
READER_READY_TIMEOUT_S = 20.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02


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

    dp_qos = DDS.DomainParticipantQos()
    if dp.get_qos(dp_qos) != DDS.RETCODE_OK:
        print("FAIL: get_qos(participant) failed", file=sys.stderr)
        return 1
    dp_qos.entity_factory.autoenable_created_entities = False
    if dp.set_qos(dp_qos) != DDS.RETCODE_OK:
        print("FAIL: set_qos(participant, autoenable=false) failed", file=sys.stderr)
        return 1

    if ConfigEventTypeSupport.register(dp, "ConfigEvent") != DDS.RETCODE_OK:
        print("FAIL: register ConfigEventTypeSupport failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("ConfigTopic", "ConfigEvent", None, None, 0)
    if topic is None:
        print("FAIL: create_topic(ConfigTopic) failed", file=sys.stderr)
        return 1
    print("Create topic: ConfigTopic")

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    pub_qos = DDS.PublisherQos()
    if pub.get_qos(pub_qos) != DDS.RETCODE_OK:
        print("FAIL: get_qos(publisher) failed", file=sys.stderr)
        return 1
    pub_qos.entity_factory.autoenable_created_entities = False
    if pub.set_qos(pub_qos) != DDS.RETCODE_OK:
        print("FAIL: set_qos(publisher, autoenable=false) failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    dw = pub.create_datawriter(topic, dw_qos, None, 0)
    if dw is None:
        print("FAIL: create_datawriter() failed", file=sys.stderr)
        return 1
    print("Create writer for topic: ConfigTopic")

    reader_ready = threading.Event()
    ever_matched = threading.Event()
    matched_lock = threading.Lock()
    matched_count = [0]

    z_dw = runtime.as_zzdds_data_writer(dw)
    if z_dw is None:
        print("FAIL: as_zzdds_data_writer() failed", file=sys.stderr)
        return 1

    class WriterListener(ext.DataWriterListenerEx):
        def on_publication_matched(self, w: DDS.DataWriter | None, s: DDS.PublicationMatchedStatus) -> None:
            with matched_lock:
                matched_count[0] = s.current_count
            if s.current_count > 0:
                ever_matched.set()

        def on_reliable_reader_ready(self, reader_handle: int, is_ready: bool) -> None:
            if is_ready:
                reader_ready.set()

    if z_dw.set_listener_ex(WriterListener(), DDS.PUBLICATION_MATCHED_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener_ex() failed", file=sys.stderr)
        return 1

    writer = ConfigEventDataWriter(dw)

    probe_rc = writer.write(ConfigEvent(seq=-1), 0)
    if probe_rc != DDS.RETCODE_NOT_ENABLED:
        print(f"FAIL: write() on disabled writer returned {probe_rc}, expected RETCODE_NOT_ENABLED", file=sys.stderr)
        return 1
    print("Configurer: write on disabled writer correctly returned NOT_ENABLED.")

    time.sleep(PRE_ENABLE_DELAY_S)

    rc = dw.enable()
    if rc != DDS.RETCODE_PRECONDITION_NOT_MET:
        print(f"FAIL: writer.enable() before publisher.enable() returned {rc}, expected PRECONDITION_NOT_MET", file=sys.stderr)
        return 1
    print("Configurer: enabling writer before publisher correctly returned PRECONDITION_NOT_MET.")

    if pub.enable() != DDS.RETCODE_OK or dw.enable() != DDS.RETCODE_OK:
        print("FAIL: publisher/writer enable() failed", file=sys.stderr)
        return 1
    print("Configurer: enabled publisher then writer.")

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s of enabling", file=sys.stderr)
        return 1

    for seq in range(SAMPLE_COUNT):
        if writer.write(ConfigEvent(seq=seq), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at seq={seq} after enabling", file=sys.stderr)
            return 1
    print(f"Configurer: wrote {SAMPLE_COUNT} samples after enabling.")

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

    print("Configurer: done.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
