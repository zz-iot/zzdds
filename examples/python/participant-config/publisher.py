#!/usr/bin/env python3
"""zzdds Python participant-config publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from config_ping import ConfigPing
from config_ping_zzdds import ConfigPingDataWriter, ConfigPingTypeSupport

SAMPLE_COUNT = 3
READER_READY_TIMEOUT_S = 10.0
DRAIN_TIMEOUT_S = 15.0
POLL_PERIOD_S = 0.02
CONFIG_PARTICIPANT_NAME = "participant-config-example"
CONFIG_FRAGMENT_SIZE = 9000


def parse_args(argv: list[str]) -> tuple[int, str | None]:
    domain_id = 0
    config_path: str | None = None
    i = 0
    while i < len(argv):
        if argv[i] in ("-d", "--domain") and i + 1 < len(argv):
            domain_id = int(argv[i + 1])
            i += 2
        elif argv[i] == "--config" and i + 1 < len(argv):
            config_path = argv[i + 1]
            i += 2
        else:
            i += 1
    return domain_id, config_path


def main() -> int:
    domain_id, config_path = parse_args(sys.argv[1:])

    if config_path is not None:
        cfg_rc = runtime.configure_from_file(config_path)
        if cfg_rc != DDS.RETCODE_OK:
            print(f"FAIL: failed to load config file '{config_path}' (rc={cfg_rc})", file=sys.stderr)
            return 1

    factory = ext.DomainParticipantFactory.create()
    if factory is None:
        print("FAIL: DomainParticipantFactory.create() failed", file=sys.stderr)
        return 1

    if config_path is None:
        cfg = ext.DomainParticipantConfig()
        cfg.participant.name = CONFIG_PARTICIPANT_NAME
        cfg.rtps.fragment_size = CONFIG_FRAGMENT_SIZE

        if factory.set_default_participant_config(cfg) != DDS.RETCODE_OK:
            print("FAIL: set_default_participant_config() failed", file=sys.stderr)
            return 1

        readback = ext.DomainParticipantConfig()
        if factory.get_default_participant_config(readback) != DDS.RETCODE_OK:
            print("FAIL: get_default_participant_config() failed", file=sys.stderr)
            return 1

        if readback.participant.name != CONFIG_PARTICIPANT_NAME:
            print(
                f"FAIL: participant.name round-trip mismatch: expected '{CONFIG_PARTICIPANT_NAME}', got '{readback.participant.name}'",
                file=sys.stderr,
            )
            return 1
        if readback.rtps.fragment_size != CONFIG_FRAGMENT_SIZE:
            print(
                f"FAIL: rtps.fragment_size round-trip mismatch: expected {CONFIG_FRAGMENT_SIZE}, got {readback.rtps.fragment_size}",
                file=sys.stderr,
            )
            return 1
        print(
            f"Config round-trip OK: participant.name='{readback.participant.name}' "
            f"rtps.fragment_size={readback.rtps.fragment_size}"
        )
        dp = factory.create_participant_ex(domain_id, None, None, 0, cfg)
    else:
        dp = factory.create_participant(domain_id, None, None, 0)

    if dp is None:
        print(f"FAIL: create_participant() failed on domain {domain_id}", file=sys.stderr)
        return 1

    if ConfigPingTypeSupport.register(dp, "ConfigPing") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("ConfigPing", "ConfigPing", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: ConfigPing")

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
    print("Create writer for topic: ConfigPing")

    writer = ConfigPingDataWriter(raw_writer)

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    for i in range(SAMPLE_COUNT):
        if writer.write(ConfigPing(count=i), 0) != DDS.RETCODE_OK:
            print(f"FAIL: write() failed at count={i}", file=sys.stderr)
            return 1
        print(f"Publisher: wrote count={i}")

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

    print("Publisher: done.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
