# Zenzen DDS — Running the Test Suite

## Quick start

```sh
zig build test           # deterministic unit and integration tests
zig build test-tsan      # same tests under ThreadSanitizer
zig build test-fuzz      # compile-check fuzz targets; corpus regression runs in zig build test
python3 scripts/check_test_sleeps.py
python3 scripts/run_deterministic_matrix.py
```

## What `zig build test` covers

**Tier 1 — unit tests:**
- RTPS message parser + builder (all submessage types, endianness, edge cases)
- History cache (KEEP_LAST eviction, KEEP_ALL growth, depth boundary cases)
- `StatefulWriter` state machine (AckNack cases, Heartbeat emission)
- `StatefulReader` state machine (Heartbeat handling, out-of-order DATA, GAP, duplicate SN)
- Model tests for presentation/coherent writer behavior, `StatefulReader`, and `StatefulWriter`
- DATA_FRAG fragmentation + reassembly
- SequenceNumber arithmetic (high/low word boundary rollover)
- QoS matching (all 22 policies, compatible + incompatible combinations)
- Config resolution (generic TOML value-tree parsing in `toml.zig`; `resolveParticipantConfig[From]`/`resolveProcessConfig[From]` in `resolve.zig`; process-wide singleton state in `process.zig`)
- Time utilities

**Tier 2 — in-process DCPS tests (IntraProcessDelivery):**
- DCPS loopback: BEST_EFFORT and RELIABLE, KEEP_LAST/KEEP_ALL
- Instance lifecycle: ALIVE → DISPOSED → resurrected → UNREGISTERED
- `read()` / `take()` with all state filter combinations
- `WaitSet` + `ReadCondition` + `StatusCondition` + `GuardCondition` + `QueryCondition` lifecycle/state-mask triggering
- `on_publication_matched` / `on_subscription_matched` callbacks
- `ContentFilteredTopic` delivery-time filtering and `QueryCondition` read/take filtering
- RESOURCE_LIMITS enforcement
- QoS runtime enforcement (OWNERSHIP, DEADLINE, LATENCY_BUDGET, PARTITION, DURABILITY, TIME_BASED_FILTER, LIFESPAN, LIVELINESS)
- `LivelinessChangedStatus` / `on_liveliness_changed` (reader-side per-writer lease expiry via ManualClock)
- `SampleLostStatus` / `on_sample_lost`; `SampleRejectedStatus` / `on_sample_rejected`
- Fuzz corpus regression (RTPS parser, PL-CDR deserializer)

**Mock transport tests (in Tier 2 binary):**
- SPDP: announcement, discovery, lease expiry, rejoin
- SEDP: endpoint announcement, QoS matching, proxy lifecycle
- RTPS reliability: inject DATA → advance clock → Heartbeat → NACK → verify retransmit
- Packet loss, reorder, partition/rejoin scenarios

## Coverage

CI collects coverage from `zig build emit-tests-llvm -Doptimize=Debug`, using the
same LLVM/baseline-CPU test binaries as Valgrind in `zig-out/tests-llvm/`.
Zig 0.17's default x86 backend still emits debug information that stock libdw
misparses; LLVM allows kcov to use Ubuntu 24.04's unpatched elfutils. Only
unmodified kcov is built and cached, because Ubuntu 24.04 has no kcov package.

The coverage job fails on missing test binaries, collector/test failures, empty
coverage data, and upload errors. It preserves the report artifact on failure
for diagnosis. See [the CI workflow](../.github/workflows/ci.yml) for tool setup
and collection commands. This covers the default emitted suite; optional
features require their corresponding enabled tests as well.

## ThreadSanitizer

```sh
zig build test-tsan
```

Runs the full Tier 1 + Tier 2 suite with TSan enabled. Catches data races in receive
threads, SPDP/SEDP callbacks, and any shared state accessed without the mutex.

## Fuzz harnesses

```sh
zig build test-fuzz      # compile-check fuzz targets (fast; no installed fuzz binary)
```

Fuzz targets are in `test/fuzz/`:
- `fuzz_rtps_parser.zig` — arbitrary bytes to RTPS message parser; assert no crash/UB/overrun
- `fuzz_plcdr.zig` — arbitrary bytes to PL-CDR/PID deserializer (SPDP/SEDP)

Corpus directories live under `test/fuzz/corpus/`. Add minimized RTPS packets to
`rtps_parser/` and minimized SPDP/SEDP ParameterList payloads to `plcdr/` when fuzzing,
interop debugging, or code review finds an input that should become a permanent regression.

To run the fuzzer directly (requires LLVM's libFuzzer), build the fuzz source as an object
and link it with `clang -fsanitize=fuzzer,address`. The exact commands are documented in
the comments at the top of each fuzz source file.

There is intentionally no `zig build test-fuzz-bin` step today; `zig build test-fuzz`
compile-checks the fuzz targets but does not install runnable fuzz executables.

## Deterministic test guardrails

Model/unit tests should not add wall-clock sleeps. `scripts/check_test_sleeps.py`
rejects new sleep calls in deterministic test areas and enforces exact audited
counts for the remaining socket/full-stack tests that still depend on receive
threads, SPDP timer ticks, or cross-thread WaitSet wakeups.

For a local pre-push pass, run:

```sh
python3 scripts/run_deterministic_matrix.py
```

That wrapper runs formatting, sleep guardrails, Debug tests, the feature-minimal
configuration, ReleaseSafe tests, and fuzz harness compile-checks. Use
`--include-tsan` to add ThreadSanitizer locally. If Zig is not on `PATH`, set
`ZIG=/path/to/zig`.

CI runs the same deterministic Linux variants, plus ThreadSanitizer:

```sh
zig build test -Dipv6=false -Dinterface-monitor=false
zig build test -Doptimize=ReleaseSafe
zig build test-tsan
```

## Live interop tests

CI gates the dds-rtps `shape_main` matrix against pinned Cyclone DDS, FastDDS,
OpenDDS, and RTI Connext binaries in both publish and subscribe directions, including
ThreadSanitizer runs for the Zenzen DDS side.

The old local `zig build interop-test-*` targets were removed because the CI matrix
has broader vendor and scenario coverage. When CI or code review finds an interop
edge case, minimize it into a vendor-free regression under `test/fuzz/corpus/`,
`test/rtps/*_model_test.zig`, `test/dcps/*_model_test.zig`, or
`test/interop_regressions/README.md` as appropriate.

## Failure diagnostics for the examples and integration tiers

The process harness (`examples/_common.py`) writes a `<name>.log.meta` file beside each
process log in `.smoke-logs/`, with the command, PID, start and stop times (UTC) and exit
status. With `ZZDDS_TEST_LOG_STUCK_STACKS=1`, a process that is still running when the
harness's `wait()` has run out of time gets every thread's stack printed to stderr (gdb,
lldb on macOS or `ZZDDS_TEST_DEBUGGER`, `jstack` for Java) before it is killed. On Linux
the debugger needs `kernel.yama.ptrace_scope=0`.

The TSAN examples job enables the same stack dumps in
`examples/scripts/run_tsan_pubsub_pair.py`. Each process gets its own timeout.
The subscriber wait starts after the publisher finishes. A debugger can take up
to 60 additional seconds per timeout. Look for `Begin stuck stacks` in the job log.

`scripts/ci_net_diagnostics.py start|stop <dir>` records network snapshots, an
`ip -ts monitor` change log and (with tcpdump and passwordless sudo) a UDP packet capture
around a run. CI does both for the examples and integration jobs and uploads the results
as a `diagnostics-*` artifact when a job fails.

## Test design philosophy

See `docs/design/testing-strategy.md` for the tier model, clock abstraction rationale,
and notes on what we are *not* building (spec conformance harness, network simulation,
formal verification).

## Standalone broker processes

Run the Linux CI scenario from the repository root on a POSIX host.

```sh
zig build broker
(cd examples/zig/shape && zig build -Dlog-level=info)
python3 integration-tests/interop/broker_process_test.py
```

Each initial delivery case starts a [broker](discovery-broker.md) on loopback. A client with
a different domain tag must fail the readiness check before creating a reader.
Two independent Shape processes with the correct tag must then match and
deliver a valid sample with peer discovery disabled. The test checks clean
SIGINT shutdown and prints process logs on failure.

The broker listener and the direct data path are independent. Each row
runs with default UDP data, TCP data on `127.0.0.1`, and TCP data on `::1`.
Hosts without IPv6 loopback skip cases that require it.

| Scenario | Broker listeners | Cases |
| --- | --- | --- |
| Initial delivery and tag rejection | UDP and TCP over IPv4 and IPv6 | 12 |
| Broker-only restart | UDP and TCP over IPv4 | 6 |
| Hybrid continuity | UDP and TCP over IPv4 | 6 |

Two additional cases force IPv6-only UDP data with IPv6 broker listeners.
UDP discovery can contact a broker at `::1`, but the UDP transport excludes
that address from peer advertisements. On a host with a usable non-loopback
global or unique-local IPv6 address, run them with

```sh
ZZDDS_TEST_UDP6=1 python3 integration-tests/interop/broker_process_test.py Udp6Data
```

The restart cases stop the broker during active publication and start a fresh broker on the same
address without restarting either Shape process. The publisher increments
the shape size on every write. The subscriber must receive new values after
shutdown and after recovery, so a queued sample cannot prove delivery.

- **Broker only** — both clients must lose their sessions and unmatch after
  freshness expires. The publisher keeps writing while unmatched. Both
  endpoints must match a second time after the broker returns.
- **Hybrid** — the clients also exchange direct unicast SPDP/SEDP using
  participant IDs 0 and 1 on domain 57. Both must remain matched and deliver
  new samples beyond a full participant lease with the broker down. The
  cumulative match count must stay at one through reconnection.

Run a single case by appending, for example,
`Tcp6Data.test_tcp_hybrid_continuity` to the Python command. This case uses
a TCP/IPv4 broker and TCP/IPv6 application data.

### Physical LAN validation

After #339, a manual zzest 0.2.0 campaign ran 17 discovery cases and
12 restart cases. The discovery runs included a five-host deployment
with Linux and Windows PCs and two ARM64 Raspberry Pis. The standalone
broker ran on Linux. Tests used UDP or TCP broker connections, hybrid
discovery with a TCP broker, and native discovery for comparison.
The data probe used UDP. These results predate the subsequent idle
heartbeat changes and cover neither sustained churn nor WAN operation.

The [CI workflow](../.github/workflows/ci.yml) runs zzest acceptance
scenarios with a released controller and node, building the worker and
broker against the candidate zzdds tree. This is separate from both
the manual LAN runs and the namespace tests below.

### Separate network stacks on Linux

The same CI job runs the standalone broker and each Shape client in separate
Linux network namespaces. Build both binaries as above, then run

```sh
unshare --user --map-root-user --net python3 integration-tests/interop/broker_netns_test.py
```

This requires Python 3.12 or newer, util-linux (`unshare`, `nsenter`), iproute2,
and kernel support for unprivileged user and network namespaces, veth pairs,
bridges and IPv6. The process has root privileges inside its new user namespace
only. On hosted Ubuntu, CI uses `sudo` for namespace setup and maps the
runner's host UID and GID to root inside the namespace. The test creates
no named namespaces or routes on the host. Errors
creating the topology fail the run.

Each process has its own loopback interface, routing table and socket ports.
A fourth namespace bridges the three virtual Ethernet interfaces on one LAN.

| Role | IPv4 | IPv6 |
| --- | --- | --- |
| Broker | `192.0.2.1` | `fd57::1` |
| Subscriber | `192.0.2.2` | `fd57::2` |
| Publisher | `192.0.2.3` | `fd57::3` |

All 26 cases above run here, including IPv6-only UDP without an opt-in:
the virtual LAN supplies the required addresses. Hybrid clients use each
other's IPv4 addresses for unicast SPDP seeds.

Four additional cases detach the broker's port from the bridge and reattach
it while all three processes stay up. Both broker protocols run with default
UDP data in broker-only and hybrid modes. They must meet the same expiry,
continuity and recovery checks as a broker restart. Append `BrokerPartition`
to run only these four cases.

This checks communication between independent network stacks on one kernel.
Physical hosts, routed networks, NAT and firewall traversal remain untested
by this suite.

## Broker wire-format checks

`zig build test-design-models` checks the discovery-broker schema's identifier registry,
re-derives every independent wire vector from the specification's byte rules, and checks
that the codec the pinned zidl generates from the draft schema reproduces those vectors.
A dedicated `design-validation` CI job runs it; it is not part of `zig build test`.
`python3 scripts/check_design_specs.py` runs the registry and vector checks alone. See the
[broker wire-format evidence](design/probes/README.md).
