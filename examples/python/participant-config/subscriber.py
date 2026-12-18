#!/usr/bin/env python3
"""zzdds Python participant-config subscriber."""
from __future__ import annotations

import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from config_ping_zzdds import ConfigPingDataReader, ConfigPingTypeSupport

EXPECTED_SAMPLES = 3
RECEIVE_TIMEOUT_S = 30.0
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

    raw_reader = sub.create_datareader(topic, dr_qos, None, 0)
    if raw_reader is None:
        print("FAIL: create_datareader() failed", file=sys.stderr)
        return 1
    print("Create reader for topic: ConfigPing")

    reader = ConfigPingDataReader(raw_reader)

    class ReaderListener(DDS.DataReaderListener):
        def on_data_available(self, r: DDS.DataReader | None) -> None:
            while True:
                sample = reader.take()
                if sample is None:
                    break
                if not sample.valid_data:
                    continue
                count = sample.data.count
                if count != expected_next[0]:
                    print(f"FAIL: expected count={expected_next[0]} but got count={count}", file=sys.stderr)
                    failed[0] = True
                    all_received.set()
                    return
                print(f"Subscriber: received count={count}")
                expected_next[0] += 1
                if expected_next[0] == EXPECTED_SAMPLES:
                    all_received.set()

    if raw_reader.set_listener(ReaderListener(), DDS.DATA_AVAILABLE_STATUS) != DDS.RETCODE_OK:
        print("FAIL: set_listener() failed", file=sys.stderr)
        return 1

    print(f"Subscriber: waiting for {EXPECTED_SAMPLES} samples...")
    if not all_received.wait(timeout=RECEIVE_TIMEOUT_S) or failed[0]:
        if not failed[0]:
            print(
                f"FAIL: only received {expected_next[0]}/{EXPECTED_SAMPLES} samples within {int(RECEIVE_TIMEOUT_S)}s",
                file=sys.stderr,
            )
        return 1

    sub.delete_datareader(raw_reader)
    print(f"Subscriber: received all {EXPECTED_SAMPLES} samples in order.")
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return 0


if __name__ == "__main__":
    sys.exit(main())
