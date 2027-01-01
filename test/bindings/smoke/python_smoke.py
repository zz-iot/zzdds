"""End-to-end Python binding smoke test for zzdds.

Exercises two real DomainParticipants, real UDP SPDP/SEDP discovery, typed
TypeSupport/DataWriter/DataReader wrappers, background-thread DataReaderListenerEx
upcalls, WaitSet leased conditions, register_instance/lookup_instance/get_key_value
(including key projection and >4 KiB keys), ContentFilteredTopic automatic filtering,
zero-copy WriterLoan memoryview publishing, throwing child listener reporting,
and clean entity teardown + handle retirement.
"""
from __future__ import annotations

import os
import struct
import sys
import threading
import time
from unittest.mock import patch

import zidl_cdr
import zzdds
from zzdds import DDS, ext, runtime

from binding_smoke import (
    BindingSmokeBigKey,
    BindingSmokeBlob,
    BindingSmokeMutable,
    BindingSmokeInner,
    BindingSmokeMutableKeyless,
    BindingSmokeNested,
    BindingSmokeStatus,
)
from binding_smoke_zzdds import (
    BindingSmokeBigKeyDataReader,
    BindingSmokeBigKeyDataWriter,
    BindingSmokeBigKeyTypeSupport,
    BindingSmokeBlobDataReader,
    BindingSmokeBlobDataWriter,
    BindingSmokeBlobTypeSupport,
    BindingSmokeMutableDataReader,
    BindingSmokeMutableDataWriter,
    BindingSmokeMutableKeylessDataReader,
    BindingSmokeMutableKeylessDataWriter,
    BindingSmokeMutableKeylessTypeSupport,
    BindingSmokeMutableTypeSupport,
    BindingSmokeNestedDataReader,
    BindingSmokeNestedDataWriter,
    BindingSmokeNestedTypeSupport,
    BindingSmokeStatusDataReader,
    BindingSmokeStatusDataWriter,
    BindingSmokeStatusTypeSupport,
)


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(f"FAIL: {msg}")


def take_within(reader, timeout: float = 10.0):
    """The next valid sample `reader` takes within `timeout` seconds."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        s = reader.take()
        if s is not None and s.valid_data:
            return s.data
        if s is None:
            time.sleep(0.02)
    raise AssertionError("FAIL: no sample within the timeout")


def mutable_topics(dp_w, dp_r, pub, sub, wq, rq) -> None:
    """Mutable topics through the wrappers: XCDR1 encodes them as PL_CDR, XCDR2
    as PL_CDR2 (XTypes 1.3 §7.4.1.2, §7.4.3.5.3), in samples, key-only samples
    and the key a writer's instance keeps."""
    empty = {1: b"\x00\x03\x00\x00\x02\x7f\x00\x00", 2: b"\x00\x0b\x00\x00\x00\x00\x00\x00"}
    for name, type_name, writer_cls, reader_cls in (
        ("PySmokeMutable", "BindingSmokeMutable", BindingSmokeMutableDataWriter, BindingSmokeMutableDataReader),
        ("PySmokeMutableKeyless", "BindingSmokeMutableKeyless",
         BindingSmokeMutableKeylessDataWriter, BindingSmokeMutableKeylessDataReader),
    ):
        topic_w = dp_w.create_topic(name, type_name, None, None, 0)
        topic_r = dp_r.create_topic(name, type_name, None, None, 0)
        check(topic_w is not None and topic_r is not None, f"created {name} topics")
        raw_r = sub.create_datareader(topic_r, rq, None, 0)
        check(raw_r is not None, f"created {name} reader")
        reader = reader_cls(raw_r)
        for version, encap in ((1, b"\x00\x03"), (2, b"\x00\x0b")):
            # A writer whose DATA_REPRESENTATION is this version alone: the
            # wrapper writes what it offers.
            offer = DDS.XCDR2_DATA_REPRESENTATION if version == 2 else DDS.XCDR_DATA_REPRESENTATION
            wq.data_representation.value = [offer]
            raw_w = pub.create_datawriter(topic_w, wq, None, 0)
            wq.data_representation.value = []
            check(raw_w is not None and raw_w.get_data_representation() == offer, f"created {name} XCDR{version} writer")
            writer = writer_cls(raw_w)
            check(writer.xcdr_version == version, f"{name} wrapper writes XCDR{version}")
            if writer_cls is BindingSmokeMutableDataWriter:
                sample = BindingSmokeMutable(id=10 + version, label=f"mutable-x{version}")
                payload = writer._to_payload(sample, False)
                check(payload[:2] == encap, f"XCDR{version} mutable sample encapsulation {payload[:4]!r}")
                key = writer._to_payload(sample, True)
                check(key[:2] == encap, f"XCDR{version} mutable key encapsulation {key[:4]!r}")
                if version == 1:
                    check(payload[-4:] == key[-4:] == b"\x02\x7f\x00\x00", "XCDR1 mutable lists end with PID_LIST_END")
                check(writer.write(sample, DDS.HANDLE_NIL) == DDS.RETCODE_OK, f"XCDR{version} mutable write")
                got = take_within(reader)
                check(got.id == sample.id and got.label == sample.label, f"XCDR{version} mutable round trip: {got!r}")
                h = writer.lookup_instance(sample)
                holder = BindingSmokeMutable(id=0, label="kept")
                check(writer.get_key_value(holder, h) == DDS.RETCODE_OK, f"XCDR{version} mutable get_key_value")
                check(holder.id == sample.id and holder.label == "kept", f"mutable key value {holder!r}")
            else:
                sample = BindingSmokeMutableKeyless(count=version)
                check(writer._to_payload(sample, False)[:2] == encap, f"XCDR{version} keyless encapsulation")
                check(writer._to_payload(sample, True) == empty[version], f"XCDR{version} keyless empty key")
                check(writer.write(sample, DDS.HANDLE_NIL) == DDS.RETCODE_OK, f"XCDR{version} keyless write")
                check(take_within(reader).count == version, f"XCDR{version} keyless round trip")


def nested_filter(dp_w, dp_r, pub, sub, wq, rq) -> None:
    """A ContentFilteredTopic on a nested member: generated getters don't reach
    it, so the reader's participant reads it through the type's TypeObjects."""
    topic_w = dp_w.create_topic("PySmokeNested", "BindingSmokeNested", None, None, 0)
    topic_r = dp_r.create_topic("PySmokeNested", "BindingSmokeNested", None, None, 0)
    check(topic_w is not None and topic_r is not None, "created nested topics")
    cft = dp_r.create_contentfilteredtopic("PySmokeNestedCft", topic_r, "inner.x = 7", [])
    check(cft is not None, "created nested-member ContentFilteredTopic")
    raw_r = sub.create_datareader(cft, rq, None, 0)
    check(raw_r is not None, "created nested-member CFT reader")
    reader = BindingSmokeNestedDataReader(raw_r)
    raw_w = pub.create_datawriter(topic_w, wq, None, 0)
    check(raw_w is not None, "created nested writer")
    writer = BindingSmokeNestedDataWriter(raw_w)
    check(writer.write(BindingSmokeNested(id=1, inner=BindingSmokeInner(x=8, tag="out")), DDS.HANDLE_NIL) == DDS.RETCODE_OK,
          "write inner.x = 8")
    check(writer.write(BindingSmokeNested(id=2, inner=BindingSmokeInner(x=7, tag="in")), DDS.HANDLE_NIL) == DDS.RETCODE_OK,
          "write inner.x = 7")
    got = take_within(reader)
    check(got.id == 2 and got.inner.x == 7 and got.inner.tag == "in", f"nested filter passed {got!r}")
    check(reader.take() is None, "nested filter passed nothing else")


def main() -> int:
    print("Python zzdds binding smoke test:")
    domain_id = int(os.environ.get("ZZDDS_TEST_DOMAIN_BASE", "42"))

    factory = ext.DomainParticipantFactory.create()
    check(factory is not None, "DomainParticipantFactory.create() returned non-null")
    assert factory is not None

    dp_w = factory.create_participant(domain_id, None, None, 0)
    dp_r = factory.create_participant(domain_id, None, None, 0)
    check(dp_w is not None and dp_r is not None, "created writer and reader participants")
    assert dp_w is not None and dp_r is not None

    # ── 0. Discovery status listener: told DISABLED without the broker ────────
    zdp = runtime.as_zzdds_participant(dp_w)
    check(zdp is not None, "as_zzdds_participant returned extension view")
    assert zdp is not None
    status_ev = threading.Event()
    seen_status: list[tuple[object, int, int]] = []

    class DiscoveryListener(ext.DiscoveryStatusListener):
        def on_discovery_status(self, participant: DDS.DomainParticipant, status: ext.DiscoveryStatus) -> None:
            seen_status.append((participant, status.phase, status.revision))
            status_ev.set()

    discovery_listener = DiscoveryListener()
    check(zdp.set_discovery_listener(discovery_listener) == DDS.RETCODE_OK, "set_discovery_listener OK")
    check(status_ev.wait(timeout=10.0), "discovery status listener called within 10s")
    check(seen_status[0][0] is not None and seen_status[0][0].get_domain_id() == domain_id,
          "discovery status listener got its participant")
    check(seen_status[0][1] == ext.DiscoveryPhase.DISCOVERY_DISABLED and seen_status[0][2] == 0,
          f"discovery status listener told DISABLED: {seen_status[0]!r}")
    check(zdp.get_discovery_listener() is discovery_listener, "get_discovery_listener returns the listener")
    check(zdp.set_discovery_listener(None) == DDS.RETCODE_OK, "set_discovery_listener(None) OK")
    check(zdp.get_discovery_listener() is None, "get_discovery_listener after removal is None")
    print("  DomainParticipant.set_discovery_listener: OK")

    for dp in (dp_w, dp_r):
        check(BindingSmokeStatusTypeSupport.register(dp) == DDS.RETCODE_OK, "register BindingSmokeStatus")
        check(BindingSmokeBlobTypeSupport.register(dp) == DDS.RETCODE_OK, "register BindingSmokeBlob")
        check(BindingSmokeBigKeyTypeSupport.register(dp) == DDS.RETCODE_OK, "register BindingSmokeBigKey")
        check(BindingSmokeMutableTypeSupport.register(dp) == DDS.RETCODE_OK, "register BindingSmokeMutable")
        check(BindingSmokeMutableKeylessTypeSupport.register(dp) == DDS.RETCODE_OK,
              "register BindingSmokeMutableKeyless")
        check(BindingSmokeNestedTypeSupport.register(dp) == DDS.RETCODE_OK, "register BindingSmokeNested")

    pub = dp_w.create_publisher(None, None, 0)
    sub = dp_r.create_subscriber(None, None, 0)
    check(pub is not None and sub is not None, "created publisher and subscriber")
    assert pub is not None and sub is not None

    # ── 1. Real discovery + listener upcall + typed write/take ────────────────
    topic_w = dp_w.create_topic("PySmokeStatus", "BindingSmokeStatus", None, None, 0)
    topic_r = dp_r.create_topic("PySmokeStatus", "BindingSmokeStatus", None, None, 0)
    check(topic_w is not None and topic_r is not None, "created status topics")
    assert topic_w is not None and topic_r is not None

    wq = DDS.DataWriterQos()
    check(pub.get_default_datawriter_qos(wq) == DDS.RETCODE_OK, "get_default_datawriter_qos")
    wq.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    wq.durability.kind = DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS

    rq = DDS.DataReaderQos()
    check(sub.get_default_datareader_qos(rq) == DDS.RETCODE_OK, "get_default_datareader_qos")
    rq.reliability.kind = DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS
    rq.durability.kind = DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS

    raw_writer = pub.create_datawriter(topic_w, wq, None, 0)
    check(raw_writer is not None, "created raw DataWriter")
    assert raw_writer is not None
    writer = BindingSmokeStatusDataWriter(raw_writer)

    ready_ev = threading.Event()
    data_ev = threading.Event()
    received: list[BindingSmokeStatus] = []
    cb_threads: list[int] = []

    class StatusListener(ext.DataReaderListenerEx):
        def on_reliable_writer_ready(self, writer_handle: int, is_ready: bool) -> None:
            if is_ready:
                ready_ev.set()

        def on_data_available(self, reader_arg: DDS.DataReader | None) -> None:
            cb_threads.append(threading.get_ident())
            assert reader_arg is not None
            tr = BindingSmokeStatusDataReader(reader_arg)
            while True:
                s = tr.take()
                if s is None:
                    break
                if s.valid_data:
                    received.append(s.data)
                    data_ev.set()

    zd_sub = runtime.as_zzdds_subscriber(sub)
    check(zd_sub is not None, "as_zzdds_subscriber returned extension view")
    raw_reader = zd_sub.create_datareader_ex(topic_r, rq, StatusListener(), 0xFFFFFFFF)
    check(raw_reader is not None, "create_datareader_ex returned DataReader")
    assert raw_reader is not None

    check(ready_ev.wait(timeout=15.0), "reader became reliable-ready within 15s")

    # Write sample via typed DataWriter (uses write_via_loan under the hood)
    sample = BindingSmokeStatus(id=7, count=42, label="hello-python")
    ih = writer.register_instance(sample)
    check(ih != DDS.HANDLE_NIL, "register_instance returned non-nil handle")
    check(writer.lookup_instance(sample) == ih, "writer.lookup_instance matches handle")
    check(writer.write(sample, ih) == DDS.RETCODE_OK, "writer.write returned OK")

    check(data_ev.wait(timeout=10.0), "on_data_available fired within 10s")
    check(len(received) == 1, f"expected 1 sample, got {len(received)}")
    check(received[0].id == 7 and received[0].count == 42 and received[0].label == "hello-python",
          f"unexpected sample payload: {received[0]!r}")
    check(cb_threads[0] != threading.get_ident(), "listener fired on background zzdds thread")

    # Verify writer get_key_value leaves non-key fields untouched
    kh = BindingSmokeStatus(id=0, count=999, label="keep")
    check(writer.get_key_value(kh, ih) == DDS.RETCODE_OK, "writer.get_key_value OK")
    check(kh.id == 7 and kh.count == 999 and kh.label == "keep", f"get_key_value mismatch: {kh!r}")

    # ── 2. WaitSet + GuardCondition leased keepalive ──────────────────────────
    with DDS.WaitSet.create() as ws, DDS.GuardCondition.create() as guard:
        check(ws is not None and guard is not None, "created WaitSet and GuardCondition")
        assert ws is not None and guard is not None
        check(ws.attach_condition(guard) == DDS.RETCODE_OK, "attach_condition OK")
        attached: list[object] = []
        check(ws.get_conditions(attached) == DDS.RETCODE_OK, "get_conditions OK")
        check(len(attached) == 1 and attached[0] is guard, "get_conditions returned exact guard object")

        def trigger_soon() -> None:
            time.sleep(0.05)
            guard.set_trigger_value(True)

        th = threading.Thread(target=trigger_soon)
        th.start()
        active: list[object] = []
        rc = ws.wait(active, DDS.Duration_t(sec=5, nanosec=0))
        th.join()
        check(rc == DDS.RETCODE_OK, f"WaitSet.wait returned {rc}")
        check(len(active) == 1 and active[0] is guard, "WaitSet.wait returned exact guard object")
        check(ws.detach_condition(guard) == DDS.RETCODE_OK, "detach_condition OK")

    # ── 3. Zero-copy WriterLoan memoryview write ──────────────────────────────
    data_ev.clear()
    sample2 = BindingSmokeStatus(id=8, count=100, label="zero-copy-loan")
    w_cdr = zidl_cdr.CdrWriter(version=zidl_cdr.XcdrVersion.XCDR1, order=zidl_cdr.ByteOrder.LITTLE)
    w_cdr.write_encap_header(BindingSmokeStatus.EXTENSIBILITY)
    sample2.serialize(w_cdr)
    encoded = w_cdr.to_bytes()
    support = BindingSmokeStatusTypeSupport
    check(support.DATA_TYPE is BindingSmokeStatus, "companion uses the original sample class")
    check(support.get_field_from_cdr(encoded, "label") == sample2.label, "companion string filter")
    check(support.get_field_from_cdr(encoded, "count") == sample2.count, "companion numeric filter")
    check(support.get_field_from_cdr(encoded, "unknown") is None, "unknown filter field")
    with patch.object(BindingSmokeStatus, "deserialize_selected",
                      wraps=BindingSmokeStatus.deserialize_selected) as selected:
        check(support.get_fields_from_cdr(encoded, ("label", "unknown", "id", "count")) ==
              (sample2.label, None, sample2.id, sample2.count), "ordered mixed filter values")
        selected.assert_called_once()

    class CustomStatus(BindingSmokeStatusTypeSupport):
        @classmethod
        def get_field_from_cdr(cls, payload, field_name):
            return 42 if field_name == "custom" else super().get_field_from_cdr(payload, field_name)

    check(CustomStatus.get_fields_from_cdr(encoded, ("custom", "id")) == (42, sample2.id),
          "inherited batch respects custom scalar lookup")
    key_payload = support.project_key_from_cdr(encoded)
    check(support.process_sample_from_cdr(key_payload, True) == sample2.compute_key_hash(),
          "key-only processing hashes the projected key")
    check(support.process_sample_from_cdr(encoded, False) == sample2.compute_key_hash(),
          "sample processing hashes the sample's key")
    # A malformed UTF-8 label has valid framing. Projections can skip it,
    # but reading that label or admitting the whole sample must reject it.
    bad = bytearray(encoded)
    bad[bad.index(sample2.label.encode())] = 0xff
    check(support.get_field_from_cdr(bad, "id") == sample2.id, "skip unrequested string")
    check(support.get_fields_from_cdr(bad, ("count", "id")) == (sample2.count, sample2.id),
          "batch skips unrequested string")
    for decode in (lambda: support.get_field_from_cdr(bad, "label"),
                   lambda: support.get_fields_from_cdr(bad, ("id", "label")),
                   lambda: support.process_sample_from_cdr(bad, False)):
        try:
            decode()
        except zidl_cdr.CdrError:
            pass
        else:
            raise AssertionError("invalid UTF-8 accepted")
    # Exercise both payload forms independently of the instance cache policy.
    for endpoint, method in ((BindingSmokeStatusDataReader(None), "get_key_value_reader"),
                             (BindingSmokeStatusDataWriter(None), "get_key_value_writer")):
        for payload, key_only in ((bad, False), (key_payload, True)):
            holder = BindingSmokeStatus(id=0, count=7, label="keep")
            with patch.object(runtime, method, return_value=(0, payload, key_only)):
                check(endpoint.get_key_value(holder, ih) == DDS.RETCODE_OK, method)
            check((holder.id, holder.count, holder.label) == (sample2.id, 7, "keep"), method)
    lrc, loan = runtime.loan_raw(raw_writer, len(encoded))
    check(lrc == DDS.RETCODE_OK and loan is not None, "loan_raw succeeded")
    with loan:
        mv = loan.view()
        check(isinstance(mv, memoryview) and not mv.readonly, "loan.view() returns writable memoryview")
        check(len(mv) == len(encoded), "loan memoryview matches size")
        # Buffer protocol consumers (struct.pack_into, memoryview(), slices) write directly in place.
        struct.pack_into("<I", mv, 0, 0x11223344)
        mv2 = memoryview(mv)
        check(struct.unpack_from("<I", mv2, 0)[0] == 0x11223344, "struct.pack_into wrote zero-copy loan buffer")
        mv2.release()
        mv[:] = encoded
        w_slice = mv[:4]
        check(bytes(w_slice) == encoded[:4], "derived memoryview slice reads loan bytes")
        # Publishing while any exported view or slice is still alive raises BufferError.
        try:
            loan.publish(sample2.compute_key_hash(), 0, int(DDS.WriteKind.ALIVE_WRITE_KIND))
            raise AssertionError("expected BufferError publishing while loan view is exported")
        except BufferError:
            pass
        mv.release()
        # Derived slice still pins the loan until it is also released.
        try:
            loan.publish(sample2.compute_key_hash(), 0, int(DDS.WriteKind.ALIVE_WRITE_KIND))
            raise AssertionError("expected BufferError publishing while derived slice is exported")
        except BufferError:
            pass
        w_slice.release()
        # Failed publish (invalid write kind) keeps the loan active so we can retry.
        check(loan.publish(sample2.compute_key_hash(), 0, 99) != DDS.RETCODE_OK,
              "invalid kind publish rejected without consuming loan")
        check(loan.publish(sample2.compute_key_hash(), 0, int(DDS.WriteKind.ALIVE_WRITE_KIND)) == DDS.RETCODE_OK,
              "loan.publish retry succeeded")
        try:
            _ = loan.view()
            raise AssertionError("expected ValueError requesting view on published loan")
        except ValueError:
            pass

    # Deferred WriterLoan return: returning while a zero-copy slice is alive pins native memory until release.
    lrc2, loan2 = runtime.loan_raw(raw_writer, 16)
    check(lrc2 == DDS.RETCODE_OK and loan2 is not None, "second loan_raw succeeded")
    assert loan2 is not None
    w_mv2 = loan2.view()
    struct.pack_into("<4I", w_mv2, 0, 1, 2, 3, 4)
    w_saved = w_mv2[:]
    w_mv2.release()
    check(loan2.return_loan() == DDS.RETCODE_OK, "deferred WriterLoan.return_loan OK")
    check(struct.unpack_from("<4I", w_saved, 0) == (1, 2, 3, 4), "saved WriterLoan slice valid after deferred return")
    w_saved.release()
    del loan2

    # Failed rt_write_via_loan (invalid kind) returns its unconsumed loan cleanly.
    check(runtime.write_via_loan(raw_writer, encoded, sample2.compute_key_hash(), 0, 99) != DDS.RETCODE_OK,
          "write_via_loan rejects invalid kind without leaking loan")

    # Type metadata reaches zzdds, which refuses bytes that don't parse.
    check(runtime.register_type_metadata(dp_w, "PySmokeMetadata", b"\x01\x02\x03", b"\x04\x05\x06") == DDS.RETCODE_BAD_PARAMETER,
          "unparsable type metadata rejected")
    # register also registered each type's metadata: other bytes now conflict.
    check(runtime.register_type_metadata(dp_w, "BindingSmokeStatus", b"\x00", b"\x00") == DDS.RETCODE_PRECONDITION_NOT_MET,
          "TypeSupport.register registers type metadata")

    # Registrations are immutable: a second one fails cleanly without double-free.
    check(BindingSmokeStatusTypeSupport.register(dp_w, "PySmokeCheckedOnly") == DDS.RETCODE_OK,
          "TypeSupport registration OK")
    check(BindingSmokeStatusTypeSupport.register(dp_w, "PySmokeCheckedOnly") != DDS.RETCODE_OK,
          "second registration rejected cleanly")
    check(runtime.register_type_metadata(dp_w, "PySmokeCheckedOnly", b"\x00", b"\x00") == DDS.RETCODE_PRECONDITION_NOT_MET,
          "TypeSupport.register registers type metadata")

    check(data_ev.wait(timeout=10.0), "zero-copy loaned sample delivered within 10s")
    check(len(received) == 2 and received[1].id == 8 and received[1].label == "zero-copy-loan",
          f"loaned sample mismatch: {received!r}")

    # ReaderLoan bounds checks (64-bit index overflow) and owned payload_view slices.
    # Registration retains the callbacks so we can observe the native query path.
    with patch.object(support, "get_fields_from_cdr", wraps=support.get_fields_from_cdr) as batch, \
            patch.object(support, "get_field_from_cdr", wraps=support.get_field_from_cdr) as scalar:
        check(support.register(dp_r, "PySmokeCheckedOnly") == DDS.RETCODE_OK, "reader registration")
    # These check the generated getter's contract; Python's auto reads through
    # the type's TypeObjects instead.
    check(runtime.set_type_field_access(dp_r, "PySmokeCheckedOnly", runtime.FIELD_ACCESS_GENERATED) == DDS.RETCODE_OK,
          "the generated getter first")
    rl_topic_w = dp_w.create_topic("PySmokeReaderLoan", "PySmokeCheckedOnly", None, None, 0)
    rl_topic_r = dp_r.create_topic("PySmokeReaderLoan", "PySmokeCheckedOnly", None, None, 0)
    assert rl_topic_w is not None and rl_topic_r is not None
    rl_w_raw = pub.create_datawriter(rl_topic_w, wq, None, 0)
    rl_r_raw = sub.create_datareader(rl_topic_r, rq, None, 0)
    assert rl_w_raw is not None and rl_r_raw is not None
    rl_w = BindingSmokeStatusDataWriter(rl_w_raw)
    check(rl_w.write(BindingSmokeStatus(id=77, count=3, label="loan-bounds"), 0) == DDS.RETCODE_OK, "rl write OK")

    def query(expr: str) -> DDS.QueryCondition:
        condition = rl_r_raw.create_querycondition(
            DDS.ANY_SAMPLE_STATE, DDS.ANY_VIEW_STATE, DDS.ANY_INSTANCE_STATE, expr, [])
        assert isinstance(condition, DDS.QueryCondition)
        return condition

    yes = query("id = 77 AND label = 'loan-bounds' AND id > count")
    no = query("id = 77 AND label = 'other'")
    for _ in range(100):
        if yes.get_trigger_value():
            break
        time.sleep(0.05)
    batch.reset_mock()
    check(yes.get_trigger_value(), "checked multi-field query")
    batch.assert_called_once()
    check(batch.call_args.args[1] == ("id", "label", "count"), "distinct names in expression order")
    check(not no.get_trigger_value(), "checked query compares the string")
    scalar.assert_not_called()
    for failure in (ValueError("projection failed"), (None,)):
        batch.side_effect = [failure]
        scalar.reset_mock()
        check(yes.get_trigger_value() and scalar.called, "failed batch retries individual fields")
    batch.side_effect = None
    for condition in (yes, no):
        check(rl_r_raw.delete_readcondition(condition) == DDS.RETCODE_OK, "delete checked query")

    rl_loan = None
    for _ in range(100):
        trc, cand = runtime.take_raw_loan(rl_r_raw, 0, None, 0xFFFF, 0xFFFF, 0xFFFF, 4, False, False)
        if trc == DDS.RETCODE_OK and cand is not None and cand.count > 0:
            rl_loan = cand
            break
        if cand is not None:
            cand.return_loan()
        time.sleep(0.05)
    check(rl_loan is not None, "received ReaderLoan sample")
    assert rl_loan is not None
    for bad_idx in (1 << 32, -1, rl_loan.count):
        for fn in (rl_loan.payload, rl_loan.payload_view, rl_loan.key_hash, rl_loan.info):
            try:
                fn(bad_idx)
                raise AssertionError(f"expected IndexError for {fn.__name__}({bad_idx})")
            except IndexError:
                pass
    rv = rl_loan.payload_view(0)
    check(isinstance(rv, memoryview) and rv.readonly, "ReaderLoan.payload_view returns readonly memoryview")
    expected_payload = rl_loan.payload(0)
    saved_slice = rv[:]
    rv.release()
    try:
        rl_loan.return_loan_failed(b"\x01")
        raise AssertionError("expected BufferError calling return_loan_failed while view is exported")
    except BufferError:
        pass
    check(rl_loan.return_loan() == DDS.RETCODE_OK, "ReaderLoan deferred return_loan OK")
    check(len(saved_slice) > 0 and bytes(saved_slice) == expected_payload,
          "saved ReaderLoan zero-copy slice stays valid after deferred return")
    saved_slice.release()
    del saved_slice, rl_loan
    check(pub.delete_datawriter(rl_w_raw) == DDS.RETCODE_OK, "delete rl writer OK")
    check(sub.delete_datareader(rl_r_raw) == DDS.RETCODE_OK, "delete rl reader OK")

    # ── 4. Big key (>4 KiB) + Blob key projection ─────────────────────────────
    big_topic = dp_w.create_topic("PySmokeBigKey", "BindingSmokeBigKey", None, None, 0)
    check(big_topic is not None, "created big-key topic")
    assert big_topic is not None
    big_w_raw = pub.create_datawriter(big_topic, wq, None, 0)
    check(big_w_raw is not None, "created big-key writer")
    assert big_w_raw is not None
    big_w = BindingSmokeBigKeyDataWriter(big_w_raw)
    big_name = "k" * 5000
    big_val = BindingSmokeBigKey(name=big_name, value=123)
    big_h = big_w.register_instance(big_val)
    check(big_h != DDS.HANDLE_NIL, "big-key register_instance non-nil")
    big_out = BindingSmokeBigKey(name="", value=777)
    check(big_w.get_key_value(big_out, big_h) == DDS.RETCODE_OK, "big-key get_key_value OK")
    check(big_out.name == big_name and big_out.value == 777, "big-key get_key_value preserved 5000-byte key")

    blob_topic = dp_w.create_topic("PySmokeBlob", "BindingSmokeBlob", None, None, 0)
    assert blob_topic is not None
    blob_w_raw = pub.create_datawriter(blob_topic, wq, None, 0)
    assert blob_w_raw is not None
    blob_w = BindingSmokeBlobDataWriter(blob_w_raw)
    blob = BindingSmokeBlob(id=55, data=bytes(range(256)) * 64)
    check(blob_w.write(blob, 0) == DDS.RETCODE_OK, "blob write OK")
    blob_h = blob_w.lookup_instance(blob)
    check(blob_h != DDS.HANDLE_NIL, "blob lookup_instance non-nil")
    blob_out = BindingSmokeBlob(id=0, data=b"keep")
    check(blob_w.get_key_value(blob_out, blob_h) == DDS.RETCODE_OK, "blob get_key_value OK")
    check(blob_out.id == 55 and blob_out.data == b"keep", "blob key projection preserved non-key data")

    # ── 4b. Mutable topics: PL_CDR in XCDR1, PL_CDR2 in XCDR2 ─────────────────
    mutable_topics(dp_w, dp_r, pub, sub, wq, rq)
    print("  mutable topics, XCDR1 and XCDR2: OK")
    nested_filter(dp_w, dp_r, pub, sub, wq, rq)
    print("  ContentFilteredTopic on a nested member: OK")

    # ── 5. ContentFilteredTopic automatic reader-side filtering ───────────────
    cft = dp_r.create_contentfilteredtopic("PySmokeCft", topic_r, "id > 50 AND label = 'passes-filter'", [])
    check(cft is not None, "created ContentFilteredTopic")
    assert cft is not None
    cft_ready = threading.Event()
    cft_got = threading.Event()
    cft_items: list[BindingSmokeStatus] = []

    class CftListener(ext.DataReaderListenerEx):
        def on_reliable_writer_ready(self, writer_handle: int, is_ready: bool) -> None:
            if is_ready:
                cft_ready.set()

        def on_data_available(self, reader_arg: DDS.DataReader | None) -> None:
            assert reader_arg is not None
            tr = BindingSmokeStatusDataReader(reader_arg)
            for s in tr.take_n(16):
                if s.valid_data:
                    cft_items.append(s.data)
                    cft_got.set()

    cft_reader = zd_sub.create_datareader_ex(cft, rq, CftListener(), 0xFFFFFFFF)
    check(cft_reader is not None, "created CFT DataReader")
    check(cft_ready.wait(timeout=15.0), "CFT reader became reliable-ready")

    check(writer.write(BindingSmokeStatus(id=10, count=1, label="filtered-out"), 0) == DDS.RETCODE_OK, "write id=10")
    check(writer.write(BindingSmokeStatus(id=98, count=2, label="wrong"), 0) == DDS.RETCODE_OK, "write id=98")
    check(writer.write(BindingSmokeStatus(id=99, count=2, label="passes-filter"), 0) == DDS.RETCODE_OK, "write id=99")
    check(cft_got.wait(timeout=10.0), "CFT matching sample arrived")
    check(all(item.id > 50 and item.label == "passes-filter" for item in cft_items), f"CFT leaked non-matching sample: {cft_items!r}")
    check(any(item.id == 99 and item.label == "passes-filter" for item in cft_items),
          f"CFT missed id=99: {cft_items!r}")

    # Direct cft_match_sample check (including comparing two temporary strings)
    check(runtime.cft_match_sample(cft, {"id": 100, "label": "passes-filter"}.get), "cft_match_sample(100) == True")
    check(not runtime.cft_match_sample(cft, lambda f: 5 if f == "id" else None), "cft_match_sample(5) == False")
    cft_str = dp_r.create_contentfilteredtopic("PySmokeCftStr", topic_r, "a = b", [])
    check(cft_str is not None, "created string-compare CFT")
    # Build dynamically allocated strings at call time (preventing bytecode constant folding)
    # so the CFT evaluator must retain every returned PyObject across field lookups.
    dyn_suffix = f"{id(cft_str):x}"
    check(
        runtime.cft_match_sample(
            cft_str,
            lambda f: "".join(("match-", dyn_suffix)) if f in ("a", "b") else None,
        ),
        "cft_match_sample keeps multiple temporary strings alive (equal)",
    )
    check(
        not runtime.cft_match_sample(
            cft_str,
            lambda f: "".join(("left-", dyn_suffix)) if f == "a" else "".join(("right-", dyn_suffix)),
        ),
        "cft_match_sample keeps multiple temporary strings alive (unequal)",
    )
    from zidl_cdr import Float128
    cft_types = dp_r.create_contentfilteredtopic(
        "PySmokeCftTypes",
        topic_r,
        "u = 18446744073709551615 AND ld > 1.0 AND w = 'café😀'",
        [],
    )
    check(cft_types is not None, "created extended-types CFT")
    one_plus_eps = Float128.from_bits((0x3fff000000000000 << 64) | 1)
    exact_one = Float128.from_bits(0x3fff000000000000 << 64)
    check(
        runtime.cft_match_sample(
            cft_types,
            lambda f: {"u": (1 << 64) - 1, "ld": one_plus_eps, "w": "café😀"}.get(f),
        ),
        "cft_match_sample matches u64, lossless Float128, and UTF-8 string",
    )
    check(
        not runtime.cft_match_sample(
            cft_types,
            lambda f: {"u": (1 << 64) - 1, "ld": exact_one, "w": "café😀"}.get(f),
        ),
        "cft_match_sample distinguishes Float128 1.0 from 1.0 + 2^-112",
    )

    # ── 6. Throwing child listener through notify_datareaders ─────────────────
    fc_w_topic = dp_w.create_topic("PySmokeFailChild", "BindingSmokeStatus", None, None, 0)
    fc_r_topic = dp_r.create_topic("PySmokeFailChild", "BindingSmokeStatus", None, None, 0)
    assert fc_w_topic is not None and fc_r_topic is not None
    fc_w_raw = pub.create_datawriter(fc_w_topic, wq, None, 0)
    assert fc_w_raw is not None
    check(BindingSmokeStatusDataWriter(fc_w_raw).write(BindingSmokeStatus(id=11, count=1, label="fail"), 0) == DDS.RETCODE_OK,
          "failing-child write OK")

    notify_rc = [-1]
    notified = threading.Event()
    thrown = [0]

    class FailSubListener(DDS.SubscriberListener):
        def on_data_on_readers(self, sub_arg: DDS.Subscriber | None) -> None:
            if notified.is_set() or sub_arg is None:
                return
            notify_rc[0] = sub_arg.notify_datareaders()
            notified.set()

    class FailReaderListener(DDS.DataReaderListener):
        def on_data_available(self, reader_arg: DDS.DataReader | None) -> None:
            thrown[0] += 1
            raise RuntimeError("intentional listener exception")

    fc_sub = dp_r.create_subscriber(None, FailSubListener(), DDS.DATA_ON_READERS_STATUS)
    check(fc_sub is not None, "created failing-child subscriber")
    assert fc_sub is not None
    fc_reader = fc_sub.create_datareader(fc_r_topic, rq, FailReaderListener(), DDS.DATA_AVAILABLE_STATUS)
    check(fc_reader is not None, "created failing-child reader")
    check(notified.wait(timeout=15.0), "on_data_on_readers fired within 15s")
    check(thrown[0] >= 1, "throwing child listener was invoked")
    check(notify_rc[0] == DDS.RETCODE_ERROR, f"notify_datareaders returned {notify_rc[0]}, expected RETCODE_ERROR")

    # ── 7. Clean teardown + handle retirement ─────────────────────────────────
    check(dp_r.delete_contained_entities() == DDS.RETCODE_OK, "dp_r.delete_contained_entities OK")
    check(dp_w.delete_contained_entities() == DDS.RETCODE_OK, "dp_w.delete_contained_entities OK")
    # Retired entity returns ALREADY_DELETED without crashing
    check(raw_writer.enable() == DDS.RETCODE_ALREADY_DELETED, "deleted writer returns ALREADY_DELETED")
    check(factory.delete_participant(dp_r) == DDS.RETCODE_OK, "delete_participant(dp_r) OK")
    check(factory.delete_participant(dp_w) == DDS.RETCODE_OK, "delete_participant(dp_w) OK")
    check(factory.destroy() == DDS.RETCODE_OK, "factory.destroy() OK")
    check(factory.destroy() == DDS.RETCODE_ALREADY_DELETED, "retired factory returns ALREADY_DELETED")

    print("All Python zzdds binding smoke checks passed!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
