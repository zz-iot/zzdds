"""Hand-written Python runtime surface backing zzdds typed wrappers and extensions."""
from __future__ import annotations

from collections.abc import Callable
from typing import Any

from . import _zzdds_py as _cmod
from ._zzdds_py import ReaderLoan, WriterLoan
from . import dcps as _dcps
from . import zzdds as _ext


def _box_pair(pair: Any) -> Any:
    if pair is None:
        return None
    box_fn = getattr(_cmod, "_zidl_box_entity", None)
    if box_fn is None:
        return pair[0]
    return box_fn(pair[0], pair[1])


def register_type_support(
    participant: _dcps.DDS.DomainParticipant,
    type_name: str,
    type_cls: type[Any],
) -> int:
    """Registers `type_cls`, a generated TypeSupport class, before any topic of
    the type exists. Readers decode each received sample through its
    `process_sample_from_cdr`; one that can't be constructed is discarded and
    counted in SAMPLE_LOST. A second registration of the type fails."""
    return int(_cmod._rt_register_type_support(participant, type_name, type_cls))


def register_type_metadata(
    participant: _dcps.DDS.DomainParticipant,
    type_name: str,
    type_information: bytes,
    type_objects: bytes,
) -> int:
    """Copy a type's XTypes TypeInformation and TypeObjects, as zidl generates
    them, into the participant, which announces and serves them."""
    return int(_cmod._rt_register_type_metadata(participant, type_name, type_information, type_objects))


def loan_raw(writer: _dcps.DDS.DataWriter, size: int) -> tuple[int, WriterLoan | None]:
    return _cmod._rt_loan_raw(writer, size)


def write_via_loan(
    writer: _dcps.DDS.DataWriter,
    payload: bytes | bytearray,
    key_hash: bytes | bytearray | None,
    handle: int = 0,
    kind: int = 0,
    sec: int = -1,
    nanosec: int = 0xFFFFFFFF,
) -> int:
    return int(_cmod._rt_write_via_loan(writer, payload, key_hash, handle, kind, sec, nanosec))


def write_raw(
    writer: _dcps.DDS.DataWriter,
    key_hash: bytes | bytearray | None,
    handle: int,
    payload: bytes | bytearray,
    kind: int = 0,
    sec: int = -1,
    nanosec: int = 0xFFFFFFFF,
) -> int:
    return int(_cmod._rt_write_raw(writer, key_hash, handle, payload, kind, sec, nanosec))


def register_instance_raw(
    writer: _dcps.DDS.DataWriter,
    key_hash: bytes | bytearray | None,
    key_cdr: bytes | bytearray | None = None,
) -> int:
    return int(_cmod._rt_register_instance_raw(writer, key_hash, key_cdr))


def get_key_value_writer(writer: _dcps.DDS.DataWriter, handle: int) -> tuple[int, bytes, bool]:
    return _cmod._rt_get_key_value_writer(writer, handle)


def lookup_instance_writer_raw(writer: _dcps.DDS.DataWriter, key_hash: bytes | bytearray | None) -> int:
    return int(_cmod._rt_lookup_instance_writer_raw(writer, key_hash))


def take_raw_loan(
    reader: _dcps.DDS.DataReader,
    handle: int = 0,
    condition: _dcps.DDS.ReadCondition | None = None,
    sample_states: int = 0xFFFF,
    view_states: int = 0xFFFF,
    instance_states: int = 0xFFFF,
    max_samples: int = 1,
    next_instance: bool = False,
    read_only: bool = False,
) -> tuple[int, ReaderLoan | None]:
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


def get_key_value_reader(reader: _dcps.DDS.DataReader, handle: int) -> tuple[int, bytes, bool]:
    return _cmod._rt_get_key_value_reader(reader, handle)


def lookup_instance_reader_raw(reader: _dcps.DDS.DataReader, key_hash: bytes | bytearray | None) -> int:
    return int(_cmod._rt_lookup_instance_reader_raw(reader, key_hash))


def cft_match_sample(cft: _dcps.DDS.ContentFilteredTopic, accessor: Callable[[str], Any]) -> bool:
    return bool(_cmod._rt_cft_match_sample(cft, accessor))


# Which of a type's getters answers a filter first: the generated one, or
# the type's registered TypeObjects. AUTO is the binding's choice: for types
# registered from Python, the TypeObjects.
FIELD_ACCESS_AUTO = 0
FIELD_ACCESS_GENERATED = 1
FIELD_ACCESS_DYNAMIC = 2


def set_type_field_access(participant: _dcps.DDS.DomainParticipant, type_name: str, access: int) -> int:
    """Sets the registered type's field access, one of FIELD_ACCESS_*, for
    readers created afterwards: RETCODE_OK, or PRECONDITION_NOT_MET once a
    topic of the type exists."""
    return int(_cmod._rt_set_type_field_access(participant, type_name, access))


class CdrFilter:
    """A ContentFilteredTopic's filter over serialized samples, through the
    field getter a reader of it created now would get. It counts as a reader
    of the ContentFilteredTopic until `close`, which comes before the
    participant's deletion."""

    def __init__(self, cft: _dcps.DDS.ContentFilteredTopic) -> None:
        self._f = _cmod._rt_cdr_filter_create(cft)
        if self._f is None:
            raise ValueError("not a live ContentFilteredTopic")

    def match(self, payload: bytes | bytearray | memoryview) -> bool:
        """Whether the reader would deliver the sample `payload`, with its
        encapsulation header."""
        if self._f is None:
            raise ValueError("CdrFilter is closed")
        return bool(_cmod._rt_cdr_filter_match(self._f, payload))

    def close(self) -> None:
        if self._f is not None:
            _cmod._rt_cdr_filter_delete(self._f)
            self._f = None

    def __enter__(self) -> "CdrFilter":
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()


def configure_from_file(path: str) -> int:
    return int(_cmod._rt_configure_from_file(path))


def as_zzdds_factory(
    factory: _dcps.DDS.DomainParticipantFactory,
) -> _ext.zzdds.DomainParticipantFactory | None:
    if isinstance(factory, _ext.zzdds.DomainParticipantFactory):
        return factory
    return _box_pair(_cmod._rt_as_zzdds_factory(factory))


def as_zzdds_participant(
    participant: _dcps.DDS.DomainParticipant,
) -> _ext.zzdds.DomainParticipant | None:
    if isinstance(participant, _ext.zzdds.DomainParticipant):
        return participant
    return _box_pair(_cmod._rt_as_zzdds_participant(participant))


def as_zzdds_topic(topic: _dcps.DDS.Topic) -> _ext.zzdds.Topic | None:
    if isinstance(topic, _ext.zzdds.Topic):
        return topic
    return _box_pair(_cmod._rt_as_zzdds_topic(topic))


def as_zzdds_publisher(publisher: _dcps.DDS.Publisher) -> _ext.zzdds.Publisher | None:
    if isinstance(publisher, _ext.zzdds.Publisher):
        return publisher
    return _box_pair(_cmod._rt_as_zzdds_publisher(publisher))


def as_zzdds_subscriber(subscriber: _dcps.DDS.Subscriber) -> _ext.zzdds.Subscriber | None:
    if isinstance(subscriber, _ext.zzdds.Subscriber):
        return subscriber
    return _box_pair(_cmod._rt_as_zzdds_subscriber(subscriber))


def as_zzdds_data_writer(writer: _dcps.DDS.DataWriter) -> _ext.zzdds.DataWriter | None:
    if isinstance(writer, _ext.zzdds.DataWriter):
        return writer
    return _box_pair(_cmod._rt_as_zzdds_data_writer(writer))


def as_zzdds_data_reader(reader: _dcps.DDS.DataReader) -> _ext.zzdds.DataReader | None:
    if isinstance(reader, _ext.zzdds.DataReader):
        return reader
    return _box_pair(_cmod._rt_as_zzdds_data_reader(reader))


def as_zzdds_content_filtered_topic(
    cft: _dcps.DDS.ContentFilteredTopic,
) -> _ext.zzdds.ContentFilteredTopic | None:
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
    "FIELD_ACCESS_AUTO",
    "FIELD_ACCESS_DYNAMIC",
    "FIELD_ACCESS_GENERATED",
    "CdrFilter",
    "ReaderLoan",
    "WriterLoan",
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
    "set_type_field_access",
    "take_raw_loan",
    "write_raw",
    "write_via_loan",
]
