# Platform abstraction and constrained/freestanding profile

Requirements use the [shared convention](concurrency-broker-status.md#requirement-convention).
This document defines the platform primitive contract inside `zzdds` so the shared runtime,
RTPS protocol, discovery, and DCPS core compile and run cleanly on constrained and
freestanding 32-bit targets without pulling in POSIX, libc, OS threads, 64-bit hardware
atomics, or desktop-sized stack/heap defaults.

Board and network-stack integration (progress backends, lwIP/Wi-Fi transports, multicast
filtering, and ISR-to-driver rings) lives in the companion
[MCU adapter contract](concurrency/mcu-adapter.md) and in external adapter repositories
(such as `zzdds-microzig`). `zzdds` must not take a build dependency on MicroZig or any
hardware vendor SDK.

<a id="baseline-and-patch-status"></a>
## Baseline and prior bring-up status

An earlier freestanding bring-up against base commit `af905366d76501fb207d9609b0c8c99aeab185df`
(18 modified files + `src/util/wide_value.zig`, preserved as commit
`ae53e3f4c54f267d8439be4e49ee9457cfea58a4` / tree `591c58a701699c78b8b856cbad1bad92e2eb0adf`,
currently referenced by `stash@{0}` *"Pico 2 W freestanding bring-up"* and exercised by
`zzdds-microzig/README.md`) proved two Pico 2 W (`thumb-freestanding-eabihf`, `ReleaseSmall`)
milestones on hardware:

* **Two in-process typed DDS participants** (`MemoryTransport` + `DirectDiscovery`, `ProbeSample`):
  295,440 B flash (pre-USB), 2,512 B static RAM outside arena, **49,008 B** peak arena span
  (short exchange using a non-reclaiming `FixedBufferAllocator`; peak stack unmeasured).
* **Standalone CYW43 + lwIP UDP echo** (no `zzdds` linked): 320,764 B flash, 74,132 B static RAM.

Current `zzdds/main` (`2de8682`) does **not** include those changes. Every requirement in
this contract falls into one of three buckets:

| Area | Status vs. `main` (`2de8682`) | Notes |
| --- | --- | --- |
| `link_libc = false`, `single_threaded = true` on freestanding | **Proven in `stash@{0}`** — needs forward port | `build.zig:600` currently forces `link_libc = true`. |
| `CooperativeMutex`, `CooperativeCondvar`, `WideValue(T)` | **Proven in `stash@{0}`** — needs forward port & hardening | Must audit new 64-bit atomics added since `af90536` (26 total on `main`) and add `cmpxchgStrong`. |
| C-ABI export gating, `nil_allocator`, `listener_identity` allocator | **Proven in `stash@{0}`** — needs forward port | Add lifecycle/re-init contract and 1-stripe collapse on single-threaded builds. |
| Freestanding clock hook (`configureFreestandingClocks`) | **Proven in `stash@{0}`** — needs forward port & interop check | Must emit RTPS `INFO_TS` invalidate flag when wall clock is absent. |
| Parent-pointer `@alignCast(@fieldParentPtr(...))` (`core.zig`, `participant.zig`) | **Proven in `stash@{0}`** — needs forward port & CI regression guard | Required on 32-bit ARM targets. |
| POSIX-free `IoVec` (`transport/interface.zig`) & `SourceHandle` (`runtime/backend.zig`) | **Open** | Required for `SpdpSedpDiscovery` + custom UDP transport on freestanding. |
| Mandatory hardware entropy hook (`guid_gen.zig`) | **Open** | Must fail visibly on networked freestanding builds if unconfigured. |
| `MessageBuilder` overflow tracking + constrained `SCRATCH_SIZE` / `MAX_IOVECS` | **Open** | `ScratchWriter` currently drops bytes silently on overflow. |
| Eliminating 64 KiB `sendGather` stack fallback & configurable RAM/entity bounds | **Open** | Includes separate entity-count caps and reclaiming bounded allocator. |
| `factory.zig` unicast-only gate + `reader_sm.zig` `handleHeartbeatFrag` guard | **Open** | Needed for unicast SPDP bring-up and clean best-effort handling. |
| Linked freestanding ELF CI gate (`thumb-freestanding-eabihf` & `riscv32-freestanding`) | **Open** | Must link representative participant + SPDP/SEDP + `DATA_FRAG` path. |
| Native SPDP/SEDP over Wi-Fi, fragmented camera publishing, measured peak stack | **Open** | Validated in `zzdds-microzig` / `zzdds-pico-camera-demo`. |

<a id="goals-and-scope"></a>
## Goals and scope

* **Zero vendor coupling in `zzdds`**: `zzdds` remains a pure-Zig DDS/RTPS core. Platform
  adapters implement its contracts out-of-tree.
* **Three explicit platform tiers**: support hosted OSes today, single-driver cooperative
  freestanding MCUs immediately (RP2350 Cortex-M33 / MicroZig), and preserve a clean seam
  for future multi-threaded 32-bit RTOSes (e.g., Pico C SDK + FreeRTOS or RISC-V ESP-IDF)
  without redesigning protocol or DCPS code.
* **Linked freestanding CI gates**: cross-link representative freestanding ELFs for
  `thumb-freestanding-eabihf` and `riscv32-freestanding` on `main`.
* **Bounded stack, RAM, and steady-state churn**: eliminate desktop stack spikes, bound
  both byte queues and entity/discovery metadata tables, and require reclaiming bounded
  allocation for long-running firmware.
* **Preserved semantics**: single-thread specialization may simplify synchronization, but
  must retain generation fencing, loans, reentrancy guards, queued admission, pins, and
  asynchronous completion ownership
  ([cooperative measurement profile](concurrency/architecture.md#cooperative-measurement-profile)).

Out of scope for this contract:

* Network stack drivers (lwIP, CYW43, ESP-IDF Wi-Fi) — covered by [mcu-adapter.md](concurrency/mcu-adapter.md).
* C ABI / foreign language bindings on freestanding — freestanding targets native Zig
  callers and `zidl` pure-Zig generated wrappers.
* Out-of-tree compiler forks (such as Xtensa LLVM for ESP32-S3); all CI-enforced targets
  must build with stock upstream Zig (`0.17.1+`).

<a id="platform-tiers"></a>
## Platform tiers

| Tier | Target / Build Profile | Threading Model | Synchronization | 64-bit Atomics | Allocators & Libc |
| --- | --- | --- | --- | --- | --- |
| **1. Hosted OS** | Linux, macOS, Windows | Multi-threaded (hosted workers or manual) | `pthread` / Win32 `SRWLOCK` & `CONDITION_VARIABLE` | Native `std.atomic.Value(T)` | Libc linked; `smp_allocator` / `c_allocator` allowed for hosted/C-ABI paths |
| **2. Single-driver freestanding** *(initial MCU target)* | `os.tag == .freestanding` + `single_threaded == true` (`thumb-freestanding-eabihf`, `riscv32-freestanding`) | One cooperative driver thread; ISRs and other cores never enter DDS | `CooperativeMutex` (recursive-lock panic) & `CooperativeCondvar` (blocking-wait panic) | Plain `T` via `WideValue(T)` (requires `single_threaded`) | `link_libc = false`; caller-provided reclaiming bounded allocator; zero OS allocators |
| **3. Multi-threaded 32-bit RTOS** *(deferred future seam)* | Freestanding or RTOS with `single_threaded == false` (FreeRTOS on RP2350 or RISC-V ESP32) | Multiple RTOS tasks may call DDS | Pluggable RTOS mutex & condvar/semaphore hooks | Critical-section / lock-guarded `Atomic64(T)` (or 32-bit `listener_box` state) | Optional vendor/newlib libc; caller-provided allocator |

Tier 2 is the immediate implementation target. Tier 3 is deferred, but every primitive
abstraction introduced for Tier 2 must cleanly accommodate Tier 3 without breaking call
sites.

<a id="platform-primitive-contract"></a>
## Platform primitive contract

<a id="synchronization-and-condvar-inventory"></a>
### 1. Synchronization and reachable `Condvar` inventory (`src/util/mutex.zig`, `src/util/condvar.zig`)

* **Hosted (Tier 1)**: unchanged `PosixMutex`/`WindowsMutex` and `PosixCondvar`/`WindowsCondvar`.
* **Single-driver freestanding (Tier 2)**:
  * `CooperativeMutex` tracks `locked: bool`. `lock()` panics on recursive lock; `tryLock()`
    returns `false` when locked; `unlock()` clears the flag.
  * `CooperativeCondvar`: `signal()`/`broadcast()` are no-ops; `wait()`/`timedWaitNs()`
    panic because no second thread exists to signal them.

Before relying on `CooperativeCondvar` panicking on blocking waits, every production
`Condvar` wait in `zzdds/src/` must be accounted for on Tier 2 manual runtimes:

| Site | Reachable on Tier 2 Manual Runtime? | Required Behavior |
| --- | --- | --- |
| `src/rtps/writer_sm.zig:1204` (`admitWrite` reliable blocking) | Routed through `rt.helpUntil(...)` at line 1188 whenever `rt.helpsHere()` is true (always true on `.manual` runtime) | Never reaches `ack_cond`; advances runtime until ack or finite `max_blocking_time` timeout. |
| `src/protocol/waiter.zig:121,129` (`wait_for_acknowledgments`, `wait_for_historical_data`, `unregisterAllForDelete`, `discovery_status.wait`) | Routed through `rt.helpUntil(...)` at line 110 whenever `rt.helpsHere()` is true | Never reaches `self.cond`; runs internal turns until settled or deadline. |
| `src/dcps/waitset.zig:599,606` (`WaitSet.wait`) | Uses `r.helpUntil(...)` at line 579 when attached to an entity on a manual runtime; **REACHABLE for a guard-only `WaitSet`** (no DDS entities attached, so `helping == null` on freestanding) | A zero-duration wait (`sec == 0, nanosec == 0`) polls attached guards immediately and returns `RETCODE_OK` or `RETCODE_TIMEOUT`. For **any positive timeout** (finite or infinite) on a guard-only `WaitSet` on Tier 2, return **`RETCODE_UNSUPPORTED`** rather than calling `cv_cond.wait` (panic) or returning immediate `RETCODE_TIMEOUT` (which violates positive-duration semantics and can induce busy-spin loops in callers). |
| `src/runtime/close_latch.zig:44` (`CloseLatch.close`) | Only waits when another thread is concurrently running a turn | Never waits on single-driver Tier 2 (closing from inside a turn defers via `finishWith`). |
| `src/dcps/listener_lane.zig:239,476` & `src/util/listener_box.zig:350` | Only wait when another thread holds active callback `inflight`/`uses > 0` | Never wait on single-driver Tier 2 (reentrant delete from inside a callback defers). |
| `src/transport/{udp,tcp,shmem}/*`, `src/broker/discovery_status.zig:174`, `src/util/time.zig:387` (`ManualClock`) | Hosted transports / test clock | Excluded from Tier 2 freestanding firmware builds. |

* **Regression test**: exercise reliable write backpressure with finite `max_blocking_time`,
  writer delete with unacked instances (`unregisterAllForDelete`), and guard-only `WaitSet.wait`
  on a manual runtime to prove zero condvar waits are reached.

<a id="wide-atomics"></a>
### 2. 64-bit atomics (`src/util/wide_value.zig`)

Audit of `zzdds/src/` (`2de8682`) identifies **26 production 64-bit atomic sites** (`13 u64`,
`12 i64`, `1 proto.SequenceNumber`):

* **Core hot path (12 sites)**: `util/listener_box.zig:221` (packed `u64` state), `dcps/writer.zig`
  (`last_sn`, `deadline_ns`, `last_write_ns`, `liveliness_last_ns`, `wlp_last_assert_ns`),
  `dcps/reader.zig` (`deadline_ns`, `tbf_ns`, `autopurge_nowriter_ns`, `autopurge_disposed_ns`,
  `last_received_ns`), `dcps/participant.zig:1267` (`ingress_drops`).
* **Subsystem / cold / diagnostic (14 sites)**: `util/listener_box.zig` failure counters (3),
  `discovery/spdp.zig` (`fast_announce_until_ns`), `discovery/origin.zig` (`Clock.last`),
  `transport/queued_receive.zig` (`drops`), `transport/{udp,tcp}.zig` (`sends_would_block`),
  `transport/lossy.zig` (3), `trace.zig` (`AsyncRingSink.dropped`), `typesupport/library.zig`
  (`next_generation`), `util/time.zig` (`ManualClock.ns`).

**Requirements:**

* Wrap all 26 production 64-bit atomic sites in `WideValue(T)` (`init`, `load`, `store`,
  `fetchAdd`, `fetchSub`, `fetchOr`, `cmpxchgWeak`, `cmpxchgStrong`).
* Tier 1: aliases `std.atomic.Value(T)` with zero overhead.
* Tier 2 (`os.tag == .freestanding and builtin.single_threaded`): lowers to plain `T`.
* Tier 3 (`os.tag == .freestanding and !builtin.single_threaded`): must `@compileError`
  until a critical-section or lock-guarded implementation is provided; never silently
  lower to non-atomic `T`.

<a id="posix-free-core-types"></a>
### 3. POSIX-free core contract types

* **`IoVec` (`src/transport/interface.zig:441`)**: alias `std.posix.iovec_const` on POSIX
  hosted targets; on freestanding define `pub const IoVec = extern struct { base: [*]const u8, len: usize };`.
* **`SourceHandle` (`src/runtime/backend.zig:26`)**: define
  `pub const SourceHandle = if (poll_backend.supported) std.posix.socket_t else usize;` so
  `runtime/backend.zig` compiles cleanly on freestanding.
* **Parent-pointer alignment**: retain `@alignCast(@fieldParentPtr(...))` in `runtime/core.zig`
  and `dcps/participant.zig` and verify via the 32-bit ARM freestanding link check.

<a id="global-hooks-lifecycle-time-and-identity"></a>
### 4. Global platform hooks, lifecycle, time, and identity semantics

Freestanding builds configure three process-wide platform hooks before creating any DDS
factory or participant:

1. **Monotonic and optional wall clock (`src/util/time.zig`)**:
   `configureFreestandingClocks(timer: Clock, wall: ?Clock) void`
2. **Hardware entropy (`src/util/guid_gen.zig`)**:
   `configureFreestandingEntropy(fill: *const fn (buf: []u8) void) void`
3. **Listener identity allocator (`src/util/listener_identity.zig`)**:
   `configureFreestandingAllocator(alloc: std.mem.Allocator) void`

#### Installation and lifetime contract
* **Install once before first factory/runtime use**: all three hooks (and the backing
  contexts/allocators they reference) must outlive every `Runtime`, `DomainParticipantFactory`,
  `DomainParticipant`, `WaitSet`, and entity created against them.
* **Across factory teardown and recreation**:
  * Destroying a factory or participant does **not** clear the installed platform hooks;
    a subsequent factory created in the same process/boot reuses them.
  * Re-configuring a hook is permitted **only while zero active factories/participants/
    listener identities exist** (debug/runtime assert if `listener_identity.global` still
    holds live entries when swapping its allocator).
  * Provide an explicit `resetFreestandingForTest()` (or guard in `configure*`) so host
    tests and reconnect/recreation tests can verify clean teardown with zero leaked
    listener-identity entries.

#### Explicit time semantics (no-RTC path)
* `monotonicNs()`, `boottimeNs()`, `nanoTimestamp()`, and `sleepNs()` delegate to the
  configured monotonic `timer` clock on freestanding (panicking if unconfigured).
* When `wall == null`:
  * `Time.now()` returns `Time.invalid` (`sec = -1, nanosec = 0xFFFF_FFFF`).
  * `RtpsTimestamp.fromTime(Time.invalid)` must return `RtpsTimestamp.invalid` (`seconds = 0xFFFF_FFFF, fraction = 0xFFFF_FFFF`)
    instead of panicking on `@intCast(t.sec)`.
  * `MessageBuilder.addInfoTs(ts)` must check `if (ts.isInvalid()) return self.addInfoTsInvalidate();`,
    emitting a standard **RTPS 2.5 §9.4.5.9 `INFO_TS` submessage with `InvalidateFlag` (`I = 0x02`)
    and 0 timestamp bytes** rather than encoding `0xFFFF_FFFF:0xFFFF_FFFF` as a normal timestamp.
  * **Interop requirement**: add a hosted unit + peer interop test verifying that a writer
    with `wall == null` emits `INFO_TS(I=1)` and that a Linux `zzdds` reader decodes the
    sample with `SampleInfo.source_timestamp == Time.invalid` without error.

#### Explicit entropy and GUID identity semantics
* On freestanding, `guid_gen.monoNs()` delegates to `time.monotonicNs()` (not a hardcoded
  constant), and `tryOsEntropy(buf)` invokes the installed `EntropyFn`.
* **Network deployment failure rule**: When a freestanding participant uses `.spec_random`
  or `.fully_random` (the defaults for networked SPDP/SEDP), `tryOsEntropy` **must** be
  configured with fast, initialized hardware entropy (e.g., RP2350 TRNG mixed with Wi-Fi
  MAC) before participant creation. If unconfigured, participant creation must **fail
  explicitly** (returning `nil_participant` / `error.EntropyUnconfigured`), never silently
  falling back to a deterministic constant seed that causes cross-board GUID collisions on
  the LAN.
* Local single-board in-process probes that intentionally run without hardware entropy
  must explicitly opt into `.host_based` (or install a test entropy hook).

<a id="module-isolation-and-allocators"></a>
### 5. Module isolation, libc, and reclaiming bounded allocation

| Subsystem | Current Coupling | Required Freestanding Behavior |
| --- | --- | --- |
| `build.zig` | `link_libc = true` unconditionally (`build.zig:600`) | `link_libc = !freestanding`; `single_threaded = true` for Tier 2. |
| `src/root.zig` | Unconditional `comptime { _ = c_abi.*; }` (`root.zig:89-97`) | Gate behind `builtin.os.tag != .freestanding` (and `-Dc-abi=false`). |
| `src/c_abi/extensions.zig` & `src/dcps/nil.zig` | `@export` C symbols + `std.heap.c_allocator` | Suppress C exports on freestanding; `nil_allocator = Allocator.failing`; return `RETCODE_UNSUPPORTED` for libc-owned output APIs. |
| `src/util/listener_identity.zig` | 64 mutex stripes + `smp_allocator` | Collapse `STRIPE_COUNT` to `1` on `single_threaded`; default allocator `Allocator.failing` until `configureFreestandingAllocator` is called. |
| `src/dcps/factory.zig` | `runtime/default_registry.zig` (`OwnedRuntime` → `std.Io.Threaded`, `PollBackend`, `smp_allocator`) | Require an explicit `.manual` runtime (`factory.selectRuntime(rt)`) on freestanding; never touch `default_registry.global`. |
| `src/dcps/participant.zig` | `tcp.zig`, `shmem/transport.zig`, `broker/*`, `c_abi/extensions.zig` | Reject `tcp.enabled` and `shmem.enabled` cleanly without compiling POSIX/shmem code; keep broker wire/state POSIX-free or gated when unused. |
| `zidl` generated wrappers | `zidl-cdr` is freestanding-clean; `zidl-bindings/entity_box.zig:177` uses `page_allocator` | Generate with `--generate-zzdds-wrappers --no-typeobject-support` (no `--zig-generate-c-api`); do not export `zzdds_handle_retire`. |

#### Reclaiming bounded allocator requirement (steady-state churn)
The initial Nov 2026 Pico 2 W probe used `std.heap.FixedBufferAllocator` (a bump
allocator that only reclaims the last allocation in LIFO order). That works for a short
2-sample probe, **not** for long-running camera publishing or repeated subscriber
connect/disconnect churn, where variable-size serialized frames, `QueuedReceive` copies,
and discovery records are allocated and freed out of order.

* Long-running MCU firmware **must** back `zzdds` with a **reclaiming bounded allocator**
  operating over a fixed static SRAM region (e.g., a fixed-buffer free-list / segregated-pool
  / TLSF allocator with high-water and fragmentation counters), or prove that every
  steady-state allocation is served from recycled fixed-size pools.
* Steady-state soak tests must verify bounded allocated bytes and zero monotonic heap
  drift across sustained frame publishing and repeated peer connect/disconnect cycles.

<a id="tls-and-single-driver-rule"></a>
### 6. Thread-local storage and single-driver rule

All 12 production `threadlocal` variables (`runtime/core.zig`, `poll_backend.zig`,
`dcps/listener_lane.zig`, `util/listener_box.zig`, `transport/{udp,tcp}.zig`) lower to
ordinary globals under `single_threaded = true`. On Tier 2, ISRs and secondary cores must
never call DDS APIs; all cross-context handoff goes through the adapter's interrupt-safe
ring and `ProgressBackend.wake()`.

<a id="constrained-memory-stack-and-entity-limits"></a>
## Constrained stack, byte, and entity limits

<a id="message-builder-overflow-and-stack"></a>
### 1. Stack hazards and `MessageBuilder` overflow contract

| Site | Current Hosted Size | Constrained Requirement |
| --- | ---: | --- |
| `src/transport/interface.zig:709` (`sendGather` fallback) | **65,536 B** on stack | Configurable `max_flattened_send` (`2048` B on constrained profile) or error if `vtable.send_gather == null`; MCU transports **must** implement `send_gather`. |
| `src/rtps/message/builder.zig:38-44` (`MessageBuilder`) | **~7–8 KiB** (`SCRATCH_SIZE = 6144` + `[128]IoVec`) | Build-configurable `rtps_scratch_size` (`1536` B constrained, `6144` B hosted) and `rtps_max_iovecs` (`32` constrained, `128` hosted). |
| `src/discovery/direct.zig:205-209` | 3×`[64]` snapshot arrays | Reduce snapshot batch size on constrained builds. |

**Mandatory `MessageBuilder` overflow contract (must land before shrinking `SCRATCH_SIZE` / `MAX_IOVECS`):**
* Today `ScratchWriter.write*` (`src/rtps/message/builder.zig:72-101`) **silently drops bytes**
  when `reserve()` returns `null`, and `pushIov` must likewise never silently drop an iovec.
* Add explicit `overflowed: bool = false` tracking to `ScratchWriter` and `MessageBuilder`
  (set whenever `reserve()` fails or `iov_count == MAX_IOVECS`).
* Callers (`writer_sm.zig`, `reader_sm.zig`, `sedp.zig`, `protocol_adapters.zig`) must check
  `if (builder.hasOverflowed())` before calling `sendGather`, refuse to emit a truncated/corrupt
  RTPS packet, increment an overflow diagnostic counter, and log/return `error.MessageTooLarge`.
* **Discovery packet sizing note:** SPDP and SEDP announcements carry participant/endpoint
  parameter lists (locators, topic/type names, QoS) that do **not** follow user
  `rtps.fragment_size`. Hosted constrained-profile tests must explicitly validate worst-case
  SPDP/SEDP packets (long topic/type names, multiple locators, inline QoS, key hashes)
  against `rtps_scratch_size = 1536` and `rtps_max_iovecs = 32` to verify zero overflows
  in practice and clean failure if exceeded.

<a id="byte-and-entity-limits"></a>
### 2. Separate byte limits and entity/metadata count limits

Byte limits on ingress/reassembly alone do **not** bound RAM growth from discovery churn or
many remote peers. Constrained builds must configure **both** byte limits and entity-count
limits explicitly in `Config`:

#### Byte & queue limits
| Parameter | Current Default | Location | Constrained Target |
| --- | ---: | --- | --- |
| `rtps.fragment_size` | `16384` B | `config/schema.zig:101` | `1280` B |
| `rtps.reassembly_max_samples` | `16` | `config/schema.zig:110` | `1`–`2` |
| `rtps.reassembly_max_bytes` | `256 MiB` | `config/schema.zig:111` | `8 KiB` (publisher-only node) |
| `participant.unmatched_limits` | `16 MiB` / `256` writers (`const`) | `dcps/participant.zig:790` | Promote to `Config`: `8 KiB`, `4` writers, `4` samples/writer, `2` partials |
| `transport.ingress_byte_limit` | `4 MiB` (`const`) | `transport/queued_receive.zig:32` | Promote to `Config`: `12 KiB` (counted **separately** from adapter RX ring!) |
| `discovery.ingress_pending_limit` | `256` (`const`) | `discovery/combined.zig:107` | Promote to `Config`: `16`–`32` |

#### Discovery & endpoint metadata count limits (churn protection)
| Parameter | Current State | Constrained Requirement |
| --- | --- | --- |
| `discovery.max_remote_participants` | Unbounded (`AutoHashMap`) | Cap (e.g., `8`–`16` on MCU); reject/drop new remote SPDP announcements with diagnostic counter when full rather than exhausting SRAM. |
| `discovery.max_remote_endpoints` | Unbounded | Cap (e.g., `16`–`32` total remote writers/readers); ignore unmatched topics/types cleanly without retaining metadata. |
| `writer.max_matched_readers` / `reader.max_matched_writers` | Unbounded proxy maps in `writer_sm`/`reader_sm` | Cap (e.g., `4`–`8` matched proxies per endpoint on MCU) so per-proxy ACK/NACK/fragment bitmaps stay strictly bounded. |

<a id="core-bug-fixes"></a>
### 3. Companion core fixes (Phase 0)

1. **Unicast-only discovery gate (`src/dcps/factory.zig:278-295`)**: Lift `!plan.multicast`
   rejection when `plan.peer_discovery == true`; when `!plan.multicast`, skip `mc_locs` and
   skip the fallback port-`7400` bind in `spdp.zig:542`.
2. **Best-effort `HEARTBEAT_FRAG` guard (`src/rtps/reader_sm.zig:853-882`)**: Add
   `if (!self.reliable) return;` in `handleHeartbeatFrag` so best-effort readers never emit
   `NACK_FRAG`.

<a id="ci-and-validation"></a>
## Build options and linked CI gates

### Build options (`zzdds/build.zig`)
* Automatic defaults when `target.result.os.tag == .freestanding`:
  `link_libc = false`, `single_threaded = true`, `c_abi = false`, `wire_trace = false`,
  `interface_monitor = false`, `typesupport_library = false`, `resource_construction = false`,
  `rtps_scratch_size = 1536`, `rtps_max_iovecs = 32`, `max_flattened_send = 2048`.
* Explicit `-Dconstrained-profile=true` option so hosted Linux tests exercise the exact
  same stack/buffer/entity bounds under Debug, ReleaseSmall, and sanitizers.

### Linked freestanding ELF CI gate (`zig build check-freestanding`)
Compiling a single `.o` or lazy module import misses reachable hosted references and
unresolved symbols. CI must **link a complete freestanding ELF** for both:
* **`thumb-freestanding-eabihf` (`-mcpu=cortex_m33`)**
* **`riscv32-freestanding` (`-mcpu=generic_rv32+m+a+c`)**

The linked smoke firmware must exercise the **real demo path** end-to-end:
1. Explicit freestanding clock, entropy, and reclaiming bounded allocator installation.
2. Generated `zidl` typed wrappers (`--generate-zzdds-wrappers --no-typeobject-support`).
3. `SpdpSedpDiscovery` + stub `Transport` (with `send_gather`) + `DomainParticipantFactoryImpl` + `selectRuntime(&rt)`.
4. Topic, Publisher, Subscriber, DataWriter, DataReader creation.
5. Fragmented `DATA_FRAG` write + `rt.drive(...)` + clean teardown.

CI verification on the linked ELFs:
* Zero unresolved symbols (verified by final ELF link).
* Inspect symbol table / link map: zero `pthread_*`, `clock_gettime`, `nanosleep`,
  `std.Io.Threaded`, `smp_allocator`, `c_allocator`, `page_allocator`, and zero 64-bit
  atomic runtime helpers (`__atomic_load_8`, `__atomic_store_8`, `__atomic_fetch_add_8`,
  `__atomic_compare_exchange_8`, `__sync_*_8`).
* Hosted `-Dconstrained-profile=true` integration suite covering boundary-size payloads,
  long SPDP/SEDP topic/type/locator fields, inline QoS, `MessageBuilder` overflow detection,
  `INFO_TS(I=1)` no-RTC peer interop, guard-only `WaitSet.wait`, and reliable write
  backpressure under `max_blocking_time`.
