"""Hand-written Python runtime surface backing zzdds typed wrappers and extensions."""
from __future__ import annotations

from typing import Any, Callable

from . import _zzdds_py as _cmod
from . import dcps as _dcps
from . import zzdds as _ext


def _box_pair(pair: Any) -> Any:
    if pair is None:
        return None
    box_fn = getattr(_cmod, "_zidl_box_entity", None)
    if box_fn is None:
        return pair[0]
    return box_fn(pair[0], pair[1])


def register_type_support(participant: Any, type_name: str, type_cls: type) -> int:
    return int(_cmod._rt_register_type_support(participant, type_name, type_cls))


def register_type_support_checked(participant: Any, type_name: str, type_cls: type) -> int:
    return int(_cmod._rt_register_type_support_checked(participant, type_name, type_cls))


def loan_raw(writer: Any, size: int) -> tuple[int, Any]:
    return _cmod._rt_loan_raw(writer, size)


def write_via_loan(
    writer: Any,
    payload: bytes | bytearray,
    key_hash: bytes | bytearray,
    handle: int = 0,
    kind: int = 0,
    sec: int = -1,
    nanosec: int = 0xFFFFFFFF,
) -> int:
    return int(_cmod._rt_write_via_loan(writer, payload, key_hash, handle, kind, sec, nanosec))


def write_raw(
    writer: Any,
    key_hash: bytes | bytearray,
    handle: int,
    payload: bytes | bytearray,
    kind: int = 0,
    sec: int = -1,
    nanosec: int = 0xFFFFFFFF,
) -> int:
    return int(_cmod._rt_write_raw(writer, key_hash, handle, payload, kind, sec, nanosec))


def register_instance_raw(
    writer: Any,
    key_hash: bytes | bytearray,
    key_cdr: bytes | bytearray | None = None,
) -> int:
    return int(_cmod._rt_register_instance_raw(writer, key_hash, key_cdr))


def get_key_value_writer(writer: Any, handle: int) -> tuple[int, bytes, bool]:
    return _cmod._rt_get_key_value_writer(writer, handle)


def lookup_instance_writer_raw(writer: Any, key_hash: bytes | bytearray) -> int:
    return int(_cmod._rt_lookup_instance_writer_raw(writer, key_hash))


def take_raw_loan(
    reader: Any,
    handle: int = 0,
    condition: Any = None,
    sample_states: int = 0xFFFF,
    view_states: int = 0xFFFF,
    instance_states: int = 0xFFFF,
    max_samples: int = 1,
    next_instance: bool = False,
    read_only: bool = False,
) -> tuple[int, Any]:
    return _cmod._rt_take_raw_loan(
        reader,
        handle,
        condition,
        sample_states,
        view_states,
        instance_states,
        max_samples,
        next_instance,
        read_only,
    )


def get_key_value_reader(reader: Any, handle: int) -> tuple[int, bytes, bool]:
    return _cmod._rt_get_key_value_reader(reader, handle)


def lookup_instance_reader_raw(reader: Any, key_hash: bytes | bytearray) -> int:
    return int(_cmod._rt_lookup_instance_reader_raw(reader, key_hash))


def cft_match_sample(cft: Any, accessor: Callable[[str], Any]) -> bool:
    return bool(_cmod._rt_cft_match_sample(cft, accessor))


def configure_from_file(path: str) -> int:
    return int(_cmod._rt_configure_from_file(path))


def as_zzdds_factory(factory: Any) -> Any:
    if isinstance(factory, _ext.zzdds.DomainParticipantFactory):
        return factory
    return _box_pair(_cmod._rt_as_zzdds_factory(factory))


def as_zzdds_participant(participant: Any) -> Any:
    if isinstance(participant, _ext.zzdds.DomainParticipant):
        return participant
    return _box_pair(_cmod._rt_as_zzdds_participant(participant))


def as_zzdds_topic(topic: Any) -> Any:
    if isinstance(topic, _ext.zzdds.Topic):
        return topic
    return _box_pair(_cmod._rt_as_zzdds_topic(topic))


def as_zzdds_publisher(publisher: Any) -> Any:
    if isinstance(publisher, _ext.zzdds.Publisher):
        return publisher
    return _box_pair(_cmod._rt_as_zzdds_publisher(publisher))


def as_zzdds_subscriber(subscriber: Any) -> Any:
    if isinstance(subscriber, _ext.zzdds.Subscriber):
        return subscriber
    return _box_pair(_cmod._rt_as_zzdds_subscriber(subscriber))


def as_zzdds_data_writer(writer: Any) -> Any:
    if isinstance(writer, _ext.zzdds.DataWriter):
        return writer
    return _box_pair(_cmod._rt_as_zzdds_data_writer(writer))


def as_zzdds_data_reader(reader: Any) -> Any:
    if isinstance(reader, _ext.zzdds.DataReader):
        return reader
    return _box_pair(_cmod._rt_as_zzdds_data_reader(reader))


def as_zzdds_content_filtered_topic(cft: Any) -> Any:
    if isinstance(cft, _ext.zzdds.ContentFilteredTopic):
        return cft
    return _box_pair(_cmod._rt_as_zzdds_cft(cft))


def _install_waitset_leased_overrides() -> None:
    ws_cls = _dcps.DDS.WaitSet

    def _attach_condition(self: Any, cond: Any) -> int:
        return int(_cmod._rt_waitset_attach_condition(self, cond))

    def _wait(self: Any, active_conditions: list[Any], timeout: Any) -> int:
        rc, items = _cmod._rt_waitset_wait(self, int(timeout.sec), int(timeout.nanosec))
        if rc == 0 and active_conditions is not None:
            active_conditions[:] = items
        return int(rc)

    def _get_conditions(self: Any, attached_conditions: list[Any]) -> int:
        rc, items = _cmod._rt_waitset_get_conditions(self)
        if rc == 0 and attached_conditions is not None:
            attached_conditions[:] = items
        return int(rc)

    ws_cls.attach_condition = _attach_condition  # type: ignore[method-assign]
    ws_cls.wait = _wait  # type: ignore[method-assign]
    ws_cls.get_conditions = _get_conditions  # type: ignore[method-assign]


_install_waitset_leased_overrides()

__all__ = [
    "as_zzdds_content_filtered_topic",
    "as_zzdds_data_reader",
    "as_zzdds_data_writer",
    "as_zzdds_factory",
    "as_zzdds_participant",
    "as_zzdds_publisher",
    "as_zzdds_subscriber",
    "as_zzdds_topic",
    "cft_match_sample",
    "configure_from_file",
    "get_key_value_reader",
    "get_key_value_writer",
    "loan_raw",
    "lookup_instance_reader_raw",
    "lookup_instance_writer_raw",
    "register_instance_raw",
    "register_type_support",
    "register_type_support_checked",
    "take_raw_loan",
    "write_raw",
    "write_via_loan",
]
