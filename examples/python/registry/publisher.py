#!/usr/bin/env python3
"""zzdds Python registry publisher."""
from __future__ import annotations

import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from registry_sample import SensorReading
from registry_sample_zzdds import SensorReadingDataWriter, SensorReadingTypeSupport

READER_READY_TIMEOUT_S = 10.0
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

    if SensorReadingTypeSupport.register(dp, "SensorReading") != DDS.RETCODE_OK:
        print("FAIL: register_type_support failed", file=sys.stderr)
        return 1

    topic = dp.create_topic("SensorReading", "SensorReading", None, None, 0)
    if topic is None:
        print("FAIL: create_topic() failed", file=sys.stderr)
        return 1
    print("Create topic: SensorReading")

    pub = dp.create_publisher(None, None, 0)
    if pub is None:
        print("FAIL: create_publisher() failed", file=sys.stderr)
        return 1

    dw_qos = DDS.DataWriterQos()
    pub.get_default_datawriter_qos(dw_qos)
    dw_qos.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    dw_qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    dw_qos.writer_data_lifecycle.autodispose_unregistered_instances = False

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
    print("Create writer for topic: SensorReading")

    writer = SensorReadingDataWriter(raw_writer)

    if not reader_ready.wait(timeout=READER_READY_TIMEOUT_S):
        print(f"FAIL: no reliable reader became ready within {int(READER_READY_TIMEOUT_S)}s", file=sys.stderr)
        return 1

    # Instance A (sensor_id=1): register -> write x2 -> dispose
    key_a = SensorReading(sensor_id=1)
    handle_a = writer.register_instance(key_a)
    print("Publisher: registered instance sensor_id=1")

    if writer.write(SensorReading(sensor_id=1, value=100), handle_a) != DDS.RETCODE_OK:
        print("FAIL: write() failed for sensor_id=1", file=sys.stderr)
        return 1
    print("Publisher: wrote sensor_id=1 value=100")

    if writer.write(SensorReading(sensor_id=1, value=101), handle_a) != DDS.RETCODE_OK:
        print("FAIL: write() failed for sensor_id=1", file=sys.stderr)
        return 1
    print("Publisher: wrote sensor_id=1 value=101")

    if writer.dispose(key_a, handle_a) != DDS.RETCODE_OK:
        print("FAIL: dispose() failed for sensor_id=1", file=sys.stderr)
        return 1
    print("Publisher: disposed sensor_id=1")

    # Instance B (sensor_id=2): register -> write_w_timestamp -> unregister
    key_b = SensorReading(sensor_id=2)
    handle_b = writer.register_instance(key_b)
    print("Publisher: registered instance sensor_id=2")

    now_ns = time.time_ns()
    ts_sec = now_ns // 1_000_000_000
    ts_nsec = now_ns % 1_000_000_000
    if writer.write_w_timestamp(SensorReading(sensor_id=2, value=200), handle_b, ts_sec, ts_nsec) != DDS.RETCODE_OK:
        print("FAIL: write_w_timestamp() failed for sensor_id=2", file=sys.stderr)
        return 1
    print("Publisher: wrote sensor_id=2 value=200")

    if writer.unregister(key_b, handle_b) != DDS.RETCODE_OK:
        print("FAIL: unregister() failed for sensor_id=2", file=sys.stderr)
        return 1
    print("Publisher: unregistered sensor_id=2")

    # Instance C (sensor_id=3): register -> write, left alive
    key_c = SensorReading(sensor_id=3)
    handle_c = writer.register_instance(key_c)
    print("Publisher: registered instance sensor_id=3")

    if writer.write(SensorReading(sensor_id=3, value=300), handle_c) != DDS.RETCODE_OK:
        print("FAIL: write() failed for sensor_id=3", file=sys.stderr)
        return 1
    print("Publisher: wrote sensor_id=3 value=300")

    key_holder = SensorReading()
    key_rc = writer.get_key_value(key_holder, handle_a)
    if key_rc != DDS.RETCODE_OK:
        print(f"FAIL: get_key_value() failed for sensor_id=1: rc={key_rc}", file=sys.stderr)
        return 1
    if key_holder.sensor_id != 1:
        print(f"FAIL: get_key_value() round-trip mismatch: expected sensor_id=1, got sensor_id={key_holder.sensor_id}", file=sys.stderr)
        return 1
    print("Publisher: get_key_value round-trip OK for sensor_id=1")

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
