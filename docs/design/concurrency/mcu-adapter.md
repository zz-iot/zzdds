# Concurrency: MCU transport adapter

Requirements use the [shared convention](../concurrency-broker-status.md#requirement-convention).
This document specifies the **MCU adapter** introduced in
[transport-adapters.md](transport-adapters.md#adapter-model) and pairs with the
[platform abstraction contract](../platform-abstraction.md).

While [platform-abstraction.md](../platform-abstraction.md) governs how `zzdds` core
compiles and synchronizes without a hosted OS, this document defines how an external MCU
adapter repository (such as `zzdds-microzig`, and later RTOS/C-SDK adapters) connects a
board's timer, wakeup primitive, and embedded network stack to `zzdds`'s
`ProgressBackend`, `Clock`, and `Transport` interfaces.

<a id="packaging-and-factory-wiring"></a>
## Packaging and exact factory wiring

* **Out-of-tree adapter repositories**: Concrete MCU adapters live outside `zzdds`
  (starting with `zzdds-microzig`). `zzdds` must never depend on MicroZig, lwIP, CYW43,
  or vendor C SDKs.
* **Facade ergonomics**: `zzdds-microzig` exposes one adapter module re-exporting `zzdds`
  and wiring clock, entropy, allocator, `MicroZigProgressBackend`, and `LwipUdpTransport`
  so application repositories (`zzdds-pico-camera-demo`) do not duplicate glue.
* **Exact factory construction path**: `factory.selectRuntime(&rt)` only binds the manual
  `Runtime` — the external `Transport` and `Discovery` are passed explicitly at factory
  construction time:

  1. Install platform hooks (`configureFreestandingClocks`, `configureFreestandingEntropy`,
     `configureFreestandingAllocator`) and export `lwip_sys_now` / `lwip_rand`.
  2. Construct `adapter` owning `MicroZigProgressBackend` + `LwipUdpTransport`.
  3. Construct `rt = runtime.Runtime.init(clock, adapter.progressBackend(), .{ .mode = .manual })`.
  4. Construct `discovery = SpdpSedpDiscovery.init(alloc, adapter.transport(), domain_id, spdp_period_ms)`.
  5. Construct `factory = DomainParticipantFactoryImpl.init(alloc, adapter.transport(), discovery.toDiscovery(), .{}, .spec_random, .{})`.
  6. Call `try factory.selectRuntime(&rt)` before `createParticipantWithConfigOwned(...)`.

<a id="mcu-progress-backend-and-bounded-service"></a>
## MCU progress backend and bounded service pass

An MCU adapter implements the 5 required hooks of `runtime.ProgressBackend.Vtable`
(`src/runtime/backend.zig:49-89`) and leaves all 5 POSIX readiness hooks (`register`,
`unregister`, `arm_output`, `pause_input`, `resume_input`) set to `null`.

### Bounding the entire `service(budget)` pass

In MicroZig's `modules/network/src/root.zig:168`, `Interface.poll()` currently executes an
**unbounded `while (true)` loop** reading frames until the link driver reports empty. Under
sustained LAN/broadcast traffic, an unbounded `nic.poll()` starves the camera SPI state
machine, USB CDC console, and RTPS timers even if RX ring draining is budgeted!

**Requirements:**

1. **Bounded NIC poll**: The adapter must bound NIC ingress polling per `service(budget)`
   call (e.g., `nic.pollMax(max_nic_frames)` via a local MicroZig patch, or a proven
   hardware/driver upper bound on frames returned per poll), typically `max_nic_frames = 4..8`.
   Call `lwip.sys_check_timeouts()` (lwIP timers) once per service pass or at its periodic
   interval.
2. **Bounded ring drain**: After the bounded NIC poll returns (releasing lwIP's RX `pbuf`s),
   `service(budget)` drains at most `budget` slots from the adapter RX ring into matching
   `ReceiveHandler`s and delivers one-shot writable notifications if TX headroom recovered.
3. **Latency verification**: Measure the worst-case time gap between consecutive `rt.drive()`
   / camera / USB ticks under sustained LAN ingress load.

### Superloop driving (`drive(turns, 0)`) and sleep/wake rules

Look closely at `src/runtime/core.zig:1064` and `1095`:
* `Runtime.drive(max_turns, max_wait_ns)` discards `backend.service(...)`'s `ServiceResult`,
  so the application **cannot** infer from `DriveResult` alone whether the adapter's RX ring
  still has unread packets.
* `Runtime.serviceExternal(...)` requires explicit `attachExternal(...)` first (and disables
  `drive()`).

**Requirements:**

* **Initial superloop (recommended v1)**: Drive with **`rt.drive(max_turns, 0)`** (zero wait
  budget) on every superloop tick, polling board peripherals (camera SPI chunk, USB CDC,
  Wi-Fi rejoin state) between calls. If the app needs to know whether more RX packets are
  queued, query `adapter.hasPendingRx()` directly rather than relying on `DriveResult`.
* **Deferring low-power `wait()`**: Until an interrupt-driven NIC wake is verified, keep
  `max_wait_ns = 0` (`wait()` either returns immediately or short-sleeps <= 1 ms after
  checking the wake token). Before enabling real sleep in `wait(deadline_ns, token)`:
  * Define explicit NIC poll / lwIP timeout deadlines (`min(rt_deadline, next_nic_poll_ns, next_lwip_timeout_ns)`).
  * For ISR or core-1 wakeups, a bare `volatile` flag is **insufficient** due to lost-wake
    races between checking the flag and entering `WFE`/`WFI`. Require an interrupt-safe
    handshake: increment an atomic/critical-section-protected `wake_seq: u32` in `wake()`
    + `SEV`, disable interrupts (or mask the wake IRQ) while comparing `wake_seq == token`
    and checking ring emptiness right before `WFI`/`WFE`, then re-enable interrupts after wake.

<a id="callback-boundary-pbuf-chains-and-ring-ownership"></a>
## Callback boundary, `pbuf` chains, and packet ownership

MicroZig's `net.Udp` callback (`on_recv`) runs synchronously inside `nic.poll()` while lwIP
holds RX `pbuf`s, and invokes `on_recv` **once per `pbuf` segment** in a chain with
`RecvOptions{ .src, .last_fragment }`.

### 1. Zero re-entrancy
`on_recv` must **never** call `ReceiveHandler.on_receive`, enter `zzdds`, or call
`udp_sendto()`. It only writes into the adapter's static RX ring and calls `backend.wake()`.

### 2. Chained `pbuf` semantics (separate from MTU sizing)
Single-MTU UDP payloads (<= 1472 B) normally arrive in one `pbuf` (`last_fragment == true`),
but IP-fragmented packets or driver segmentation can still produce multi-`pbuf` chains.
An adapter must implement one of two explicit, deterministic modes:

* **Drop mode (recommended initial mode for Pico 2 W with `fragment_size = 1280`)**:
  * Track per-socket `dropping_chain: bool`.
  * On `!options.last_fragment`: set `dropping_chain = true` and return immediately (do not enqueue).
  * On `options.last_fragment`: if `dropping_chain` is true, clear `dropping_chain = false`,
    increment `rx_chained_drops` **once for the entire chain**, and return without enqueueing
    the tail segment!
* **Copy/reassembly mode (optional)**:
  * Accumulate segments into a single staging slot up to `MAX_SLOT_BYTES` across `!last_fragment`
    calls; if any segment overflows, switch to `dropping_chain = true`, discard through the
    tail, and count one `rx_oversize_drops`. Deliver **one** complete datagram on
    `last_fragment == true`.

### 3. `unlisten` invalidation & port reuse
When `unlisten(locator, handler)` detaches a handler from a port:
* Increment a per-port-slot `port_generation: u32` (stored in each RX ring slot at enqueue time).
* During `service()` ring drain, silently discard any queued slot whose `port_generation`
  does not match the port's current generation (or purge matching slots on `unlisten`).
* This guarantees a reused port never delivers stale pre-`unlisten` datagrams to a newly
  registered handler.

### 4. Distinct queue budgets (count BOTH!)
The adapter's static RX ring and `zzdds`'s `QueuedReceive` (`src/transport/queued_receive.zig`)
are **two separate queues with different ownership and lifetimes**:
* **Adapter RX ring** (e.g., `8 × 1500 B = 12 KiB` static SRAM): holds raw datagrams from
  `on_recv` inside `nic.poll()` until `service(budget)` delivers them to `ReceiveHandler`.
* **`zzdds` `QueuedReceive` ingress budget** (`transport.ingress_byte_limit`, e.g., `12 KiB`
  dynamic from the reclaiming arena): holds `alloc.dupe`'d copies from `ReceiveHandler`
  until the participant's runtime `Context` turn parses them.

A `12 KiB` `QueuedReceive` limit does **not** absorb or replace the `12 KiB` RX ring —
total worst-case RX memory is their **sum (`24 KiB`)**. Both boundaries must expose
separate `drops` and `high_water` counters for diagnostics.

<a id="tx-ownership-pcb-mapping-and-backpressure"></a>
## TX ownership, PCB mapping, and output backpressure

### Single-owner TX rule (no duplicate adapter TX queue)
Because `on_recv` never enters DDS, every RTPS transmit (`send` / `send_gather`) executes
from a runtime turn **outside `nic.poll()`**, after lwIP has already released RX `pbuf`s.

* **Direct `send_gather` into lwIP `pbuf`**:
  1. Sum `iov.len` across `iovecs`; return `error.MessageTooLarge` if `total > max_udp_payload`.
  2. Check TX `pbuf` headroom (see RX starvation guard below) and allocate one `pbuf` via
     `pbuf_alloc(PBUF_TRANSPORT, total, PBUF_POOL)`.
  3. Copy each `IoVec` sequentially with `pbuf_take_at(p, iov.base, iov.len, offset)`.
  4. Transmit with `udp_sendto(tx_pcb, p, &dst_ip, dst_port)` and immediately `pbuf_free(p)`.
* **No duplicate deferred-TX copy**: If `pbuf_alloc` returns `null` or `udp_sendto` returns
  `ERR_MEM`, `send_gather` returns **`.would_block`** — leaving retry ownership cleanly with
  RTPS (`StatefulWriter`), rather than buffering a second copy in an adapter TX queue!
* **PCB and source-port choice**:
  * Use one dedicated unbound-ephemeral (or port-0-bound) `tx_pcb` bound to `nic.netif`
    for outbound `send` / `send_gather`, **or** reuse the bound metatraffic/user unicast
    PCB when matching the source port (`open_channel` / `send_on_channel` pins the bound
    port's PCB so replies return to the listening port). Document the exact PCB count in
    the lwIP budget below.

### Writable notifications vs. RTPS recovery
Choose one explicit backpressure mode (and validate it under forced `PBUF_POOL` exhaustion):

* **Mode A (v1 — `notify_writable = null`)**: `send_gather` returns `.would_block` on
  `ERR_MEM`; `StatefulWriter` treats the fragment as unsent/lost and recovers cleanly via
  RTPS `HEARTBEAT_FRAG` / `NACK_FRAG` pacing. Simple, zero waiter state, and must be tested
  under forced allocation pressure.
* **Mode B (optional v2 — `notify_writable` / `cancel_writable` implemented)**:
  * Fixed-capacity waiter list (e.g., `MAX_WRITABLE_WAITERS = 4`), one-shot firing per
    registration, `cancel_writable` removes synchronously (no concurrent thread on Tier 2).
  * `service()` fires waiting `WritableWaiter.on_writable` entries once `nic.poll()` returns
    and free `pbuf`s exceed the TX reserve threshold, paced at most once per `service()` pass.

### Preventing TX bursts from starving RX (`PBUF_POOL` reserve)
In lwIP, RX (`Interface.poll()` allocates `PBUF_POOL`), TX (`udp_sendto` allocates
`PBUF_POOL`), and chained TX cloning in MicroZig's `c_netif_linkoutput`
(`modules/network/src/root.zig:128-130`, `pbuf_clone(..., PBUF_POOL, ...)`) all share one
`PBUF_POOL` (default `32 × 1540 B`). A `DATA_FRAG` burst can exhaust the pool so
`nic.poll()` fails with `OutOfMemory` and cannot receive `ACKNACK` / `NACK_FRAG`!

* **Required lwIP stats config & honest scope**: MicroZig's
  `modules/network/src/include/lwipopts.h:31-42` enables `LWIP_STATS = 1`, `MEMP_STATS = 1`,
  and `PBUF_STATS = 1`, exposing `lwip.lwip_stats.memp[lwip.MEMP_PBUF_POOL].avail` and
  `.used` (already used by `Interface.log_mem_stats()` in `modules/network/src/root.zig:214-216`).
  Assert these macros at comptime in `zzdds-microzig` (a local adapter-only TX counter
  cannot observe global pool occupancy from ARP, DHCP, ICMP, or RX and is **not** a valid
  substitute). Note that this precheck throttles allocations made by `LwipUdpTransport`'s
  own send path so DDS TX bursts cannot consume the last RX buffers; it does not reserve
  the pool against unrelated lwIP subsystems.
* **Reserve rule**: Before allocating TX `pbuf`s in `send_gather`, compute the worst-case
  number of `PBUF_POOL` buffers this send may require (`tx_pbufs_needed`, including `+1`
  or `ceil(total / pbuf_payload)` headroom if `c_netif_linkoutput` clones a chained buffer)
  and require `free_pbufs >= MIN_RX_PBUFS + tx_pbufs_needed` (with `MIN_RX_PBUFS >= 6..8`).
  Otherwise return `.would_block` immediately instead of starving RX.
* **Initial-fragment & `HEARTBEAT_FRAG` pressure test**: Forced `PBUF_POOL` exhaustion
  tests must explicitly cover failure on **fragment 1** and on **`HEARTBEAT_FRAG`** (not
  only mid-frame loss), verifying that periodic `HEARTBEAT` / retransmission still makes
  the remote reader learn the sample exists and recover via `NACK_FRAG`.

<a id="pcb-budget-multicast-and-reconnect"></a>
## UDP PCB budget, multicast SPDP, and Wi-Fi reconnect

### Exact lwIP `MEMP_NUM_UDP_PCB` budget
MicroZig's `lwipopts.h` inherits lwIP's default `MEMP_NUM_UDP_PCB = 4`. Exact PCB usage for
a single RTPS participant on Pico 2 W:

| Consumer | PCBs | Notes |
| --- | ---: | --- |
| lwIP DHCP client | 1 | Active while DHCP is enabled |
| RTPS metatraffic unicast (`7410`) | 1 | SEDP + unicast SPDP RX (can also serve TX if shared) |
| RTPS user unicast (`7411`) | 1 | User data + ACKNACK/NACK_FRAG RX |
| RTPS metatraffic multicast (`7400`) | 1 | SPDP multicast RX (when `multicast_enabled = true`) |
| Optional dedicated TX PCB / user multicast (`7401`) / mDNS | 1–2 | Headroom |
| **Total required** | **5–6** | **Must raise `MEMP_NUM_UDP_PCB` to `>= 8`** (via local MicroZig `modules/network` build option) for multicast RTPS. |

### Unicast-only SPDP bring-up (Gate A)
When `discovery.multicast_enabled = false` (tested with multicast disabled on **both** peers):
* Pin `participant_id = 0` on the Pico (`metatraffic_unicast = 7410`, `user_unicast = 7411`)
  and `participant_id = 0` on the host test peer (`7410` / `7411`).
* Configure `discovery.initial_peers = &.{"<host_ip>:7410"}` on the Pico (and optionally
  `"<pico_ip>:7410"` on the host). Because `spdp.zig` learns the sender's
  `metatraffic_unicast_locators` from incoming unicast SPDP and immediately adds a direct
  reply locator, seeding from one side suffices once both peers are up; seeding both sides
  removes startup-order sensitivity during automated tests.

### Multicast SPDP & refcounted L2/L3 state (Gate B)
1. **L3 IGMP refcounting**: Maintain a small fixed table of joined `(group_ip4, refcount)`
   entries (e.g., `MAX_MCAST_GROUPS = 4`). Call `igmp_joingroup_netif(&nic.netif, &ip4)`
   only on `0 -> 1` transitions and `igmp_leavegroup_netif` only on `1 -> 0` transitions.
2. **L2 MAC alias refcounting**: Because 32 IPv4 multicast addresses map to the same RFC 1112
   MAC (`01:00:5E:(b & 0x7F):c:d`), maintain a separate fixed table of `(mac[6], refcount)`
   entries (always preserving mDNS `01:00:5E:00:00:FB` if mDNS is enabled). Re-program
   CYW43439 `mcast_list` via `wifi.wifi.set_var("mcast_list", &buf)` only when the active
   MAC set changes.
3. **Failure rollback**: If `igmp_joingroup_netif` succeeds but CYW43 `set_var("mcast_list", ...)`
   fails (or vice versa), roll back the partially applied L3/L2 refcount and membership and
   return an error from `join_multicast`.

### Link loss, Wi-Fi rejoin, and IP-change semantics
Define explicitly what survives and what resets across a Wi-Fi drop/rejoin:

* **Survives link loss**: `Runtime`, `DomainParticipant`, `Topic`, `DataWriter`, `DataReader`,
  and local endpoint QoS/registrations stay alive (no full participant teardown required).
* **Invalidated while link/DHCP is down (exact TX mapping)**: `unicast_locators()` returns
  empty. Whenever `!nic.ready()` **or** `udp_sendto` returns lwIP `ERR_IF` / `ERR_RTE`
  (covering the race where Wi-Fi drops between a readiness check and `c_netif_linkoutput`,
  which maps `error.LinkDown` to `ERR_IF`), `send_gather` and `send` must return
  **`error.LinkDown`** (counted in `tx_link_down_errors`) — **never** `.would_block`
  (`.would_block` is reserved strictly for local buffer pressure / `ERR_MEM`). In
  `src/rtps/writer_sm.zig:131-137`, `error.LinkDown` avoids holding matched readers on a
  dead link while letting SPDP re-announce and matched reliable writers recover via
  `HEARTBEAT`/`ACKNACK` once the link returns; Gate B must explicitly verify both SPDP
  and an already-matched reliable writer across a link-down/link-up transition.
* **On Wi-Fi rejoin + DHCP ready**:
  1. Re-program CYW43439 `mcast_list` from the active L2 MAC table (`wifi.join()` overwrites it).
  2. Refresh IGMP membership cleanly **without accumulating duplicate IGMP refcounts**:
     either leave-then-rejoin each active group in the L3 table once per link-up generation,
     or call `igmp_report_groups(&nic.netif)` to re-emit IGMPv2 reports on the AP.
  3. Compare new IPv4 address against `last_announced_ip4`:
     * **Same IP**: emit fresh SPDP announcement / trigger `LocatorChangeHandler.on_change`
       so peers refresh liveliness and resume delivery immediately.
     * **Changed IP (Gate B qualification rule)**: invoke
       `LocatorChangeHandler.on_change`, which schedules `onLocatorsTimer` →
       `discovery.updateLocators(...)` (`src/dcps/participant.zig:2085`) and triggers SPDP
       re-announcement. On the remote peer, `spdp.zig:906-922` detects `locators_changed`
       (same GUID, before lease expiry), re-matches SEDP/WLP built-in proxies at the new
       locators, and replays endpoint announcements so matched proxies migrate in place.
       * **Primary target (Gate B-Live)**: DHCP IP change **while existing participant and
         endpoint matches are still live** (before lease expiry, stable GUID), proving
         both control (`ACKNACK`/`NACK_FRAG`/`HEARTBEAT`) and user data (`DATA_FRAG`)
         migrate to the new IPv4 address.
       * **Bounded fallback (Gate B-Rebuild, distinct from Gate B-Live)**: If hardware
         testing exposes an unfixed core edge case where a matched proxy retains a stale
         locator in place, an adapter-controlled participant rebuild on IP change (clean
         teardown + recreate) may qualify the **camera demo** as a bounded fallback while
         filing a `zzdds` core bug — **never** reported as live migration. Gate B reports
         must explicitly state which mode passed (`live-migration` vs `bounded-rebuild`),
         whether the GUID or match changed, and the measured delivery-interruption duration.

### MicroZig local-patch vs. upstream no-LLM workflow
MicroZig enforces a strict **no-LLM policy** for upstream PRs:
* **Local hardware verification**: Keep local patches in `../microzig` for:
  1. Wi-Fi join-recovery (`zz0-pico-demo/patches/microzig-wifi-join-recovery.patch`),
  2. Configurable `udp_pcb_count` (`MEMP_NUM_UDP_PCB`) in `modules/network/build.zig`,
  3. Bounded `Interface.pollMax(max_packets)` in `modules/network/src/root.zig`,
  4. `#include <lwip/igmp.h>` in `modules/lwip/include/lwip.h` (and optionally `igmp_mac_filter`).
* **Upstream phase**: Pause before any upstream `ZigEmbeddedGroup/microzig` PR for a
  human-led codebase walkthrough so the maintainer writes every upstream patch by hand.

<a id="validation"></a>
## Validation gates

1. **Host unit tests (scripted ring adapter, no hardware)**:
   * RX ring overflow + `rx_ring_drops` / high-water accounting.
   * Chained `pbuf` drop mode (discarding through tail and counting once) and copy mode.
   * `unlisten` + port reuse invalidating stale queued RX slots.
   * Forced `PBUF_POOL` exhaustion verifying RX pbuf reserve prevents RX starvation and
     `.would_block` recovery (Mode A RTPS recovery, and Mode B `notify_writable` if enabled).
   * Multicast L3 + L2 MAC alias refcounting and rollback on simulated filter failure.
2. **Pico 2 W hardware gates**:
   * **Gate A (Unicast RTPS interop)**: Multicast disabled on **both** Pico 2 W and Linux
     `zzdds` peer, pinned `participant_id = 0` (`7410`), bidirectional typed `ProbeSample`
     delivery and clean teardown.
   * **Gate B (Multicast SPDP + Rejoin)**: Zero-config SPDP multicast (`239.255.0.1:7400`)
     auto-discovery, plus Wi-Fi disconnect/rejoin verifying `error.LinkDown` recovery for
     both SPDP and an already-matched reliable writer, tested with **both same IP and
     changed IP** (recording whether changed-IP passed as `Gate B-Live` with stable GUID
     before lease expiry or `Gate B-Rebuild` fallback, plus interruption duration and zero
     leaked IGMP refs).
   * **Gate C (Fragmented payload round-trip + soak)**: Separate bidirectional test profile
     (configured with `rtps.reassembly_max_bytes >= 64 KiB` on the Pico to receive the
     incoming 48 KiB leg, distinct from the publisher-only camera demo's `8 KiB` RX cap)
     round-tripping a near-cap 48 KiB typed payload with byte equality
     (`fragment_size = 1280`, `RELIABLE`, `KEEP_LAST(1)`), including forced `PBUF_POOL`
     pressure on fragment 1 and `HEARTBEAT_FRAG`, worst-case service-gap timing under
     ingress load, and a 10-minute soak with measured arena high-water and watermarked
     peak stack.
