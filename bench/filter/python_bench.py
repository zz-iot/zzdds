"""Filter benchmarks (docs/design/dynamic-data.md, section 6), from Python:
the generated getter against the type's TypeObjects, over samples with a small
and a large member skipped before the target, matching and rejected by the
filter's first comparison. Each run also checks that the TypeObject path calls
no generated getter. `--quick` runs few iterations, for the checks alone. Run
by `zig build bench-filter -Dpython-binding=true`."""

from __future__ import annotations

import copy
import gc
import os
import sys
import threading
import time
import types

import zidl_cdr
from zzdds import DDS, ext, runtime

from bench_filter import BenchFilter
from bench_filter_zzdds import BenchFilter_LargeTypeSupport, BenchFilter_SmallTypeSupport

LARGE_SKIP = 4096
EXPRESSION = "a = 1 AND target = 7"


def check(cond: bool, msg: str) -> None:
    if not cond:
        print(f"bench-filter python: check failed: {msg}", file=sys.stderr)
        sys.exit(1)


def encode(value) -> bytes:
    w = zidl_cdr.CdrWriter(version=zidl_cdr.XcdrVersion.XCDR2, order=zidl_cdr.ByteOrder.LITTLE)
    w.write_encap_header(type(value).EXTENSIBILITY)
    value.serialize(w)
    return w.to_bytes()


class Counted:
    """A type support whose generated getters count their calls."""

    def __init__(self, support) -> None:
        self.calls = 0
        self.ns = types.SimpleNamespace(
            process_sample_from_cdr=support.process_sample_from_cdr,
            HAS_KEY=support.HAS_KEY,
            get_field_from_cdr=self._count(support.get_field_from_cdr),
            get_fields_from_cdr=self._count(support.get_fields_from_cdr),
        )

    def _count(self, f):
        def counted(*args):
            self.calls += 1
            return f(*args)

        return counted


def register(dp, support, name: str, access: int, counted: Counted | None = None) -> None:
    cls = counted.ns if counted is not None else support
    check(runtime.register_type_support(dp, name, cls) == DDS.RETCODE_OK, f"register {name}")
    data = support.DATA_TYPE
    check(
        runtime.register_type_metadata(dp, name, data._xtypes.TYPE_INFORMATION, data._xtypes.TYPE_OBJECTS) == DDS.RETCODE_OK,
        f"register metadata of {name}",
    )
    check(runtime.set_type_field_access(dp, name, access) == DDS.RETCODE_OK, f"set field access of {name}")


def cdr_filter(dp, name: str, topic: str) -> runtime.CdrFilter:
    t = dp.create_topic(topic, name, None, None, 0)
    check(t is not None, f"create topic {topic}")
    cft = dp.create_contentfilteredtopic(topic + "Cft", t, EXPRESSION, [])
    check(cft is not None, f"create ContentFilteredTopic {topic}Cft")
    return runtime.CdrFilter(cft)


def time_filter(f: runtime.CdrFilter, payload: bytes, expect: bool, rounds: int, iters: int) -> float:
    """Median nanoseconds per match of `rounds` rounds of `iters`, after one
    untimed round."""
    match = f.match
    for _ in range(iters):
        match(payload)
    per = []
    for _ in range(rounds):
        t0 = time.perf_counter_ns()
        passed = sum(1 for _ in range(iters) if match(payload))
        per.append((time.perf_counter_ns() - t0) / iters)
        check(passed == (iters if expect else 0), "the filter's result")
    per.sort()
    return per[len(per) // 2]


def main() -> int:
    quick = "--quick" in sys.argv
    rounds, iters = (3, 20) if quick else (15, 20000)
    domain = int(os.environ.get("ZZDDS_TEST_DOMAIN_BASE", "99"))

    factory = ext.DomainParticipantFactory.create()
    check(factory is not None, "create factory")
    dp = factory.create_participant(domain, None, None, 0)
    check(dp is not None, "create participant")

    blob = bytes([0x5A]) * LARGE_SKIP
    cases = [
        ("small skip, match", 0, encode(BenchFilter.Small(a=1, filler=2, target=7)), True),
        ("small skip, early reject", 0, encode(BenchFilter.Small(a=2, filler=2, target=7)), False),
        ("large skip, match", 1, encode(BenchFilter.Large(a=1, filler=blob, target=7)), True),
        ("large skip, early reject", 1, encode(BenchFilter.Large(a=2, filler=blob, target=7)), False),
    ]
    supports = [BenchFilter_SmallTypeSupport, BenchFilter_LargeTypeSupport]
    accesses = [runtime.FIELD_ACCESS_GENERATED, runtime.FIELD_ACCESS_DYNAMIC]

    # Timed registrations, one of each type for each access; and counted ones,
    # whose extra call frame stays out of the timings. These are left at auto,
    # which for types registered from Python is the TypeObjects.
    filters = [[None, None], [None, None]]
    counted = []
    checked = []
    for t, support in enumerate(supports):
        for a, access in enumerate(accesses):
            name = f"{support.TYPE_NAME}/{a}"
            register(dp, support, name, access)
            filters[t][a] = cdr_filter(dp, name, f"BenchFilter{t}{a}")
        c = Counted(support)
        register(dp, support, f"{support.TYPE_NAME}/counted", runtime.FIELD_ACCESS_AUTO, c)
        counted.append(c)
        checked.append(cdr_filter(dp, f"{support.TYPE_NAME}/counted", f"BenchFilter{t}Counted"))

    view_wins = 0
    for label, t, payload, expect in cases:
        ns = [time_filter(filters[t][a], payload, expect, rounds, iters) for a in range(2)]
        counted[t].calls = 0
        check(checked[t].match(payload) == expect, "the counted filter's result")
        check(counted[t].calls == 0, f"the TypeObject path called a generated getter ({label})")
        if ns[1] < ns[0]:
            view_wins += 1
        print(f"bench-filter python: {label:<26} generated {ns[0]:8.1f} ns  dynamic {ns[1]:8.1f} ns")
    verdict = "reads through the view" if view_wins == 4 else "keeps the generated getter"
    note = " (quick run: timings not meaningful)" if quick else ""
    print(f"bench-filter python: the view is faster in {view_wins} of 4 cases: auto {verdict}{note}")

    # The wrappers' edges.
    check(
        runtime.set_type_field_access(dp, "Unregistered", runtime.FIELD_ACCESS_AUTO) == DDS.RETCODE_BAD_PARAMETER,
        "the access of an unregistered type",
    )
    check(
        runtime.set_type_field_access(dp, f"{supports[0].TYPE_NAME}/0", runtime.FIELD_ACCESS_DYNAMIC)
        == DDS.RETCODE_PRECONDITION_NOT_MET,
        "the access of a type in use",
    )
    edge_topic = dp.create_topic("BenchFilterEdges", f"{supports[0].TYPE_NAME}/0", None, None, 0)
    edge_cft = dp.create_contentfilteredtopic("BenchFilterEdgesCft", edge_topic, EXPRESSION, [])
    with runtime.CdrFilter(edge_cft) as edge:
        check(edge.match(cases[0][2]), "a filter as a context manager")
    edge.close()
    try:
        edge.match(cases[0][2])
        check(False, "a closed filter matched")
    except ValueError:
        pass
    # A copy shares the filter, closed included.
    edge = runtime.CdrFilter(edge_cft)
    twin = copy.copy(edge)
    edge.close()
    try:
        twin.match(cases[0][2])
        check(False, "a copy of a closed filter matched")
    except ValueError:
        pass
    twin.close()
    # A filter collected unclosed stops counting as a reader.
    runtime.CdrFilter(edge_cft)
    gc.collect()
    # Closing while another thread matches: its running match finishes, and
    # its next is refused. The generated getter takes the GIL in each match,
    # which lets the close in.
    generated_cft = dp.create_contentfilteredtopic("BenchFilterEdgesGenerated", edge_topic, EXPRESSION, [])
    busy = runtime.CdrFilter(generated_cft)
    started = threading.Event()
    outcome = []

    def spin() -> None:
        try:
            while True:
                busy.match(cases[0][2])
                started.set()
        except ValueError:
            outcome.append("refused")

    worker = threading.Thread(target=spin)
    worker.start()
    check(started.wait(10), "the matching thread started")
    busy.close()
    worker.join(10)
    check(not worker.is_alive() and outcome == ["refused"], "a close while matching refuses the next match")
    check(dp.delete_contentfilteredtopic(generated_cft) == DDS.RETCODE_OK, "delete a ContentFilteredTopic closed while matching")
    check(dp.delete_contentfilteredtopic(edge_cft) == DDS.RETCODE_OK, "delete a ContentFilteredTopic whose filter is closed")
    try:
        runtime.CdrFilter(edge_cft)
        check(False, "a deleted ContentFilteredTopic's filter was created")
    except ValueError:
        pass

    for row in filters:
        for f in row:
            f.close()
    for f in checked:
        f.close()
    check(dp.delete_contained_entities() == DDS.RETCODE_OK, "delete_contained_entities")
    check(factory.delete_participant(dp) == DDS.RETCODE_OK, "delete_participant")
    return 0


if __name__ == "__main__":
    sys.exit(main())
