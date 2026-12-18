#!/usr/bin/env python3
"""Python port of the OMG DDS-Interoperability Shapes demo app."""
from __future__ import annotations

import random
import signal
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build" / "gen"))

from zzdds import DDS, ext, runtime
from shape import ShapeType
from shape_zzdds import ShapeTypeDataReader, ShapeTypeDataWriter, ShapeTypeTypeSupport

MAX_TOPICS = 16
MAX_SAMPLES_PER_READ = 256
ALL_DONE = threading.Event()


@dataclass
class Options:
    publish: bool = False
    subscribe: bool = False
    domain_id: int = 0
    best_effort: bool = False
    reliable: bool = False
    history_depth: int = -1
    deadline_ms: int = 0
    lifespan_ms: int = 0
    ownership_strength: int = -1
    topic_name: str = "Square"
    color: str | None = None
    partition: str | None = None
    durability: str = "v"
    data_representation: int = 1
    print_writer_samples: bool = False
    shapesize: int = 20
    write_period_ms: int = 33
    read_period_ms: int = 100
    num_iterations: int = -1
    num_instances: int = 1
    additional_payload: int = 0
    size_modulo: int = 0
    cft_expression: str | None = None
    time_filter_ms: int = 0
    final_instance_state: str = ""
    access_scope: str = "i"
    ordered_access: bool = False
    coherent_access: bool = False
    num_topics: int = 1
    take_read: bool = False
    read_only: bool = False
    coherent_sample_count: int = 0
    periodic_announcement_ms: int = 0
    config_path: str | None = None
    datafrag_size: int = 0


def policy_name(pid: int) -> str:
    return {
        2: "DURABILITY",
        4: "DEADLINE",
        5: "LATENCYBUDGET",
        6: "OWNERSHIP",
        8: "LIVELINESS",
        10: "PARTITION",
        11: "RELIABILITY",
        12: "DESTINATIONORDER",
        23: "DATAREPRESENTATION",
    }.get(pid, "UNKNOWN")


def reliability_kind(opts: Options) -> DDS.ReliabilityQosPolicyKind:
    if opts.best_effort and not opts.reliable:
        return DDS.ReliabilityQosPolicyKind.BEST_EFFORT_RELIABILITY_QOS
    return DDS.ReliabilityQosPolicyKind.RELIABLE_RELIABILITY_QOS


def durability_kind(d: str) -> DDS.DurabilityQosPolicyKind:
    return {
        "l": DDS.DurabilityQosPolicyKind.TRANSIENT_LOCAL_DURABILITY_QOS,
        "t": DDS.DurabilityQosPolicyKind.TRANSIENT_DURABILITY_QOS,
        "p": DDS.DurabilityQosPolicyKind.PERSISTENT_DURABILITY_QOS,
    }.get(d, DDS.DurabilityQosPolicyKind.VOLATILE_DURABILITY_QOS)


def access_scope_kind(c: str) -> DDS.PresentationQosPolicyAccessScopeKind:
    return {
        "t": DDS.PresentationQosPolicyAccessScopeKind.TOPIC_PRESENTATION_QOS,
        "g": DDS.PresentationQosPolicyAccessScopeKind.GROUP_PRESENTATION_QOS,
    }.get(c, DDS.PresentationQosPolicyAccessScopeKind.INSTANCE_PRESENTATION_QOS)


def duration_from_ms(ms: int) -> DDS.Duration_t:
    return DDS.Duration_t(sec=ms // 1000, nanosec=(ms % 1000) * 1_000_000)


def set_representation(repr_policy: DDS.DataRepresentationQosPolicy, rep: int) -> None:
    repr_policy.value = [DDS.XCDR2_DATA_REPRESENTATION if rep == 2 else DDS.XCDR_DATA_REPRESENTATION]


def build_writer_qos(pub: DDS.Publisher, opts: Options) -> DDS.DataWriterQos:
    qos = DDS.DataWriterQos()
    if pub.get_default_datawriter_qos(qos) != DDS.RETCODE_OK:
        raise RuntimeError("get_default_datawriter_qos() failed")
    qos.reliability.kind = reliability_kind(opts)
    if opts.history_depth == 0:
        qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    elif opts.history_depth > 0:
        qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS
        qos.history.depth = opts.history_depth
    if opts.deadline_ms > 0:
        qos.deadline.period = duration_from_ms(opts.deadline_ms)
    if opts.lifespan_ms > 0:
        qos.lifespan.duration = duration_from_ms(opts.lifespan_ms)
    if opts.ownership_strength >= 0:
        qos.ownership.kind = DDS.OwnershipQosPolicyKind.EXCLUSIVE_OWNERSHIP_QOS
        qos.ownership_strength.value = opts.ownership_strength
    if opts.final_instance_state == "u":
        qos.writer_data_lifecycle.autodispose_unregistered_instances = False
    qos.durability.kind = durability_kind(opts.durability)
    set_representation(qos.data_representation, opts.data_representation)
    return qos


def build_reader_qos(sub: DDS.Subscriber, opts: Options) -> DDS.DataReaderQos:
    qos = DDS.DataReaderQos()
    if sub.get_default_datareader_qos(qos) != DDS.RETCODE_OK:
        raise RuntimeError("get_default_datareader_qos() failed")
    qos.reliability.kind = reliability_kind(opts)
    if opts.history_depth == 0:
        qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_ALL_HISTORY_QOS
    elif opts.history_depth > 0:
        qos.history.kind = DDS.HistoryQosPolicyKind.KEEP_LAST_HISTORY_QOS
        qos.history.depth = opts.history_depth
    if opts.deadline_ms > 0:
        qos.deadline.period = duration_from_ms(opts.deadline_ms)
    if opts.ownership_strength >= 0:
        qos.ownership.kind = DDS.OwnershipQosPolicyKind.EXCLUSIVE_OWNERSHIP_QOS
    if opts.time_filter_ms > 0:
        qos.time_based_filter.minimum_separation = duration_from_ms(opts.time_filter_ms)
    qos.durability.kind = durability_kind(opts.durability)
    set_representation(qos.data_representation, opts.data_representation)
    return qos


def create_topics(dp: DDS.DomainParticipant, base_topic: DDS.Topic, opts: Options) -> tuple[list[DDS.Topic], list[str]] | None:
    topics = [base_topic]
    names = [opts.topic_name]
    for i in range(1, opts.num_topics):
        name = f"{opts.topic_name}{i}"
        print(f"Create topic: {name}")
        t = dp.create_topic(name, "ShapeType", None, None, 0)
        if t is None:
            return None
        topics.append(t)
        names.append(name)
    return topics, names


def instance_color(base: str, inst: int) -> str:
    return base if inst == 0 else f"{base}{inst}"


def run_publisher(dp: DDS.DomainParticipant, base_topic: DDS.Topic, opts: Options) -> int:
    base_color = opts.color if opts.color is not None else "BLUE"
    res = create_topics(dp, base_topic, opts)
    if res is None:
        print("FAIL: failed to create extra topics", file=sys.stderr)
        return 1
    topics, topic_names = res
    n = opts.num_topics

    pub_qos = DDS.PublisherQos()
    pub_qos.presentation.access_scope = access_scope_kind(opts.access_scope)
    pub_qos.presentation.coherent_access = opts.coherent_access
    pub_qos.presentation.ordered_access = opts.ordered_access
    if opts.partition is not None:
        pub_qos.partition.name = [opts.partition]

    pub = dp.create_publisher(pub_qos, None, 0)
    if pub is None:
        print("FAIL: create_publisher returned None", file=sys.stderr)
        return 1

    dw_qos = build_writer_qos(pub, opts)
    xcdr_version = ShapeTypeDataWriter.XCDR2 if opts.data_representation == 2 else ShapeTypeDataWriter.XCDR1
    dw_mask = DDS.OFFERED_INCOMPATIBLE_QOS_STATUS | DDS.OFFERED_DEADLINE_MISSED_STATUS

    writers: list[DDS.DataWriter] = []
    typed_writers: list[ShapeTypeDataWriter] = []

    for i in range(n):
        tn = topic_names[i]

        class WriterListener(DDS.DataWriterListener):
            def __init__(self, topic_n: str) -> None:
                self._tn = topic_n

            def on_offered_deadline_missed(self, w: DDS.DataWriter | None, status: DDS.OfferedDeadlineMissedStatus) -> None:
                print(
                    f"on_offered_deadline_missed() topic: '{self._tn}'  type: 'ShapeType' : "
                    f"(total = {status.total_count}, change = {status.total_count_change})"
                )

            def on_offered_incompatible_qos(self, w: DDS.DataWriter | None, status: DDS.OfferedIncompatibleQosStatus) -> None:
                print(
                    f"on_offered_incompatible_qos() topic: '{self._tn}'  type: 'ShapeType' : "
                    f"{status.last_policy_id} ({policy_name(status.last_policy_id)})"
                )

        dw = pub.create_datawriter(topics[i], dw_qos, WriterListener(tn), dw_mask)
        if dw is None:
            print("FAIL: create_datawriter returned None", file=sys.stderr)
            return 1
        writers.append(dw)
        typed_writers.append(ShapeTypeDataWriter(dw, xcdr_version))
        print(f"Create writer for topic: {tn} color: {base_color}")

    extra_payload = b""
    if opts.additional_payload > 0:
        extra_payload = (b"\x00" * (opts.additional_payload - 1)) + b"\xff"

    shape = ShapeType(
        color=base_color,
        x=0,
        y=0,
        shapesize=1 if opts.shapesize == 0 else opts.shapesize,
        additional_payload_size=extra_payload,
    )

    match_deadline = time.monotonic() + 10.0
    printed_matched = False
    sc = opts.coherent_sample_count if opts.coherent_sample_count > 0 else 1
    use_coherent_gating = opts.coherent_access or opts.ordered_access

    iteration = 0
    while not ALL_DONE.is_set():
        if opts.num_iterations >= 0 and iteration >= opts.num_iterations:
            break

        if not printed_matched:
            status = DDS.PublicationMatchedStatus()
            writers[0].get_publication_matched_status(status)
            if status.current_count > 0:
                print(
                    f"on_publication_matched() topic: '{topic_names[0]}'  type: 'ShapeType' : "
                    f"matched readers {status.current_count} (change = 1)"
                )
                printed_matched = True
            elif time.monotonic() > match_deadline:
                return 0

        if use_coherent_gating and not printed_matched:
            ALL_DONE.wait(timeout=opts.write_period_ms / 1000.0)
            continue

        if use_coherent_gating:
            pub.begin_coherent_changes()
            for ti in range(n):
                for inst in range(opts.num_instances):
                    shape.color = instance_color(base_color, inst)
                    for _ in range(sc):
                        shape.x = random.randrange(320)
                        shape.y = random.randrange(240)
                        rc = typed_writers[ti].write(shape, 0)
                        if rc != DDS.RETCODE_OK:
                            print(f"FAIL: DataWriter.write rc={rc}", file=sys.stderr)
                            return 1
                        if opts.print_writer_samples:
                            print(f"{topic_names[ti]:<10s} {shape.color:<10s} {shape.x:03d} {shape.y:03d} [{shape.shapesize}]")
                        if opts.shapesize == 0:
                            shape.shapesize += 1
                            if opts.size_modulo > 0 and shape.shapesize > opts.size_modulo:
                                shape.shapesize = 1
            pub.end_coherent_changes()
        else:
            shape.x = random.randrange(320)
            shape.y = random.randrange(240)
            for ti in range(n):
                for inst in range(opts.num_instances):
                    shape.color = instance_color(base_color, inst)
                    rc = typed_writers[ti].write(shape, 0)
                    if rc != DDS.RETCODE_OK:
                        print(f"FAIL: DataWriter.write rc={rc}", file=sys.stderr)
                        return 1
                    if opts.print_writer_samples:
                        print(f"{topic_names[ti]:<10s} {shape.color:<10s} {shape.x:03d} {shape.y:03d} [{shape.shapesize}]")
            if opts.shapesize == 0:
                shape.shapesize += 1
                if opts.size_modulo > 0 and shape.shapesize > opts.size_modulo:
                    shape.shapesize = 1

        iteration += 1
        ALL_DONE.wait(timeout=opts.write_period_ms / 1000.0)

    if opts.num_iterations >= 0:
        do_dispose = opts.final_instance_state == "d"
        for ti in range(n):
            for inst in range(opts.num_instances):
                key = ShapeType(color=instance_color(base_color, inst))
                rc = typed_writers[ti].dispose(key, 0) if do_dispose else typed_writers[ti].unregister(key, 0)
                if rc != DDS.RETCODE_OK:
                    op = "dispose" if do_dispose else "unregister_instance"
                    print(f"FAIL: {op}() failed: {rc}", file=sys.stderr)
                    return 1
        ack_timeout = DDS.Duration_t(sec=5, nanosec=0)
        for dw in writers:
            ack_rc = dw.wait_for_acknowledgments(ack_timeout)
            if ack_rc not in (DDS.RETCODE_OK, DDS.RETCODE_TIMEOUT):
                print(f"FAIL: wait_for_acknowledgments() failed: {ack_rc}", file=sys.stderr)
                return 1
    return 0


def process_sample(sample: ShapeTypeDataReader.Sample, topic_name: str, ih_cache: dict[int, str]) -> bool:
    if not sample.valid_data:
        color = sample.data.color if sample.data.color else ih_cache.get(sample.instance_handle, "")
        disposed = sample.instance_state == DDS.NOT_ALIVE_DISPOSED_INSTANCE_STATE
        state_str = "NOT_ALIVE_DISPOSED_INSTANCE_STATE" if disposed else "NOT_ALIVE_NO_WRITERS_INSTANCE_STATE"
        print(f"{topic_name:<10s} {color:<10s} {state_str}")
        return False

    cached = ih_cache.get(sample.instance_handle)
    if cached is not None and cached != sample.data.color:
        raise RuntimeError(f"instance {sample.instance_handle} color changed from '{cached}' to '{sample.data.color}'")
    if not (0 <= sample.data.x < 320 and 0 <= sample.data.y < 240 and sample.data.shapesize >= 1):
        raise RuntimeError(
            f"sample out of bounds: x={sample.data.x} y={sample.data.y} shapesize={sample.data.shapesize}"
        )
    ih_cache[sample.instance_handle] = sample.data.color

    extra = sample.data.additional_payload_size
    if extra:
        last_byte = extra[-1]
        print(f"{topic_name:<10s} {sample.data.color:<10s} {sample.data.x:03d} {sample.data.y:03d} [{sample.data.shapesize}] {{{last_byte}}}")
    else:
        print(f"{topic_name:<10s} {sample.data.color:<10s} {sample.data.x:03d} {sample.data.y:03d} [{sample.data.shapesize}]")
    return True


def run_subscriber(dp: DDS.DomainParticipant, base_topic: DDS.Topic, opts: Options) -> int:
    res = create_topics(dp, base_topic, opts)
    if res is None:
        print("FAIL: failed to create extra topics", file=sys.stderr)
        return 1
    topics, topic_names = res
    n = opts.num_topics

    effective_cft = opts.cft_expression
    if effective_cft is None and opts.color is not None:
        effective_cft = f"color = '{opts.color}'"
    cft = None
    if effective_cft is not None:
        cft = dp.create_contentfilteredtopic(f"{opts.topic_name}_cft", base_topic, effective_cft, [])
        if cft is None:
            print("FAIL: create_contentfilteredtopic returned None", file=sys.stderr)
            return 1

    sub_qos = DDS.SubscriberQos()
    sub_qos.presentation.access_scope = access_scope_kind(opts.access_scope)
    sub_qos.presentation.coherent_access = opts.coherent_access
    sub_qos.presentation.ordered_access = opts.ordered_access
    if opts.partition is not None:
        sub_qos.partition.name = [opts.partition]

    sub = dp.create_subscriber(sub_qos, None, 0)
    if sub is None:
        print("FAIL: create_subscriber returned None", file=sys.stderr)
        return 1

    dr_qos = build_reader_qos(sub, opts)
    dr_mask = DDS.REQUESTED_INCOMPATIBLE_QOS_STATUS | DDS.REQUESTED_DEADLINE_MISSED_STATUS

    typed_readers: list[ShapeTypeDataReader] = []
    for i in range(n):
        tn = topic_names[i]

        class ReaderListener(DDS.DataReaderListener):
            def __init__(self, topic_n: str) -> None:
                self._tn = topic_n

            def on_requested_deadline_missed(self, r: DDS.DataReader | None, status: DDS.RequestedDeadlineMissedStatus) -> None:
                print(
                    f"on_requested_deadline_missed() topic: '{self._tn}'  type: 'ShapeType' : "
                    f"(total = {status.total_count}, change = {status.total_count_change})"
                )

            def on_requested_incompatible_qos(self, r: DDS.DataReader | None, status: DDS.RequestedIncompatibleQosStatus) -> None:
                print(
                    f"on_requested_incompatible_qos() topic: '{self._tn}'  type: 'ShapeType' : "
                    f"{status.last_policy_id} ({policy_name(status.last_policy_id)})"
                )

        topic_desc = cft if (i == 0 and cft is not None) else dp.lookup_topicdescription(tn)
        if topic_desc is None:
            print(f"FAIL: lookup_topicdescription returned None for '{tn}'", file=sys.stderr)
            return 1
        print(f"Create reader for topic: {tn}")
        dr = sub.create_datareader(topic_desc, dr_qos, ReaderListener(tn), dr_mask)
        if dr is None:
            print("FAIL: create_datareader returned None", file=sys.stderr)
            return 1
        typed_readers.append(ShapeTypeDataReader(dr))

    ih_cache: dict[int, str] = {}
    use_access = opts.coherent_access or opts.ordered_access

    iteration = 0
    while not ALL_DONE.is_set():
        if opts.num_iterations >= 0 and iteration >= opts.num_iterations:
            break

        if use_access:
            if opts.coherent_access:
                print(f"Reading coherent sets, iteration {iteration}")
            if opts.ordered_access:
                print(f"Reading with ordered access, iteration {iteration}")
            sub.begin_access()

        for ti in range(n):
            tn = topic_names[ti]
            reader = typed_readers[ti]
            if opts.read_only:
                samples = reader.read_n(
                    MAX_SAMPLES_PER_READ,
                    DDS.NOT_READ_SAMPLE_STATE,
                    DDS.ANY_VIEW_STATE,
                    DDS.ANY_INSTANCE_STATE,
                )
                if not opts.take_read:
                    samples.sort(key=lambda s: s.instance_handle)
                for sample in samples:
                    process_sample(sample, tn, ih_cache)
            elif opts.take_read:
                while True:
                    sample = reader.take()
                    if sample is None:
                        break
                    process_sample(sample, tn, ih_cache)
            else:
                while True:
                    sample = reader.take_next_instance(0)
                    if sample is None:
                        break
                    process_sample(sample, tn, ih_cache)

        if use_access:
            sub.end_access()

        iteration += 1
        ALL_DONE.wait(timeout=opts.read_period_ms / 1000.0)

    return 0


def parse_args(argv: list[str], opts: Options) -> int:
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "-P":
            opts.publish = True
        elif arg == "-S":
            opts.subscribe = True
        elif arg == "-b":
            opts.best_effort = True
        elif arg == "-r":
            opts.reliable = True
        elif arg == "-w":
            opts.print_writer_samples = True
        elif arg == "-R":
            opts.read_only = True
        elif arg == "--ordered":
            opts.ordered_access = True
        elif arg == "--coherent":
            opts.coherent_access = True
        elif arg == "--take-read":
            opts.take_read = True
        elif arg in ("-h", "--help"):
            print("Usage: python3 shape_main.py -P|-S [options]")
            sys.exit(0)
        elif arg == "-d":
            i += 1
            if i >= len(argv):
                return -1
            opts.domain_id = int(argv[i])
        elif arg == "-k":
            i += 1
            if i >= len(argv):
                return -1
            opts.history_depth = int(argv[i])
        elif arg in ("-f", "--deadline"):
            i += 1
            if i >= len(argv):
                return -1
            opts.deadline_ms = int(argv[i])
        elif arg == "-s":
            i += 1
            if i >= len(argv):
                return -1
            opts.ownership_strength = int(argv[i])
        elif arg == "-t":
            i += 1
            if i >= len(argv):
                return -1
            opts.topic_name = argv[i]
        elif arg == "-c":
            i += 1
            if i >= len(argv):
                return -1
            opts.color = argv[i]
        elif arg == "-p":
            i += 1
            if i >= len(argv):
                return -1
            opts.partition = argv[i]
        elif arg == "-D":
            i += 1
            if i >= len(argv):
                return -1
            opts.durability = argv[i][0] if argv[i] else "v"
        elif arg == "-x":
            i += 1
            if i >= len(argv):
                return -1
            opts.data_representation = 2 if int(argv[i]) == 2 else 1
        elif arg == "-z":
            i += 1
            if i >= len(argv):
                return -1
            opts.shapesize = int(argv[i])
        elif arg in ("-n", "--num-instances"):
            i += 1
            if i >= len(argv):
                return -1
            opts.num_instances = int(argv[i])
        elif arg == "--write-period":
            i += 1
            if i >= len(argv):
                return -1
            opts.write_period_ms = int(argv[i])
        elif arg == "--read-period":
            i += 1
            if i >= len(argv):
                return -1
            opts.read_period_ms = int(argv[i])
        elif arg in ("-i", "--num-iterations"):
            i += 1
            if i >= len(argv):
                return -1
            opts.num_iterations = int(argv[i])
        elif arg in ("--additional-payload", "--additional-payload-size"):
            i += 1
            if i >= len(argv):
                return -1
            opts.additional_payload = int(argv[i])
        elif arg == "--size-modulo":
            i += 1
            if i >= len(argv):
                return -1
            opts.size_modulo = int(argv[i])
        elif arg == "--cft":
            i += 1
            if i >= len(argv):
                return -1
            opts.cft_expression = argv[i]
        elif arg == "--time-filter":
            i += 1
            if i >= len(argv):
                return -1
            opts.time_filter_ms = int(argv[i])
        elif arg == "--lifespan":
            i += 1
            if i >= len(argv):
                return -1
            opts.lifespan_ms = int(argv[i])
        elif arg == "--final-instance-state":
            i += 1
            if i >= len(argv):
                return -1
            opts.final_instance_state = argv[i][0] if argv[i] else ""
        elif arg == "--access-scope":
            i += 1
            if i >= len(argv):
                return -1
            opts.access_scope = argv[i][0] if argv[i] else "i"
        elif arg == "--num-topics":
            i += 1
            if i >= len(argv):
                return -1
            opts.num_topics = int(argv[i])
        elif arg == "--coherent-sample-count":
            i += 1
            if i >= len(argv):
                return -1
            opts.coherent_sample_count = int(argv[i])
        elif arg == "--periodic-announcement":
            i += 1
            if i >= len(argv):
                return -1
            opts.periodic_announcement_ms = int(argv[i])
        elif arg == "--config":
            i += 1
            if i >= len(argv):
                return -1
            opts.config_path = argv[i]
        elif arg in ("-Z", "--datafrag-size"):
            i += 1
            if i >= len(argv):
                return -1
            try:
                v = int(argv[i])
            except ValueError:
                print("incorrect value for datafrag-size, must be a non-negative integer <= 65535", file=sys.stderr)
                return -1
            if v < 0 or v > 65535:
                print("incorrect value for datafrag-size, must be a non-negative integer <= 65535", file=sys.stderr)
                return -1
            opts.datafrag_size = v
        elif arg in ("--publisher-matches", "--subscriber-matches"):
            i += 1
            if i >= len(argv):
                return -1
        else:
            print(f"warning: unrecognised option: {arg}", file=sys.stderr)
        i += 1

    if opts.publish and opts.color is None:
        opts.color = "BLUE"
    return 0


def main() -> int:
    def _stop(signum: int, frame: object) -> None:
        ALL_DONE.set()

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)

    opts = Options()
    if parse_args(sys.argv[1:], opts) != 0:
        print("argument error", file=sys.stderr)
        return 1
    if not opts.publish and not opts.subscribe:
        print("specify -P (publish) or -S (subscribe)", file=sys.stderr)
        return 1
    if not (1 <= opts.num_topics <= MAX_TOPICS):
        print(f"--num-topics must be between 1 and {MAX_TOPICS} (got {opts.num_topics})", file=sys.stderr)
        return 1

    if opts.config_path is not None:
        cfg_rc = runtime.configure_from_file(opts.config_path)
        if cfg_rc != DDS.RETCODE_OK:
            print(f"failed to load config file '{opts.config_path}' (rc={cfg_rc})", file=sys.stderr)
            return 1

    factory = ext.DomainParticipantFactory.create()
    if factory is None:
        print("FAIL: DomainParticipantFactory.create() returned None", file=sys.stderr)
        return 1

    if opts.datafrag_size > 0 or opts.periodic_announcement_ms > 0:
        cfg = ext.DomainParticipantConfig()
        if factory.get_default_participant_config(cfg) != DDS.RETCODE_OK:
            print("FAIL: get_default_participant_config() failed", file=sys.stderr)
            return 1
        if opts.datafrag_size > 0:
            cfg.rtps.fragment_size = opts.datafrag_size
        if opts.periodic_announcement_ms > 0:
            cfg.participant.announcement_period_ms = opts.periodic_announcement_ms
        dp = factory.create_participant_ex(opts.domain_id, None, None, 0, cfg)
    else:
        dp = factory.create_participant(opts.domain_id, None, None, 0)

    if dp is None:
        print(f"failed to create participant on domain {opts.domain_id}", file=sys.stderr)
        return 1

    if ShapeTypeTypeSupport.register(dp, None) != DDS.RETCODE_OK:
        print("FAIL: TypeSupport.register failed", file=sys.stderr)
        return 1

    topic = dp.create_topic(opts.topic_name, "ShapeType", None, None, 0)
    if topic is None:
        print(f"failed to create topic '{opts.topic_name}'", file=sys.stderr)
        return 1
    print(f"Create topic: {opts.topic_name}")

    rc = run_publisher(dp, topic, opts) if opts.publish else run_subscriber(dp, topic, opts)
    dp.delete_contained_entities()
    factory.delete_participant(dp)
    factory.destroy()
    return rc


if __name__ == "__main__":
    sys.exit(main())
