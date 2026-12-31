"""Python binding: the built-in types of DDS-XTypes 1.3 §7.6.5 and Annex E.

Every participant has them registered; the wrappers in
zzdds.builtin_types_zzdds write and read them, with Annex E's writer
operations on top of the generated ones.
"""
from __future__ import annotations

import array
import os
import sys
import time

sys.path.insert(0, sys.argv[1])

from zzdds import DDS, ext  # noqa: E402
from zzdds.builtin_types import DDS as B  # noqa: E402
from zzdds.builtin_types_zzdds import (  # noqa: E402
    DDS_BytesDataReader,
    DDS_BytesDataWriter,
    DDS_KeyedBytesDataReader,
    DDS_KeyedBytesDataWriter,
    DDS_KeyedStringDataReader,
    DDS_KeyedStringDataWriter,
    DDS_StringDataReader,
    DDS_StringDataWriter,
)


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(f"FAIL: {msg}")


def take_within(reader, timeout: float = 10.0):
    """The next sample `reader` takes within `timeout` seconds."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        s = reader.take()
        if s is not None:
            return s
        time.sleep(0.02)
    raise AssertionError("FAIL: no sample within the timeout")


def await_match(raw_writer, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    status = DDS.PublicationMatchedStatus()
    while time.monotonic() < deadline:
        check(raw_writer.get_publication_matched_status(status) == DDS.RETCODE_OK, "get_publication_matched_status")
        if status.current_count > 0:
            return
        time.sleep(0.02)
    raise AssertionError("FAIL: writer never matched")


def main() -> int:
    print("Python built-in types:")
    domain_id = int(os.environ.get("ZZDDS_TEST_DOMAIN_BASE", "42")) + 3
    factory = ext.DomainParticipantFactory.create()
    check(factory is not None, "DomainParticipantFactory.create()")
    dp_w = factory.create_participant(domain_id, None, None, 0)
    dp_r = factory.create_participant(domain_id, None, None, 0)
    check(dp_w is not None and dp_r is not None, "created participants")
    pub = dp_w.create_publisher(None, None, 0)
    sub = dp_r.create_subscriber(None, None, 0)
    check(pub is not None and sub is not None, "created publisher and subscriber")

    wq = DDS.DataWriterQos()
    check(pub.get_default_datawriter_qos(wq) == DDS.RETCODE_OK, "default writer QoS")
    wq.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    wq.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    rq = DDS.DataReaderQos()
    check(sub.get_default_datareader_qos(rq) == DDS.RETCODE_OK, "default reader QoS")
    rq.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    rq.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS

    def pair(topic: str, type_name: str, writer_cls, reader_cls):
        tw = dp_w.create_topic(topic, type_name, None, None, 0)
        tr = dp_r.create_topic(topic, type_name, None, None, 0)
        check(tw is not None and tr is not None, f"created {type_name} topics without registering")
        raw_r = sub.create_datareader(tr, rq, None, 0)
        raw_w = pub.create_datawriter(tw, wq, None, 0)
        check(raw_r is not None and raw_w is not None, f"created {type_name} endpoints")
        await_match(raw_w)
        return writer_cls(raw_w), reader_cls(raw_r)

    # DDS::String: the generated write, as Annex E adds nothing for it.
    w, r = pair("PyBuiltinString", "DDS::String", DDS_StringDataWriter, DDS_StringDataReader)
    check(w.write(B.String(value="hello"), DDS.HANDLE_NIL) == DDS.RETCODE_OK, "String write")
    s = take_within(r)
    check(s.valid_data and s.data.value == "hello", f"String round trip {s.data!r}")
    check(not hasattr(w, "write_string_w_key"), "String writer has no keyed operations")
    print("  DDS::String: OK")

    # DDS::KeyedString and the keyed operations.
    w, r = pair("PyBuiltinKeyedString", "DDS::KeyedString", DDS_KeyedStringDataWriter, DDS_KeyedStringDataReader)
    h = w.register_instance_w_key("k1")
    check(h != DDS.HANDLE_NIL, "register_instance_w_key")
    check(w.register_instance_w_key_w_timestamp("k1", 5, 0) == h, "register_instance_w_key_w_timestamp")
    check(w.lookup_instance_w_key("k1") == h, "lookup_instance_w_key")
    check(w.lookup_instance_w_key("absent") == DDS.HANDLE_NIL, "lookup_instance_w_key of an unknown key")
    rc, key = w.get_key_value_w_key(h)
    check(rc == DDS.RETCODE_OK and key == "k1", f"get_key_value_w_key -> {rc}, {key!r}")
    check(w.write_string_w_key("k1", "v1", h) == DDS.RETCODE_OK, "write_string_w_key")
    s = take_within(r)
    check(s.valid_data and s.data.key == "k1" and s.data.value == "v1", f"write_string_w_key sample {s.data!r}")
    check(w.write_string_w_key_w_timestamp("k1", "v2", DDS.HANDLE_NIL, 7, 9) == DDS.RETCODE_OK,
          "write_string_w_key_w_timestamp")
    s = take_within(r)
    ts = s.info.source_timestamp
    check(s.data.value == "v2" and ts.sec == 7 and ts.nanosec == 9, f"timestamped sample {s.data!r} at {ts!r}")
    check(w.dispose_w_key("k1") == DDS.RETCODE_OK, "dispose_w_key")
    s = take_within(r)
    check(not s.valid_data and s.instance_state == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE, "dispose_w_key disposes")
    check(w.write_string_w_key("k2", "v", DDS.HANDLE_NIL) == DDS.RETCODE_OK, "write k2")
    take_within(r)
    check(w.dispose_w_key_w_timestamp("k2", 8, 0) == DDS.RETCODE_OK, "dispose_w_key_w_timestamp")
    s = take_within(r)
    check(not s.valid_data and s.info.source_timestamp.sec == 8, "dispose_w_key_w_timestamp disposes at its time")
    check(w.write_string_w_key("k3", "v", DDS.HANDLE_NIL) == DDS.RETCODE_OK, "write k3")
    take_within(r)
    check(w.unregister_instance_w_key("k3") == DDS.RETCODE_OK, "unregister_instance_w_key")
    s = take_within(r)
    check(not s.valid_data, "unregister_instance_w_key ends the instance")
    check(w.write_string_w_key("k4", "v", DDS.HANDLE_NIL) == DDS.RETCODE_OK, "write k4")
    take_within(r)
    check(w.unregister_instance_w_key_w_timestamp("k4", 9, 0) == DDS.RETCODE_OK,
          "unregister_instance_w_key_w_timestamp")
    s = take_within(r)
    check(not s.valid_data and s.info.source_timestamp.sec == 9, "unregister at its time")
    print("  DDS::KeyedString: OK")

    # DDS::Bytes: write_w_bytes takes a window of the buffer.
    w, r = pair("PyBuiltinBytes", "DDS::Bytes", DDS_BytesDataWriter, DDS_BytesDataReader)
    data = bytes(range(10))
    check(w.write_w_bytes(data, 2, 3) == DDS.RETCODE_OK, "write_w_bytes")
    s = take_within(r)
    check(s.valid_data and bytes(s.data.value) == b"\x02\x03\x04", f"write_w_bytes window {s.data!r}")
    check(w.write_w_bytes_w_timestamp(bytearray(data), 8, 2, DDS.HANDLE_NIL, 11, 0) == DDS.RETCODE_OK,
          "write_w_bytes_w_timestamp")
    s = take_within(r)
    check(bytes(s.data.value) == b"\x08\x09" and s.info.source_timestamp.sec == 11, "timestamped window")
    check(w.write_w_bytes(data, 0, 0) == DDS.RETCODE_OK, "empty window")
    check(len(take_within(r).data.value) == 0, "empty window round trip")
    for offset, length in ((-1, 1), (0, -1), (9, 2), (11, 0)):
        check(w.write_w_bytes(data, offset, length) == DDS.RETCODE_BAD_PARAMETER,
              f"write_w_bytes({offset}, {length}) is BAD_PARAMETER")
    print("  DDS::Bytes: OK")

    # DDS::KeyedBytes.
    w, r = pair("PyBuiltinKeyedBytes", "DDS::KeyedBytes", DDS_KeyedBytesDataWriter, DDS_KeyedBytesDataReader)
    check(w.write_bytes_w_key("b1", memoryview(data), 4, 4, DDS.HANDLE_NIL) == DDS.RETCODE_OK, "write_bytes_w_key")
    s = take_within(r)
    check(s.data.key == "b1" and bytes(s.data.value) == b"\x04\x05\x06\x07", f"write_bytes_w_key {s.data!r}")
    check(w.write_bytes_w_key_w_timestamp("b1", data, 0, 1, DDS.HANDLE_NIL, 12, 0) == DDS.RETCODE_OK,
          "write_bytes_w_key_w_timestamp")
    s = take_within(r)
    check(bytes(s.data.value) == b"\x00" and s.info.source_timestamp.sec == 12, "timestamped keyed window")
    # Offsets and lengths count bytes, even in a buffer of wider items.
    words = array.array("H", [0x0201, 0x0403])
    check(w.write_bytes_w_key("b1", memoryview(words), 1, 2, DDS.HANDLE_NIL) == DDS.RETCODE_OK, "write_bytes_w_key of a wide buffer")
    s = take_within(r)
    check(bytes(s.data.value) == bytes(memoryview(words).cast("B"))[1:3], f"wide buffer window {s.data!r}")
    check(w.write_bytes_w_key("b1", memoryview(words), 3, 1, DDS.HANDLE_NIL) == DDS.RETCODE_OK, "byte offset past the item count")
    take_within(r)
    check(w.write_bytes_w_key("b1", memoryview(words), 4, 1, DDS.HANDLE_NIL) == DDS.RETCODE_BAD_PARAMETER,
          "past the buffer's bytes is BAD_PARAMETER")
    check(w.write_bytes_w_key("b1", memoryview(b"0123456789")[::2], 1, 2, DDS.HANDLE_NIL) == DDS.RETCODE_OK,
          "write_bytes_w_key of a strided view")
    check(bytes(take_within(r).data.value) == b"24", "strided view window")
    check(w.write_bytes_w_key("b1", data, 5, 6, DDS.HANDLE_NIL) == DDS.RETCODE_BAD_PARAMETER,
          "write_bytes_w_key past the end is BAD_PARAMETER")
    check(w.lookup_instance_w_key("b1") != DDS.HANDLE_NIL, "KeyedBytes lookup_instance_w_key")
    print("  DDS::KeyedBytes: OK")

    check(dp_r.delete_contained_entities() == DDS.RETCODE_OK, "dp_r.delete_contained_entities")
    check(dp_w.delete_contained_entities() == DDS.RETCODE_OK, "dp_w.delete_contained_entities")
    check(factory.delete_participant(dp_r) == DDS.RETCODE_OK, "delete_participant(dp_r)")
    check(factory.delete_participant(dp_w) == DDS.RETCODE_OK, "delete_participant(dp_w)")
    print("Python built-in types: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
