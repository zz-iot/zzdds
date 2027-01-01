# Zenzen DDS — Roadmap

Forward-looking only: known gaps, planned features, and open design questions.

- Shipped work → [`../CHANGELOG.md`](../CHANGELOG.md)
- What exists today + its limitations → [`implementation_status.md`](implementation_status.md)
- Fleshed-out designs → [`design/`](design)
- Rationale for stable decisions → [`decisions.md`](decisions.md)

> **Restructured 2026-08-27.** This file used to also hold dated shipped-work write-ups.
> Older references to sections that no longer exist here (e.g. *"WaitSet / condition
> example"*, *"Writer Liveliness Protocol implemented"*, *"DEADLINE/LIVELINESS QoS is now
> enforced automatically"*, *"Examples cleanup list resolved"*, the `create_participant_ex`
> C-ABI fix) now resolve to [`../CHANGELOG.md`](../CHANGELOG.md). *"Background thread usage"*
> is now the "Concurrency model" design task below. *"Binding design review: decision"* was a
> cross-reference to zidl; it now lives at
> `zidl/docs/design/binding-c-abi-identity.md`.

---

## Known Gaps & Deferred Work

### Discovery / RTPS / transport

- **Strengthen reception and admission boundaries** — audit the path from input
  validation through RTPS sequence/ACK accounting, DDS processing and history admission.
  The [historical-data wait audit](design/concurrency/operations.md#historical-data-wait-contract) identifies sequence
  accounting before fallible cache operations, discarded failures and a void internal
  delivery callback that cannot report admission outcomes. Define explicit outcomes
  for admission, policy exclusion, resource rejection, retained retry and terminal
  failure; distinguish these from malformed/untrusted input. Review ACK/repair behavior
  per outcome rather than moving every ACK after cache admission indiscriminately.
  Preserve GAP/filter/removal distinctions where available, and never let unrelated
  invalid traffic complete or fail a legitimate historical transfer. Make space for
  future XTypes validation/type lookup and DDS Security authentication/authorization
  without claiming those features implemented. Validate with malformed/fragmented
  input, allocation/resource fault injection, GAPs, retransmission and teardown races;
  check bounded retention, correct status reporting and absence of false completion.
  The concurrency spec owns state ownership, handoff and completion requirements;
  this roadmap task owns the production audit, fixes and integration tests. It need
  not block finishing that spec or the broker design, but affected implementation
  guarantees require these fixes and tests before being claimed.
- **Static discovery plugin** — `src/discovery/interface.zig` and the config schema
  reserve the `static` discovery kind, but it is not implemented; a participant
  configured for it is not created. Either implement static-config loading, or remove
  the advertised config surface, before v1. Broker-only discovery runs (below). The broker
  client/service is specified in [the broker contracts](design/concurrency-broker-status.md);
  its implementation sequence and acceptance criteria are listed there. Implemented so
  far: domain tags, the broker wire's Frame handling and borrowed body decoding
  (`src/broker/wire.zig`), and the service-introduction parameters, correlation hashes
  and version/feature selection (`src/broker/introduction.zig`), and the client's
  admission state machine through ACCEPT (`src/broker/client_admission.zig`), and the
  broker's side of it (`src/broker/server_admission.zig`), and the RTPS messages that
  carry bootstrap (`src/broker/bootstrap_rtps.zig`), and drivers that run both sides on
  a transport (`src/broker/bootstrap_driver.zig`), and the discovery configuration, and
  a participant client beside SPDP, as far as ACCEPT over one UDP or TCP address, IPv4 or
  IPv6 (`src/broker/participant_client.zig`), and the session's reliable CONTROL and STATE
  streams, on which the client confirms ACCEPT (`src/broker/established.zig`), and
  origin versions on SPDP and SEDP announcements and disposals
  (`src/discovery/origin.zig`), and the origin inventory upload and the broker's view
  (`src/broker/origin_upload.zig`, `src/broker/view_stage.zig`), reconciled with SPDP
  and SEDP evidence in discovery (`src/discovery/source_gate.zig`), and the readiness
  wait, discovery status and its listener (`src/broker/discovery_status.zig`), and
  `BROKER_REQUIRE_READY` startup (`src/dcps/factory.zig`), and the origin lease
  (`src/broker/server_admission.zig`, `src/broker/bootstrap_driver.zig`), and the
  aggregate freshness marker, which gates broker evidence and READY
  (`src/broker/freshness.zig`), and reconnect, a lost session re-admitted afresh
  (`src/broker/client_admission.zig`), and broker-only discovery, whose own endpoints
  match with the broker out (`src/discovery/spdp.zig`), and topic and topic/partition
  candidate views, the broker sending each client only the endpoints that may match its
  own (`src/broker/view_feed.zig`). The [standalone broker](discovery-broker.md)
  serves one domain and tag on one listener. [Process tests](testing.md#standalone-broker-processes)
  cover broker-only delivery, restart and hybrid continuity using UDP or TCP
  broker connections with direct UDP, TCP/IPv4 and TCP/IPv6 data.
  [Linux network namespaces](testing.md#separate-network-stacks-on-linux)
  also exercise a live broker losing and regaining network access. The platform
  SDKs include the broker and its example configuration. [Physical LAN tests](testing.md#physical-lan-validation)
  covered five hosts. Larger deployments and sustained churn still need
  testing. A possible scaling improvement is one
  topic index shared by every candidate view, rather than each session's own copy of
  the other origins' endpoints; a topic/partition view weighs each candidate against
  the session's own endpoints in turn.
  Broker-only peers exchange WLP and TypeLookup messages directly. A later,
  shorter SPDP participant lease does not shorten an existing registration's origin lease.
- **Broker freshness cost** — keep aggregate freshness. When measurements isolate the cost of freshness
  from other broker traffic under load,
  [compare freshness with broker-authoritative expiry](design/concurrency-broker-status.md#deferred-investigation-broker-freshness).
- **Idle RTPS traffic** — [current batching and open measurements](design/concurrency-broker-status.md#idle-heartbeats).
  Revisit timing only after larger interoperability and loss tests.
- **Path MTU discovery** — account for IP, UDP, RTPS and security overhead when
  selecting a fragment size. Keep the explicit `rtps.fragment_size` override.
  The UDP transport already limits datagrams to what its local socket can send.
- **GUID generation platform coverage** — the fallback paths only keep unsupported targets
  building. For each supported OS, provide real entropy, PID, and monotonic-clock
  implementations.
- **LocatorSelector is Phase 1 only** (per-proxy ranking). Deferred, not precluded:
  cross-proxy multicast fan-out grouping (send once for N readers sharing a multicast
  group; needs a writer-level view across the matched-proxy set; migration target
  `src/rtps/protocol_adapters.zig`); NACK-aggregation / delayed-response repair batching
  (`nack_response_delay` doesn't exist yet; a fixed one-heartbeat
  `nack_suppression_duration` does, per reader proxy: `StatefulWriter.NACK_SUPPRESSION_NS`).
  `StatelessWriter.sendAll()` is intentionally not covered by the per-proxy design.
- **Transport dispatch-snapshot 64-handlers-per-port hard cap** — revisit before the
  factory pattern makes spinning up many participants easy. A small-vector inline-then-heap
  scheme, or two-phase dispatch with a generation counter, without a common-path heap alloc.
- **WLP: `BuiltinParticipantMessageReader` is RELIABLE-only** — the spec's optional
  BEST_EFFORT reader path (§8.4.13.3), including advertising
  `BEST_EFFORT_PARTICIPANT_MESSAGE_DATA_READER` in `builtinEndpointQos`, is not implemented.
  (AUTOMATIC's `lease/3`-floored-at-100ms send period is a deliberate simplification, not a
  gap.)
- **Discovery dispatch** — WLP and TypeLookup follow the [reconciled participant
  record](../src/discovery/source_gate.zig) and share SEDP's receive path.
  Consider separate listener
  registrations alongside the routing work below. The transport already allows
  several handlers on a port.
- **Entity-ID-based RTPS submessage routing** — today, every handler registered on a port
  independently re-parses the full raw message and filters for entity IDs it owns
  (`sedp.zig`'s `onReceive`, `participant.zig`'s `userDataOnReceive`). A single shared
  parse, routing each decoded submessage to the one handler responsible for its entity ID
  (builtin vs. user, cheaply classified from the entity kind's own bit pattern — see the
  doc), would remove the redundant parsing and make which physical port a peer sends to
  irrelevant. Bigger than it looks: changes `ReceiveHandler`'s contract everywhere it's
  implemented. Not scheduled. `design/rtps-submessage-routing.md`.
- **Lock-order-cycle fix (unlock-before-send) not applied everywhere** — `sendAckNackLocked`
  / `handleHeartbeat`'s proxy-loop path (`reader_sm.zig`) and fragmented-change sends
  (`sendFragsToProxyLocked`, `writer_sm.zig`) still send under lock. Out of scope for the
  original fix; a mirror pass is needed.
- **Writer send pacing (flow control), for live data, history replay and repair** — nothing
  paces what a writer sends.
  - **Live data.** A fragmented sample goes out as one burst of DATA_FRAGs: a 100 KB
    sample at 1 KB fragments is about 100 back-to-back datagrams, more than a Linux
    receive buffer at its default holds while its reader is slow. A reader then loses the
    end of each burst, and every repair repeats it.
  - **Best-effort history replay.** A `TRANSIENT_LOCAL` writer sends a newly matched
    `BEST_EFFORT` reader its whole history at once (`replayHistoryToProxyUnlocked`). It
    copies every unfragmented sample up to the next fragmented one, then sends the copies;
    each fragmented sample goes out whole, under the writer lock (see the bullet above).
  - **Repair.** A reliable writer resends everything an ACKNACK or NACK_FRAG requests,
    immediately.

  A large history or a large fragmented sample therefore goes out as one burst. Revisit
  together with the zzest performance work, which can measure throughput and loss under
  load: a per-writer send budget or rate, an asynchronous publish mode, and delayed, batched
  repair (see `nack_response_delay` under LocatorSelector above). All of it is the sender's
  own; none needs a protocol change.
- **Default socket buffer sizes** — measure the effect of larger UDP buffers on
  burst loss and memory use with zzest, including on constrained targets. A zero
  setting leaves receive buffers and TCP send buffers at OS defaults. UDP requests
  at least 64 KiB for a default send buffer so a full datagram fits on platforms
  where the buffer limits datagram size. See [UDP](../src/transport/udp.zig).
- **Best-effort history replay**
  - Send in fixed-size batches, so its copy is bounded by the batch rather than the history.
  - After an allocation failure, resume where it stopped rather than from the start.
- **`orderedRemove` / `swapRemove` audit** — several hot paths do O(N) middle-of-list
  removal (O(N²) in loops). Sweep all call sites before scaling; `commitCoherentPendingLocked`
  in `reader.zig` (`coherent_committed.orderedRemove(0)`) should become a head-index or ring
  buffer.
- **Setup waits** — audit remaining fixed-interval sleep loops for opportunities
  to wake on progress. Cover deadline and cancellation behavior with a manual clock.
  [History waits](implementation_status.md#dcps) already wake on progress.
- **`zzdds_register_instance_raw` is a pure function** (FNV1a of the key hash). A full
  implementation would pre-allocate the instance's history-cache entry, pre-warm SEDP
  discovery state, and add a `zzdds_write_raw_kind_w_handle` variant that takes a
  pre-registered handle to skip the MD5 key-hash recompute on the write hot path.
- **TCP transport has no multicast** (`vtJoinMulticast` → `error.UnsupportedOperation`), and
  there is no "TCP for discovery too" mode — SPDP/SEDP stay on UDP even when the user-data
  transport is TCP.
- **TCP user data cannot reply to a peer behind NAT.** A DataWriter or DataReader replying
  to a remote endpoint over TCP dials the endpoint's advertised locator, which a peer behind
  NAT does not accept connections on. The transport layer can already reply on the
  connection a message arrived on (`Transport.sendOnChannel`, `design/transport-channel.md`),
  but nothing above the transport uses it: the receive handlers ignore the `Channel` they
  are given. Using it means recording, per remote proxy, the channel its traffic arrives on
  and sending to it when the advertised locators are unreachable, with the channel's close
  and reconnect handled. It matters only once a peer behind NAT can be discovered at all,
  so it waits on a "TCP for discovery too" mode (above) or the discovery broker; do it
  after the shared runtime's channel ownership exists
  ([channel integration requirements](design/concurrency/runtime.md#channel-integration-requirements)).
- **A writer resumes when a full send buffer drains** — done for UDP and TCP, on the
  shared runtime, as the
  [output contract](design/concurrency/runtime.md#output-submission-and-completion)
  has it. A reader whose DATA would block is held (`ReaderProxy.unsent_from_sn`): live
  data to it waits, the history keeps what it has yet to be sent, and the writer waits
  for the transport's output (`Transport.notifyWritable`, which UDP serves by waiting
  for `POLLOUT` on its send socket) and then sends it everything it missed, in SN order,
  end markers included, a best-effort fragmented sample from the fragment that blocked.
  An end marker that would block holds the reader too, the publisher's combined one
  included. A best-effort history replay that would block finishes the same way, and a
  write made while a send to the reader is under way waits for it rather than overtaking
  it. HEARTBEAT, GAP and repair replies are not held: a lost one is regenerated from
  current state. On TCP, a frame the socket takes only part of is kept as the
  connection's tail and written before anything else, so a later send would block
  until it drains. Windows has no partial nonblocking stream send, so there a frame is
  taken whole or not at all.
- **Ingress limits are per peer, not per writer or per channel, and not configurable.**
  On the shared runtime each ingress queue (a participant's user data; its discovery
  plugin's SPDP and SEDP) is bounded by records and bytes in aggregate and per peer
  (`IngressBudget`): no peer holds more than three quarters of either bound, and past
  half of either, each peer with data queued is held to an equal share. A peer is the
  GuidPrefix in the RTPS header, or the source without one, hashed into 32 buckets. The
  [ingress rules](design/concurrency/runtime.md#ingress) also name per-channel limits,
  and fairness between the writers of one peer would need each message's submessages
  parsed before it is admitted. The bounds are placeholders until measured, and are not
  yet in the configuration.
- **Ingress under DDS Security (investigation).** With message protection, a message's
  submessages, and so its entity IDs, are encrypted, so admission before decoding can
  only rest on what is in clear (the RTPS header and the source), and none of that is
  authenticated. To settle: what an ingress queue may classify by before decoding,
  whether a security plugin supplies its own key (an authenticated session, say), and
  per-writer fairness after decoding, in each remote writer's state, rather than at the
  transport boundary.
- **One discovery plugin for a factory's participants (investigation).** A
  `SpdpSedpDiscovery` serves one participant at a time, and the public factory builds a
  transport and a plugin per participant. Sharing one plugin among a process's
  participants could save memory and discovery traffic when there are many; DDS Security
  gives each participant its own identity and keys, which may rule it out or shape it.
  The internal Zig factory's limit of one started participant per plugin is not
  documented or tested.
- **Configurable ports, and participants sharing a port (investigation).** Each
  participant has its own unicast port pair, from the RTPS formula or the port overrides;
  several participants in one process could share one transport and its ports (the UDP
  transport already hands a port's datagrams to every handler on it), which would help
  with firewalls. Across processes a unicast port cannot be shared, since the kernel
  gives each datagram to one socket. Related sharp edge: unicast sockets are bound with
  `SO_REUSEADDR`, so two transports given the same fixed `participant_id` or port
  overrides both bind, and one of them silently stops receiving; that should fail loudly.
- **In-process discovery can miss a peer when out of memory.** `DirectDiscovery`
  commits an announcement into the bus without allocating, but telling the other
  participants copies it for each of them, and a copy that fails is skipped; nothing
  repairs it, as reliable SEDP repairs a lost announcement.
- **A remote endpoint's discovery is handled best-effort when out of memory.** The
  participant allocates as it handles a remote endpoint's announcement, refresh or loss
  (`onWriterDiscovered`/`onReaderDiscovered`/`onWriterLost`/`onReaderLost`), and as it
  matches a local endpoint's announcement or refresh against the remote endpoints it
  has discovered (`pubAnnounceProtoWriter`/`subAnnounceProtoReader`): the
  announcement's discovery generation, the matches to make, and the removals whose
  callbacks fire once `mu` is released. When one fails, those matches are not made or not
  removed, and nothing retries, as SEDP has accepted the announcement and does not deliver
  it again: a refresh that no longer matches then stays matched, and a lost endpoint stays
  matched and discovered. Holding this needs room made ahead, as for a local endpoint's
  announcement: removals collected in fixed storage, a batch at a time, and the
  generations sized as remote endpoints are discovered.

### Entity cleanup lock order

- Participant-wide `delete_contained_entities` preflights containers while holding
  the participant mutex. Endpoint deletion acquires those locks in the reverse
  order (container then participant), producing a TSan lock-order inversion when
  a creation callback deletes its endpoint and graph cleanup subsequently runs.
  Resolve the preflight/lifetime protocol with the concurrency work. The experimental
  resource builder drains/deletes its recorded containers and topics explicitly
  through public APIs, avoiding the participant-wide cascade; this does not fix
  the general API's lock order.

### DCPS / QoS

#### Optional DDS profile builds

- Add compile-time switches for optional DDS profiles, prioritizing removal of existing
  GROUP presentation/coherent coordination and EXCLUSIVE ownership machinery. Audit
  Annex A boundaries and dependencies, including Ownership's history-depth provision,
  before finalizing flag names. Plan Persistence selection alongside its implementation;
  do not conflate it with required TRANSIENT_LOCAL support.
- Audit the existing `-Dcontent-subscription-profile=false` switch for complete parser,
  evaluator and dedicated-state removal, and correct unavailable-feature behavior for
  ContentFilteredTopic/QueryCondition. MultiTopic remains unimplemented; a switch does
  not establish full profile compliance.
- Follow the agreed [compile-out requirement](design/concurrency/architecture.md#optional-profile-removal):
  remove dedicated storage and hot-path work, not only runtime behavior. Preserve core
  listener/concurrency guarantees and required non-GROUP behavior. Reject unavailable
  requests appropriately rather than silently weakening QoS or filtering.
- Add representative enabled/disabled build coverage and reproducible footprint comparisons:
  application code/read-only data, static RAM, per-entity/per-sample storage and peak
  memory, with target, optimization and binding/linkage held constant. Measure individual
  switches and a combined minimal configuration; savings are currently unmeasured.

- **Keyed samples without a key hash** — decide how to handle a missing wire
  hash when the application has not registered the corresponding key extractor.
  Options include requiring type support for keyed topics or deriving the key layout
  from type metadata. See [current fallback behavior](implementation_status.md#known-limitations).

### Filter expressions and selective decoding

- **Nested field paths and subscripts** — [the parser](../src/dcps/filter.zig)
  already accepts dotted names. Generated accessors handle supported top-level
  fields. Extend field lookup to nested members and add parser and evaluator
  support for array subscripts. Cover missing members, invalid indices and
  short-circuit evaluation. An unknown field that reaches evaluation currently
  passes the sample through.
- **Python and Java payload copies** — the bridges copy the serialized sample
  once per batch. Plan to avoid these copies through optional
  [serialized DynamicData access](#serialized-dynamicdata-for-filtering).
  Keep the [generated accessors](implementation_status.md#filter-field-access)
  available. Python callbacks can retain their arguments, so they must never
  receive a view that outlives its backing storage.

### Other DCPS gaps

- **`@standalone` interface annotation is inert** — placed so a future validation pass has
  something to check; no codegen reads it (`idl/dcps.idl:283`).
- **`dds-rtps` `CoherentSets_10/11/12/19/20/21`: remaining failure modes.** Most failures
  with zzdds subscribing were a zzdds bug, fixed 2026-10-07 (a HEARTBEAT committed an
  in-progress coherent set; see `CHANGELOG.md`), not harness timing as the 2026-08-28
  campaign concluded. The harness check has its own gap: it skips the first two read
  cycles that have data, assuming every DataWriter matches at once, but a DataReader that
  matches while a set is being written may not receive that set whole, so DataWriters
  matching in more than two steps still fail it. The fix, skipping each topic's first
  delivery instead, is carried on the `zz-iot/dds-rtps` branch CI pins
  (`INTEROP_RTPS_REF`); propose it upstream, where the earlier whole-run rewrite was
  declined. The GROUP-scope failures with zzdds publishing (DebugAllocator lane) were
  mostly a zzdds writer bug, fixed 2026-10-09 (a reader matching mid-set was held back
  or started inside the set; see `CHANGELOG.md`). Still open, with zzdds publishing:
  - Two implementations' subscribers deliver nothing from GROUP sets in the RTPS 2.5
    form, which zzdds sends to every reader since 2026-10-12 (see
    `implementation_status.md`; CI lists the affected tests in
    `.github/interop-known-failures.toml`). Before that, zzdds left `PID_GROUP_COHERENT_SET` out
    for them, and one of them occasionally (about 1 local run in 30) delivered one
    topic's part of a set in a different read from the rest.
  - One CI run had a topic deliver nothing at all, though the subscriber reported the
    match on time. A mid-set match loses at most one set, so this looks like zzdds
    matching the subscriber's DataReader late (only the first DataWriter's match gates
    the publisher); unconfirmed, no capture.
  - One subscriber that delivered the first sets ~20 read cycles late.
- **Coherent sets: what RTPS 2.5 §8.7.5–8.7.6 has that zzdds doesn't yet.**
  - A GAP's `filteredCount` (changes the writer filtered out for this reader) is not
    parsed, so a writer-side-filtered change inside a set makes it incomplete.
  - Group ordered access's HEARTBEAT and GAP group fields (`currentGSN`, `writerSet`,
    `gapStartGSN`, …) are neither sent nor read, and `PID_WRITER_GROUP_INFO` is not
    checked against the discovered writers.
  - A GROUP subscriber waits up to 5 s (the idle gate) on a writer that sends no End
    Coherent Set marker for sets it wrote nothing in, before delivering them without it.

### Bindings

- **Zig: `dcps/root.zig` publicly re-exports implementation types.** Zig has no
  package-private visibility, so `DomainParticipantFactoryImpl`, `DomainParticipantImpl`,
  `PublisherImpl`, `SubscriberImpl`, `SubscriberParticipantCbs`, `DataWriterImpl`,
  `DataReaderImpl`, `PendingChange`, `CoherentWipEntry`, `TakenSample`,
  `TopicImpl`, `ContentFilteredTopicImpl`, `WaitSetImpl`, `GuardConditionImpl`,
  `StatusConditionImpl`, `ReadConditionImpl`, `QueryConditionImpl`, `DataNotifyFn` and
  `WakeupHandle` are reachable as `zzdds.dcps.*`, which let application code cast into
  internals instead of using the generated interfaces (`dds-rtps`'s Zig shape app did,
  fixed 2026-09-22). zzdds's library code imports these through relative paths, no
  external Zig consumer uses them (`rmw_zzdds` has no Zig code), and zidl's generated code
  does not reference them. zzdds's own tests do: about 164 references in 29 files under
  `test/` (mostly `test/dcps/`, plus `test/c_abi/` and `test/support/`) reach them as
  `zzdds.dcps.*`. Those tests are separate modules importing `zzdds`, so they cannot switch
  to relative imports of `src/` files (a file belongs to one module; importing it twice
  duplicates its types). Removing the re-exports therefore needs a test-only route to the
  internals first, such as a separate internal module wired in `build.zig` for test
  targets, or a namespace exposed only when `@import("builtin").is_test` is set, and the
  tests migrated to it. Keep public `TypeSupport`, `filter` (`FilterValue`/`CdrFieldGetter`,
  used by generated `getFieldFromCdr`) and the `nil_*`/`NIL_PTR` sentinels. Verify with
  `zig build test`, the strict examples suite and a `dds-rtps` rebuild.
- **Java listener methods** — distinguish JNI upcalls to application listeners
  from direct calls on generated listener implementations. Some methods on
  `SubscriberListenerImpl` and `DataWriterListenerImpl` still throw
  `UnsupportedOperationException`. Verify which direct calls applications need.
- **JNI handle lifetime** — generated wrappers observe native handle retirement.
  [Java smoke tests](../test/bindings/smoke/JavaSmoke.java) cover deleted readers
  and cascading deletion. Audit handwritten JNI entry points separately.
  `zzdds_java_require_instance_of` checks the wrapper class but cannot establish
  that the native handle is still live.
- **zidl Java `@optional` scalar JNI marshaling fix is `.scalar`-only** — `@optional`
  string / nested-struct / sequence members would need the same treatment.
- **`--runtime-version <N>`** zidl flag for API-tier pinning is not implemented, and
  deliberately stays that way pre-1.0 — there is no stable API tier to pin and declaring one
  is not a near-term goal (`decisions.md` → Versioning / Releases). Consumers pin an exact
  release instead.
- **Idiomatic Zig binding** — a future generated `dcps_zig.zig` (closure-based listeners,
  slice-friendly QoS builders) is not built; Zig callers use the native fat-pointer vtable
  directly. `language-bindings.md`.
- **FFI bool-width mismatch risk** for hand-written, header-independent bindings of every
  zzdds C function returning `bool` (`*_get_trigger_value`, …).
- **Example: `--publisher-matches` / `--subscriber-matches`** are parsed then silently
  ignored in all four `shape` ports (no reference implementation defines their semantics).
- **Examples: review how each binding uses the generated typed API; zidl's output may need
  fixes too.** The examples are meant to show the same calls on the generated
  `{T}DataReader`/`{T}DataWriter` in every binding, but the generated read/take operations
  differ by binding, and so does what they report for a deleted reader. This surfaced when
  the `presence` subscriber deleted its reader while `on_data_available` was running
  (2026-11-09; the examples now detach the listener first):
  - C and C++: the single-sample `take` returns `ReturnCode_t`, so `ALREADY_DELETED` reaches
    the caller. The multi-sample variants (`take_n`, `take_instance`, `*_w_condition`)
    return an `int` and fill caller-supplied arrays instead of `{T}Seq`/`SampleInfoSeq`;
    check how they report errors, and whether C++ should take sequences.
  - Java: `take()` returns `null` for `NO_DATA`, `ALREADY_DELETED` and `ERROR` alike. The
    generated wrapper drops `take_raw`'s return code.
  - Zig: `take_next_sample` returns `!bool`, and a deleted reader gives `false`, as
    `NO_DATA` does. Check whether its error set should include `ALREADY_DELETED`.

  Compare each binding's examples with the others, then each backend's typed API with the
  IDL language mapping and the DDS return codes. Fix typed wrappers in
  [the zzdds plugin](../tools/zidl_plugin/). Core interface generation belongs in zidl.

### Allocator strategy (`design/allocator-strategy.md` is source of truth)

- **Tier 2 — data-plane allocator** (a second, separate allocator for history-cache sample
  storage + CDR serialize/deserialize scratch). Blocked on the CDR-layer allocator scoping
  design task (below). Don't build ahead of a real request for the split.
- **Tier 3 — per-entity-kind / per-topic overrides** (distinct pools for readers vs.
  writers). Not designed; don't build ahead of a use case.
- **C++ generated-binding allocator injection** — `std::vector` / `std::string` in
  `--cpp-generate-impl` output use the global allocator unless `--cpp-pmr-containers` is
  passed. The remaining design question (template-parameterize generated types / standardize
  on `std::pmr` / push unbounded-field topics to bounded types) is flagged as the single
  riskiest item in the allocator plan. Also: zidl's C++ union codegen doesn't emit the
  ctor/dtor that unions with non-trivially-constructible members (`std::string`,
  `std::vector`, …) need.
- **History-cache per-change heap allocation** — future path: slab/pool per topic, or a
  ring-buffer of fixed-size blocks for embedded targets. `decisions.md`,
  `design/history-cache.md`.
- **Generated-class lifecycle** — the app-owned boxed-buffer allocator match is not
  structurally enforced (correct only while an entity's `_with_allocator` allocator equals
  the process-wide one; closing it needs `{Type}_free()` to take an entity parameter, a
  C-ABI shape change). `--audit-lifecycle` is a diagnostic, not a build gate, and is not
  CI-enforced. A future GC'd binding needs a codegen-generated Category-2 (`GuardCondition`)
  identity-cache registration hook. `design/generated-class-lifecycle-design.md`.
- **Check the allocation properties embedded targets need, not a 4 KiB block size.**
  The `custom-allocator` examples (C, C++) exist to show that every zzdds allocation can go
  through a caller-supplied allocator, with none after setup (`noalloc_guard`). Their pool
  is 512 fixed 4096-byte blocks (2 MiB), so any single request over 4096 bytes fails. That
  size was never a design goal (this doc's "zero malloc" definition is about steady-state
  allocation, not request size), and zzdds does not meet it in general: the participant's
  `ActiveWriter`/`ActiveReader` maps grow from 8 slots to 16 at the 7th local writer or
  reader, about 7.4 KiB, so the examples pass only because they have few endpoints. Real
  pools are not like this either: fixed-block allocators (several RTOSes have them) are
  used as several pools of different block sizes, or a general allocator such as TLSF runs
  over a static buffer; a single block size spends a whole 4 KiB block on every 16-byte
  request. And the pool itself (2 MiB) is larger than the targets in view: an RP2040 has
  264 KB of SRAM, an RP2350 520 KB, a classic ESP32 roughly 320 KB of usable data RAM.
  Work, in order:
  1. Replace the examples' pool with a realistic one: either pools of a few block sizes
     (RTOS style) or one static buffer with a general allocator (bare-metal style, like
     Zig's `FixedBufferAllocator`). Keep "no malloc, fixed size, caller-controlled" and
     `noalloc_guard`, and print peak pool use so the example shows its footprint.
  2. In the same change, remove the unit test in `dcps/participant.zig` that requires the
     `ActiveWriter`/`ActiveReader` maps' first allocation to fit 4096 bytes. It exists only
     to keep these examples passing in CI until then (added for PR #99, when a ~100-byte
     growth of those records failed them).
  3. Arm the `noalloc_guard` shim earlier. CI now runs both examples with it preloaded
     (Linux; `LD_PRELOAD` has no Windows equivalent) through
     `examples/interop/cross_binding_smoke_test.py`, which fails if a program never
     arms. The programs arm only after setup and after discovery has matched their
     endpoints, because some allocations happen outside the custom allocator: libc work
     behind discovery's background threads and the one-time network interface
     enumeration (`getifaddrs`). That allows any allocation until then.
     Prefer naming the known exceptions instead: first run the shim in a log-only mode
     (record every allocation with a backtrace, don't abort) to get the inventory, then
     have zzdds mark each known libc call that allocates with a scope the shim honours
     (for example a thread-local "allowed" flag set around the call), so the guard can arm
     right after setup, or from process start, and anything not on the list trips it.
     Where practical, remove an exception rather than list it (for example, enumerate
     interfaces into caller-allocated memory instead of `getifaddrs`).
  4. Report allocation failures instead of swallowing them. Found the same way: when that
     map allocation failed, `create_datawriter` still returned a writer whose protocol
     writer was never registered, and the first `write` returned `RETCODE_ERROR`. On a
     memory-constrained device a failed creation has to fail at creation. Sweep entity
     creation and discovery paths for `catch {}`-style drops.
  5. Add a memory-budget check: a test that sets up a known participant (N writers and
     readers, a fixed topic set) from one static buffer and fails above a set size. This
     checks what matters for microcontroller targets (total footprint, everything at
     setup) and can be tightened as that work progresses. Other microcontroller gaps (no
     threads or sockets; see the single-threaded `drive(timeout)` design task) are separate.
  6. Bring `design/allocator-strategy.md` up to date. Its showcase section still proposes
     two standalone apps outside this repo; they were built as `examples/{c,cpp}/
     custom-allocator` here, covering both milestones (bounded `SensorSample`, unbounded
     `SensorLog`) and the shim. Its "Definition of 'zero malloc'" section still asks for a
     decision; record the one made: no allocation after setup, with known libc allocations
     at startup and in background threads allowed. And its claim that the C++ example can
     arm the guard from process start contradicts the examples, which arm once discovery
     has matched (step 3).

### Testing

- **Participant creation under allocation failure** — extend the C ABI factory tests
  in `src/c_abi/extensions.zig` to participant stack construction. They currently
  cover cloning the default configuration and converting both default and explicit
  configurations before the stack is built.
- **Nil entity tests** — prioritize observable behavior such as listener release
  and return codes. [Codecov](../.codecov.yml) excludes `src/dcps/nil.zig`, so
  the coverage report cannot measure this gap.
- **Loan use-after-free safety is enforced only by source-comment discipline**, not by a
  test — worth revisiting if this project ever gets an ASan test step.
- **No `zig build test-fuzz-bin` step** — runnable libFuzzer executables must be built
  manually (deliberate). Future fuzz targets: `fuzz_cdr_payload.zig` for typed
  bindings and the authentication and crypto layers as DDS Security is built.
- **Reference-app "deliberately out of scope" items** (each documented in
  `examples/docs/design/`): `run.py`-style cross-binding pass/fail harnesses (discovery,
  participant-config); `assert_liveliness()` + AUTOMATIC/MANUAL_BY_PARTICIPANT +
  `on_liveliness_lost` (presence); `*_w_timestamp` symmetry + batch instance ops (registry);
  Java's `instance_state` on the batch-take family. `wait_for_historical_data` beyond
  `catchup`'s success path is covered by the `wait-for-historical-data` Integration-tier
  scenario instead (see `docs/design/dcps-api-coverage-audit.md`).
- **Cross-binding "never matched" failures — resolved: listeners installed after entity
  creation.** Root-caused 2026-10-02 from CI captures (`scripts/ci_net_diagnostics.py`,
  PR #96): in `liveliness-lost` (cpp subscriber ← c publisher) and `source-timestamp`
  (java ← java) discovery completed within ~2 ms of process start and the writers were
  sending heartbeats and data to the subscriber, yet the publisher reported "never
  matched"; no interface, address or route changed. The apps created entities with no
  listener and installed it afterwards. A remote endpoint already known at creation
  matches inside `create_datawriter`/`create_datareader`, so `on_*_matched` and zzdds's
  reliable-ready callbacks fired before the listener existed and were lost (DDS does not
  replay earlier status changes to a later listener). Fixed by passing every listener at
  creation; listeners with zzdds's extension callbacks use the new
  `zzdds::Publisher::create_datawriter_ex` / `zzdds::Subscriber::create_datareader_ex`.
  Apps still attach a listener late only where that is safe: DATA_AVAILABLE-only
  listeners (zzdds raises DATA_AVAILABLE on install when data is already buffered) and
  `enable-defer` (the entity is still disabled). The CI network diagnostics stay. Open
  follow-up: process-side discovery visibility is thin (SPDP has three debug log lines
  and SEDP none). A `-Dwire-trace` build can now trace discovery traffic from any
  binding through a participant's `[trace]` config, but no CI lane builds one yet.
- **Stack dumps for hung or unfinished test processes — examples/integration tiers done;
  other harnesses remain.** `examples/_common.py`'s `LiveProcess.stop()` (shared by the
  examples and integration tiers) now prints every thread's stack between "Begin/End
  stuck stacks" markers before killing a process, when `ZZDDS_TEST_LOG_STUCK_STACKS=1` and
  the caller's own `wait()` ran out of time (a deliberate stop of a long-running process
  is not a hang). It uses gdb, lldb on macOS (`ZZDDS_TEST_DEBUGGER` overrides), or
  `jstack` for Java, bounded to 60 s. The TSAN example runner also dumps stacks on either
  publisher or subscriber timeout. CI enables dumps for these jobs and, on Linux,
  installs gdb and sets `kernel.yama.ptrace_scope=0` (the debugger is not the target's
  parent). Modelled on ACE's Perl test framework, used by OpenDDS:
  `PerlACE/Process_Unix.pm`'s `WaitKill` with `ACE_TEST_LOG_STUCK_STACKS`, plus
  `ACE_TEST_GENERATE_CORE_FILE` (save a core with `gcore`) and backtraces from crashed
  processes' core files. Remaining: Windows (`cdb` or `procdump`); core files and crash
  backtraces; bounded waits in `scripts/verify_release_bundle.py`; `dds-rtps`'s pexpect
  harness; and a dump when a process reports failure. The integration discovery
  failures above exit on their own match timeout, which this hook does not see.
- **Non-goal (recorded, not planned):** a spec-conformance harness, network simulation
  (ns-3 / CORE), and formal verification / safety certification (DO-178C, IEC 61508, ISO
  26262) — long-term concerns, not built. `design/testing-strategy.md`.

---

## Planned Features

### DDS Security v1.2 (formal/25-03-06)

The security plugin interface is a skeleton — only no-op pass-through implementations exist
(`src/security/interface.zig`, `noop.zig`); the whole transformation pipeline described in
`design/security-pipeline.md` is intended future design. Scope: Authentication (PKI-DH),
AccessControl, Cryptographic (AES-GCM), across payload / submessage / RTPS-message
protection. First step: change `Cryptographic.encode_payload` to a tagged-union return so
the noop path doesn't allocate. Note: "serialize once, N readers" breaks under
payload/submessage protection (per-reader session keys); mitigation is shared governance /
multicast-group keys. A pooled encryption scratch buffer in `MessageBuilder` is part of the
planned path. Security-handshake interop testing follows when the plugin exists.

### Discovery/association race testing — resolved via `on_reliable_writer_ready`

[`design/discovery-association-race-testing.md`](design/discovery-association-race-testing.md)
— **resolved 2026-09-18.** Found via a real bug (during rmw_zzdds CI flake
investigation) that first looked like a `StatefulWriter.addMatchedReader` correctness
defect (a newly-matched VOLATILE reader's `start_sn` set from the writer's own cache
position at match time, silently excluding a sample the application wrote right after
seeing itself "matched" from the reader side alone, before the writer's own asymmetric
discovery caught up). Working through the fix design concluded this is actually correct
VOLATILE-durability behavior — no `start_sn` fix exists or is needed. The real fix:
`DataReaderListenerEx.on_reliable_writer_ready`, a new reader-side extended-listener
callback (symmetric to the existing writer-side `on_reliable_reader_ready`) that fires
once a matched RELIABLE writer has been observed to actually register this reader (a
HEARTBEAT whose RTPS §8.3.7.5 `readerId` names it specifically, real wire behavior
already sent by `StatefulWriter`; immediately at match for BEST_EFFORT). Landed in
zzdds core (IDL, `reader_sm.zig`, `protocol/interface.zig`,
`rtps/protocol_adapters.zig`, `dcps/participant.zig`, `dcps/reader.zig`,
`dcps/subscriber.zig`, `c_abi/extensions.zig`), full test coverage
(`test/rtps/reader_sm_test.zig`, `test/dcps/mock_loopback_test.zig`), `zig build test`
and `test-tsan` both clean, C/C++/Java bindings all build clean. **Deferred, separate
follow-on:** `rmw_zzdds`'s `rmw_service_server_is_available()` actually registering and
consuming this new listener in place of its current
`rmw_subscription_count_matched_publishers` check — needs a zzdds release first. The
test-infrastructure proposals in the design doc (scenario matrix, shared verification
utility, `MockNetwork`-based pinned-order tests) remain useful groundwork for the
broader discovery/association race space independent of the superseded `start_sn`
framing.

### DDS-XTypes v1.3 + TypeLookup

TypeObject / TypeIdentifier / TypeMapping, for type-safe cross-vendor type discovery.
Generated type supports register their type's metadata, which is announced in
`PID_TYPE_INFORMATION` on writers and readers and served by a TypeLookup server (getTypes,
getTypeDependencies). A TypeLookup client fetches remote types that differ from local
ones, and matching decides each pair under the assignability rules
(`src/xtypes/assignability.zig`) rather than by type name, under each reader's
TypeConsistencyEnforcementQosPolicy. The client is also the clean long-term fix for the
keyed-instance-NIL gap above.

**XTypes feature flags.** `-Dxtypes` is the group flag over all of it, and `-Dtype-lookup`
(with `xtypes.type_lookup_enabled` per participant) leaves out or turns off the TypeLookup
service. Constrained projects may also want to leave out other parts: XCDR1 or XCDR2
alone, DynamicTypes and DynamicData, and loading types from files (as XTypes interop
tests need). Each would be a flag under `-Dxtypes`, defaulting to its setting, and where
possible would change behaviour rather than the public API, so code builds either way.
Not designed yet.
Plan and phasing: `design/type-consistency.md`.
`design/thread-model.md`.

Its Topic rules replace two of DDS 1.4's, which zzdds follows until then:

- **INCONSISTENT_TOPIC** is counted per DataWriter and DataReader pair that fails type
  consistency enforcement (§7.6.3.4.2), on both their Topics. zzdds counts each discovered
  endpoint once, on the local Topic of its name, when it fails type consistency
  enforcement against that Topic's type, in `recordInconsistentLocked`.
- **Topics of one name**: a participant may have several, provided their types are subsets
  of one network topic and their QoS consistent (§7.6.4.1), and `lookup_topicdescription`
  takes an index (§7.6.4.2). zzdds refuses a name already taken.

#### Serialized DynamicData for filtering

Design DynamicData to support a read-only view over serialized CDR. For
ContentFilteredTopic and QueryCondition, borrow the payload only during
evaluation. Use DynamicType to extract selected fields in zzdds without
copying the whole payload, materializing the sample, calling into Python or
Java, or requiring users to compile native code for each IDL type.

Design and phasing: [`design/dynamic-data.md`](design/dynamic-data.md). Phase 1, the type
model built from complete TypeObjects and the view over serialized samples, is in
`src/xtypes/dynamic_type.zig` and `src/xtypes/dynamic_view.zig`. Phase 2a gives readers'
filters a getter that reads through it (`src/dcps/dynamic_field.zig`), and phase 2b tests
it from each binding. Phase 3 adds `field_access` and a filter over serialized samples
to the C ABI and the Python, Java and Rust runtimes, and benchmarks both paths in every
binding (`zig build bench-filter`). The view is faster in Python, Java and Rust, whose
`auto` now reads through it. Left: the public API over the same model, below.

- Reuse [`CdrFieldGetter`](../src/dcps/filter.zig) and the existing expression
  evaluator. Resolve names to members against the current type support,
  invalidate cached mappings on replacement and preserve single-pass batch
  extraction. Test both single-field and repeated-field expressions.
- Allow type support to prefer either path. Use dynamic access only when
  enabled at build time and runtime. Local metadata should suffice for
  same-type samples with TypeLookup disabled. Keep generated extraction for
  unavailable metadata, unsupported encodings or types, and bindings where
  it performs better.
- Check both paths against the same filters, including short-circuiting,
  missing fields and malformed payloads. Treat decoding errors separately
  from unavailable capabilities. For assignable writer and reader types,
  verify that absent members and defaults agree with the reader's view.
- Before choosing defaults, benchmark both paths by binding with small and
  large skipped fields, matching samples and early rejections. Verify that
  temporary storage for dynamic extraction stays independent of skipped
  payload size and that field extraction makes no binding callbacks.

### Configurable allocation for embedded/real-time targets

Full plan, inventory, and phase ordering in
[`design/allocator-strategy.md`](design/allocator-strategy.md). Tier 0 (C-ABI bootstrap
injection — `zzdds_create_factory_with_allocator`) and Tier 1 (the `get_c_abi_handle` cache)
are done, and the embedded showcase apps exist as `examples/{c,cpp}/custom-allocator`.
Remaining: Tiers 2 & 3, the C++ generated-binding injection design, and the allocation
checks for embedded targets (see Known Gaps above).

### Cross-binding DCPS API test-coverage buildout

[`design/dcps-api-coverage-audit.md`](design/dcps-api-coverage-audit.md) inventories the
DCPS operations, statuses, and QoS behaviours with zero or unverified coverage across the
four example bindings, and proposes two new test tiers on top of the existing Tier 1–4
model:

- **Integration tier** — landed in `integration-tests/` (structure, cross-binding matrix
  strategy, and the full scenario backlog spec'd in
  [`design/integration-test-tier.md`](design/integration-test-tier.md)), CI-gated in
  `ci.yml`. Scenario #1, **coherent/ordered access grouping atomicity across multiple
  writers**, is done: `coherent-sets`, all four bindings, the same 8-pair cross-binding
  subset `raw-loan` uses. Building it found and fixed a real bug — not in discovery
  (an initial hypothesis pointing at SPDP's `beginProbe`/participant-lost path turned out to
  be a red herring, ruled out with live instrumentation) but in `DataReaderImpl.hasPendingDataFn`
  (`src/dcps/reader.zig`): a GROUP-scope coherent set is promoted into `pending` only by
  `begin_access()` → `commitCoherentPendingLocked`, but the app only calls `begin_access()`
  once a `WaitSet` wakes it — and the trigger only checked `pending`, not
  `coherent_committed_ready`. Once the first coherent set drained back to empty, the
  `WaitSet` would never wake again even with further complete sets sitting in
  `coherent_committed`, permanently starving a `wait() -> begin_access() -> take() ->
  end_access()` loop after its first iteration. One-line fix (`hasPendingDataFn` now also
  checks `coherent_committed_ready`); verified via the direct pub/sub repro (hung
  reproducibly before, clean 20/20 after) and the full cross-binding harness. Scenario #2,
  **`delete_contained_entities` bulk-teardown correctness**, is also done: a "session"
  builds a small entity tree (2 DataWriters, a plain DataReader, a
  ContentFilteredTopic-backed DataReader, a WaitSet-attached ReadCondition) then tears it
  all down in one `delete_contained_entities()` call instead of deleting each child first.
  Found and fixed a real bug: `DomainParticipantImpl.vtDeleteContained`
  (`src/dcps/participant.zig`) drained `publishers`/`subscribers`/`topics` but never
  `cft_topics` — `delete_contained_entities()` reported RETCODE_OK while leaving a
  ContentFilteredTopic behind, so the immediately-following `delete_participant()` always
  failed with PRECONDITION_NOT_MET for any app that had created one. One-line fix
  (mirroring the exact drain-outside-lock pattern the participant's own `deinit()` already
  used for `cft_topics`); verified the same way — direct repro failed with
  PRECONDITION_NOT_MET before, passed cleanly after, deliberately re-broken once to confirm
  the fix is load-bearing. Scenario #3, **SAMPLE_REJECTED / SAMPLE_LOST**, is also done:
  `sample-rejected-lost` -- a "slow consumer" scenario with three topics.
  `RejectedTopic` (RELIABLE, KEEP_ALL): a reader with tight `resource_limits`
  (`max_samples`/`max_samples_per_instance` = 3) deliberately never drains until it has
  confirmed rejection, so the publisher's 5 back-to-back writes overflow it (2 rejected, 3
  buffered — asserted as a count-conservation invariant, not a hardcoded split).
  `LostTopic` (RELIABLE, KEEP_LAST depth=1, TRANSIENT_LOCAL): the writer writes+evicts 5
  samples *before* any reader is matched at all, and the subscriber deliberately defers
  creating that reader until a `SyncTopic` signal confirms the publisher is done — a
  genuine, deterministic late-join gap, not a real-time ack race. An earlier version of
  this scenario tried racing fast writes against an *already-matched* reader (hoping
  `writer_sm.zig`'s KEEP_LAST-eviction GAP-notification would fire); it didn't, because
  localhost round-trips are fast enough that each sample got acked before the next write
  evicted it — a good example of the same "looked solid on paper, wrong in practice"
  lesson scenario #1's SPDP hypothesis taught. No zzdds core bug found this time — the
  mechanisms (`RESOURCE_LIMITS` rejection, HEARTBEAT-implied-gap loss detection) both
  worked exactly as documented once the scenario itself was designed correctly. Scenario
  #4, **`enable()`/`autoenable_created_entities`**, turned out not to be a test-coverage
  gap at all: `vtEnable` was a uniform no-op (`return RETCODE_OK`) across every entity
  type, with no `NOT_ENABLED` precondition anywhere and every entity fully
  live/discoverable the instant it's constructed regardless of QoS. Done end to end
  (2026-09-21): real semantics landed first, then the `enable-defer` Integration-tier
  scenario built against them (`integration-tests/{c,cpp,java,zig}/enable-defer`, same
  8-pair cross-binding matrix as scenarios #1-#3) — a "configuration phase" app that builds
  a disabled Publisher+DataWriter tree, proves `write()` on the still-disabled writer fails
  and enabling a child before its own factory returns `PRECONDITION_NOT_MET`, then enables
  top-down and confirms a live peer observes zero matching beforehand and clean
  matching/data exchange immediately after.
  - **Root-cause bug found in the process**: generated `EntityFactoryQosPolicy{}.autoenable_created_entities`
    defaulted to `false` — inverted from the DDS spec's `true` — because `idl/dcps.idl`'s
    field had no `@default` annotation, so zidl emitted the type's zero-value. Fixed with
    `@default(TRUE)`; harmless until real gating landed (the field was never read anywhere
    in `src/` before this), but would have silently made every entity in every example
    disabled-by-default the moment gating went live. Found and fixed one real fallout:
    `examples/c/shape/src/shape_main.c` builds its QoS via `memset(..., 0, ...)` then sets
    only the fields it cares about — the one place in the whole tree relying on the old
    (wrong) zeroed default.
  - **`enabled: std.atomic.Value(bool)`** added to all six entity impl types
    (`src/dcps/{participant,publisher,subscriber,reader,writer,topic}.zig`), seeded from
    the *parent's* `entity_factory.autoenable_created_entities` QoS at construction. Real
    `enable()`: no-op if already enabled, `PRECONDITION_NOT_MET` if the parent isn't itself
    enabled (spec: can't enable a child before its factory), otherwise flips the flag and
    performs the previously-deferred wire action (participant: `start()`; writer/reader:
    the SEDP publication/subscription announcement). `NOT_ENABLED` precondition guard added
    across ~90 non-exempt operation call sites (spec exempts `set/get_qos`,
    `set/get_listener`, `get_statuscondition`, `get_status_changes`, `enable`,
    `get_instance_handle`).
  - **Two design mistakes caught and fixed during implementation, not assumed away**: (1) a
    participant's own enabled state must come from the *factory's* QoS
    (`DomainParticipantFactoryQos.entity_factory`), not the `DomainParticipantQos` being
    applied to the new participant (which governs its children, not itself); (2) gating the
    six `create_*` factory operations on the *caller's* own enabled state would have made it
    impossible to ever build a disabled entity tree at all — the entire point of
    `autoenable_created_entities=false`. Caught via a failing test proving the opposite
    should work, not assumed correct.
  - Deferring only the outbound SEDP announcement (not the surrounding proto-writer/
    incompat-QoS/matched-notify bookkeeping) was confirmed empirically sufficient to prevent
    all discovery/matching while disabled — new mock-transport test,
    `test/dcps/mock_loopback_test.zig`. Verified by deliberately removing the guard once
    (exactly one test failed) and restoring it.
  - `zig build test` 1122/1122, `examples/run_all.py --strict` and
    `integration-tests/run_all.py --strict` (existing 3 scenarios, 24 pairs) both clean —
    zero regression from a change touching every entity's construction path.
  - **Deliberately left ungated, disclosed not overlooked**: `get_domain_id`/`get_current_time`
    (participant), `get_type_name`/`get_name` (topic) — harmless static getters, no clean
    `NOT_ENABLED`-compatible sentinel for their return types. `ContentFilteredTopic`'s own
    operations — it's a `TopicDescription`, not a spec `Entity`, so it has no `enable()`
    semantics at all.
  - **Building the `enable-defer` scenario found the "worth revisiting" judgment call above
    was actually wrong, and fixed it**: gating `set/get_default_datawriter_qos` (and the
    analogous default-QoS/`copy_from_topic_qos` family on Publisher, Subscriber, and
    DomainParticipant) behind `NOT_ENABLED` broke exactly the workflow ENTITY_FACTORY exists
    for — a disabled Publisher's own `get_default_datawriter_qos()` returned
    `NOT_ENABLED` and left the output struct entirely uninitialized; a caller that (like the
    scenario's own first draft) didn't check the return code got a writer built from garbage
    QoS instead of a clear error to act on. Same reasoning as `create_datawriter` itself not
    being gated on the Publisher's own state: default-QoS/copy-from-topic operations
    configure *future children*, they don't operate the entity itself. Un-gated the six
    default-QoS operations plus `copy_from_topic_qos` on Publisher/Subscriber, and the
    `get_participant`/`get_topic`/`get_publisher`/`get_subscriber` navigational getters
    (same "pure accessor, no side effect" category as the already-exempt
    `get_instance_handle`) across all six entity types.
  - **Two more real bugs found and fixed while building the scenario, unrelated to the
    gating audit above**: (1) `onReaderDiscovered`/`onWriterDiscovered`
    (`src/dcps/participant.zig`) matched a newly-discovered remote reader/writer against
    *every* local `active_writers`/`active_readers` entry regardless of that entry's own
    `enabled` state — a disabled writer that never announced itself could still be
    incorrectly matched (and its `on_publication_matched` incorrectly fired) purely because
    a compatible remote reader happened to be discovered first. Fixed by skipping disabled
    entries in both scan loops. (2) `DataWriterImpl.writeRaw` (`src/dcps/writer.zig`) — the
    native-Zig call path (via `raw_ops.zig`, used by every zidl-generated Zig `write()`/
    `dispose()`/`unregister_instance()`) bypassed the `NOT_ENABLED` guard entirely; only the
    C-ABI's `vtWriteRaw` checked it before delegating to this same function. A disabled
    writer's native-Zig `write()` silently succeeded instead of erroring. Fixed by adding
    the same one-line check inside `writeRaw` itself, protecting every caller of it, not
    just the C-ABI entry point.
  - `zig build test` 1122/1122, `examples/run_all.py --strict`, and
    `integration-tests/run_all.py --strict` (all 4 scenarios, 32 cross-binding pairs) all
    clean.

  Scenario #5, **`wait_for_historical_data`**, is also done — see the "Reference-app
  'deliberately out of scope' items" note above for the negative-case detail it closes.
  Scenario #6, **`ignore_participant`/`ignore_topic`/`ignore_publication`/
  `ignore_subscription`**, is also done, as `ignore-entities` — the only scenario in this
  tier needing three processes (ignorer/peer/bystander), since `ignore_participant()` would
  blackhole a whole participant `peer` needs to keep serving the other three ops. Central
  design fact the scenario is built around: `ignore_topic`/`ignore_publication`/
  `ignore_subscription` are a strictly one-sided, local filter (DDS spec: "locally
  ignore") — the non-ignoring side legitimately keeps reporting itself matched, so every
  assertion lives on the ignoring side alone. Found and fixed a real bug in the process:
  `participant.zig`'s retroactive-match scan (`subAnnounceProtoReader`/
  `pubAnnounceProtoWriter`, run when a new local reader/writer is created, to match it
  against an already-discovered remote entity) never checked the ignore lists — so a
  remote entity discovered *before* being ignored stayed retroactively matchable to a
  local entity created *after* the ignore call, exactly backwards from the ignore
  operations' contract. A Zig-unit-test mock reproduction attempt (in `ignore_test.zig`)
  didn't reliably exercise the retroactive-match path at all (reverted, unused); the real
  cross-process scenario caught it directly. Fixed by mirroring the live-discovery
  callbacks' own three ignore-list guards into both retroactive scans.

  A second, unrelated bug surfaced afterward as intermittent interop-test failures that
  first looked like a networking/port-collision issue (it was not — `ss -ulnp` during a
  live failure showed clean, non-colliding port allocation across every process). The real
  cause was two-fold: (1) a genuine harness-ordering bug — `ignore_entities_cross_binding_test.py`
  started `peer` and `bystander` concurrently, so `get_discovered_participants()`'s
  `handles[0]` was ambiguous between the two (no ordering guarantee across simultaneously-
  discovered participants); fixed with a strict 3-phase startup (ignorer alone → bystander →
  peer only once ignorer confirms `ignore_participant()`) across all 4 bindings' harnesses.
  (2) The real, 100%-reproducible bug once (1) was fixed and isolated: `ignorer.c`/
  `ignorer.cpp` only called `fflush(stdout)` after their *first* marker print
  (`"ready for bystander."`); every later marker (`"ignore_participant() applied..."`, etc.)
  was left in glibc's fully-buffered (non-tty) stdio buffer, invisible to the log file the
  Python harness's `wait_for_marker()` polls live. The C/C++ ignorer was in fact discovering
  and correctly ignoring bystander every time (confirmed with temporary
  `std.debug.print` instrumentation in `participant.zig`'s `onParticipantDiscovered`/
  `vtGetDiscoveredParticipants`/`vtIgnoreParticipant`, all shared, binding-agnostic core
  code) — the harness just never saw the marker before timing out and killing the process,
  which discarded the unflushed buffer. Zig's `std.debug.print` and Java's `println` don't
  have this failure mode, which is why only C/C++-as-ignorer triples ever failed. Fixed by
  adding `fflush(stdout)` after every required marker `printf`/`std::printf` in both files.
  Also tried and reverted an `IFF_RUNNING` check in `src/transport/monitor/polling.zig`'s
  interface enumeration (theory: a carrier-down interface like `docker0` could be picked
  first for `IP_MULTICAST_IF`) — reverted because this VM's real, working `eth0` also
  reports no `IFF_RUNNING` bit despite `ip link show` showing `LOWER_UP`, so the check
  excluded every non-loopback interface here and made things worse; left as a comment for
  future reference rather than landed. `zig build test` 1123/1123 clean throughout; the
  fixed scenario reran clean twice in a row, 8/8 cross-binding triples each time. See
  `integration-tests/README.md` for the full scenario writeup.

  Scenario #7, runtime **`set_expression_parameters` CFT reconfiguration**, is also done,
  as `cft-reconfigure` — behavioral correctness (does changing parameters without
  recreating the CFT actually re-filter subsequent samples), distinct from the stress
  `cft` scenario's concurrency-safety coverage. Also closes the CFT introspection gap the
  API audit flagged as completely untested (`get_filter_expression`/
  `get_expression_parameters`/`get_related_topic` — "CFT is set once at creation, never
  read back or changed"). Two processes (publisher/subscriber) writing two batches (seq
  0..4, then 5..9) around a live `set_expression_parameters()` call on the same CFT/reader
  — no recreation. Core assertion: the filtered reader's final set is *exactly* `{5..9}`,
  proving both that subsequent samples are genuinely re-filtered against the new parameter
  and that already-dropped samples (seq=3,4, both `>=` the *new* threshold) are never
  retroactively delivered — CFT filtering is a one-time decision at receive time, not
  replayed against history. Generated Zig `TypeSupport.register` installs field
  accessors. Callers registering type support manually must provide `get_field`
  for filtering. The C test allows 40 s for matching and 45 s for the witness. This
  scenario waits for two readers to match (witness + filtered), and showed intermittent
  timeouts specifically as the first Java pair run right after a from-scratch 4-binding
  rebuild (JVM cold-start contending with residual build-tail CPU/IO load) — reproduced
  twice at the default 20s, clean 3/3 after the bump. `zig build test` clean; the fixed
  scenario reran clean 3 times in a row, 8/8 cross-binding pairs each time. See
  `integration-tests/README.md` for the full scenario writeup.

  Scenario #8, the **`_w_timestamp` family** (`write_w_timestamp`/`dispose_w_timestamp`),
  is also done, as `source-timestamp` — does an explicit, caller-supplied source timestamp
  genuinely propagate to `SampleInfo.source_timestamp` on the receiving side, or does
  something silently substitute "now"? Two processes writing 5 samples with fabricated,
  deterministic explicit timestamps (~11.5 days since epoch — nowhere near real wall-clock
  time, so a substitution bug shows up as an immediate wrong-value failure, not a flaky
  near-miss), then disposing the instance with its own distinct explicit timestamp
  including a nonzero nanosecond component. **Found and fixed a real zzdds core bug on the
  very first real cross-process run**: `src/util/time.zig`'s `RtpsTimestamp.fromTime()`/
  `.toTime()` (and `RtpsDuration.fromDuration()`) used plain truncating division for the
  RTPS wire fraction↔nanosecond conversion (fraction = 1/2^32-second units); composing
  floor(floor(x)) across the round trip systematically lost ~1ns for nearly any nonzero
  nanosecond value — the dispose sample's explicit nanosecond `123456789` came back as
  `123456788`. `RtpsDuration.toDuration()` already did this correctly (round-to-nearest +
  carry-into-seconds handling); the fix brought the other three conversions in line with
  it. Zero-nanosecond writes never triggered this (0 is trivially exact either way) — only
  the dispose call's nonzero nanosecond exposed it. `zig build test` clean; the fixed
  scenario reran clean twice, 8/8 cross-binding pairs each time. See
  `integration-tests/README.md` for the full scenario writeup.

  Scenario #9, the last item in the backlog, **`on_liveliness_lost`/AUTOMATIC/
  MANUAL_BY_PARTICIPANT**, is also done, as `liveliness-lost` — closing out the whole
  Integration-tier spec doc's scenario list. Liveliness/status marshaling per binding is
  substantially covered by the `presence` example (see "Reference-app" note above under
  Testing) — cross-process, all 4 bindings + 8 same/cross-binding pairs, found and fixed 4
  real bugs including a wire-level one (`PID_LIVELINESS` never encoded) — but `presence`
  deliberately left out `on_liveliness_lost`/`get_liveliness_lost_status` and the
  AUTOMATIC/MANUAL_BY_PARTICIPANT kinds to stay a single-scenario example
  (`examples/docs/design/presence-reference-app.md`, "Deliberately out of scope"). Two
  DataWriters (AUTOMATIC, MANUAL_BY_PARTICIPANT, both `lease_duration=2s`) write
  continuously at the same cadence the whole run, never calling `assert_liveliness()` —
  targeting a sharper question than "did a writer go silent": *what counts* as a
  liveliness assertion differs by kind, and it's easy to invert. AUTOMATIC's own `write()`s
  should keep it alive forever (never fires); MANUAL_BY_PARTICIPANT should lose liveliness
  anyway, *despite* writing the entire time, since `write()` doesn't count for that kind —
  confirmed correct on the very first real run, both at the writer's own
  `on_liveliness_lost`/`get_liveliness_lost_status()` and, independently, at the reader's
  own `on_liveliness_changed`, extending `presence`'s MANUAL_BY_TOPIC-only reader-side
  coverage to these two kinds. Found a real bug in the C++ port's own harness code (not
  zzdds): the first draft's `create_writer()`/`create_reader()` helper functions
  constructed the listener `shared_ptr` as a local variable that died the moment the
  helper returned, segfaulting both processes the instant SEDP matching tried to fire a
  callback into the now-dangling listener — fixed by having `main()` construct and hold
  the listeners itself. Also bumped `MATCH_TIMEOUT_MS` (40s, not this tier's usual 20s,
  same precedent as `cft-reconfigure`: two writers/readers per process, twice the SEDP
  work) after the same environment-contention-driven "0 matched" timeout `cft-reconfigure`
  saw under a from-scratch 4-binding rebuild; isolated reruns reliably clean (3/3),
  full-suite reruns clean 2/3 with every failure a pure timing miss, never wrong data.
  `zig build test` clean. A full `run_all.py --strict` pass across all 9 scenarios is the
  heaviest cumulative-load run this suite does; the first attempt hit the same
  environment-contention "0 matched" timing miss in both `cft-reconfigure` and
  `liveliness-lost` (never together before — this is a new, heavier watermark than any
  prior run in this session), and both reran clean standalone immediately after with no
  code changes. Treat a lone "0 matched" failure in either of these two on a full
  `run_all.py --strict` run as this same known category, not a regression, unless it
  reproduces on an immediate standalone rerun too. See
  `integration-tests/README.md` for the full scenario writeup.
- **Stress tier** — landed in `stress-tests/` as seven `lifecycle_churn` scenarios
  (`reentrant`, `entities`, `waitset`, `listener`, `cft`, `participants`, `instance`) plus
  the `entity_lifecycle_stress` multi-process port. Found + fixed three concurrency bugs
  (discovery/teardown UAF, unsynchronised `listener_mask`, CFT param UAF) and
  unsynchronised concurrent single-writer `write()`. The `instance` scenario also surfaced
  two key-hash correctness bugs: (1) `get_key_value` decoding a full stored sample with the
  key-only deserializer (zidl codegen, all four backends) — fixed in zidl via the
  selective-parse family; landed here with the zidl v0.3.12 pin, the scenario now asserts
  the returned key value; (2) `resolveKeyHash` misroute
  for a zero-valued key — mitigated (keyed writers now always send inline `PID_KEY_HASH`;
  present all-zero hash honoured), with the full-payload path itself fixed 2026-09-14 (see
  "Keyed-instance handle without a wire key-hash" above). See `stress-tests/README.md`.
  Remaining stress ideas: a
  scenario that also churns the reader-side WaitSet/condition graph under participant
  churn; a Bench-style discovery-latency measurement (explicitly out of scope for this
  tier). Plus a loaned-read/write example — the raw/loan API has been real, IDL-generated
  `dcps.idl` operations across **all four** bindings since the 2026-08-22 redesign (not a
  C/C++-only hand-written family anymore; see `design/raw-loan-api.md`), and is
  unit/smoke-tested internally (`writer_vtable_test.zig`/`reader_vtable_test.zig`,
  `JavaSmoke.java`), but **no `examples/` port in any of the 4 bindings** demonstrates
  `take_raw`/`read_raw`/`loan_raw`/`publish_loan_raw` yet — C/C++ have zero exercise even
  internally (nothing stops a C/C++ caller reading a buffer after returning the loan). A
  genuine candidate for a `presence`-style example built cross-binding from the start.

Harness is Python, reusing the examples' `_common.py` pattern.

### Language bindings — .NET

The proposed .NET binding would use inline CDR and P/Invoke for the C ABI.
For the six existing bindings, including Python and Rust, see
[implementation status](implementation_status.md#language-bindings) and the
[distribution model](language-bindings.md).

### dds-rtps interop suite — upstream coverage gaps

[`design/dds-rtps-interop-suite-audit.md`](design/dds-rtps-interop-suite-audit.md) records
areas the upstream OMG dds-rtps test suite doesn't exercise (RESOURCE_LIMITS,
TRANSIENT/PERSISTENT durability behaviour, `--datafrag-size`, KEEP_LAST eviction, deadline
re-arming, multi-topic, post-match ownership re-arbitration, BEST_EFFORT / MTU-boundary
large data, XCDR1/2 content round-trip). These are gaps in the *upstream* suite, not zzdds
work items — revisit only if we upstream fixes or need the coverage for our own validation.

---

## Design and Implementation Tasks

### Concurrency model

zzdds grew one thread per concern: each new periodic need got its own
`std.Thread.spawn` site (the DEADLINE/LIVELINESS timer thread was the tenth; five of the ten
are pure periodic-tick threads with no socket). The settled direction replaces that model
with one shared runtime that has two progress modes: **hosted**, where the runtime's own
workers make progress, and **manual**, where the application drives it (`drive(budget,
max_wait)`, or an external loop). Hosted is the default in an ordinary build; manual is
what RTOS and bare-metal targets use (see the next entry). The threaded model is not kept
as a second option: during migration the runtime sits behind a temporary build option,
and the threaded path is deleted once the runtime replaces it
([migration](design/concurrency/runtime.md#migration-from-the-threaded-implementation),
which also maps each of today's threads onto runtime timers or the transport adapter). Correctness
(ordering, liveliness, teardown, no races) must be verified in both modes.

Specified: the [concurrency and broker contracts](design/concurrency-broker-status.md)
now define the behavioral baseline (take-turns participant/endpoint contexts, one shared
manual/hosted progress engine, listener exclusion with inline eligibility, operation
results/waits, runtime ownership/retirement and the transport boundary). Their open
design items, implementation gates and acceptance criteria are listed in that index.
The runtime core is in `src/runtime/`: take-turns contexts, the ready queue
([publication handshake](design/concurrency/architecture.md#ready-queue-publication)),
timers, the progress backend, the manual `drive` and hosted workers on `std.Io.Threaded`,
and retirement. Every participant uses it: a factory may select the runtime, each participant holds
an owner reference, and creation fails for transports or discovery plugins that run their
own threads (the in-process memory transport, direct discovery, RTPS discovery, UDP and
TCP qualify so far). Received datagrams are copied into each participant's ingress context,
bounded by count and bytes, in aggregate and per peer, and processed in runtime turns (which is what makes a RELIABLE
pair over the memory transport work there); deleting a participant drops what is still
queued. The default runtime, and any runtime built on the readiness backend
(`PollBackend`, over `poll`, or `WSAPoll` on Windows), waits on sockets as well as for work: a UDP transport's sockets become
sources of its participant's runtime instead of running receive threads. One waiter polls
them with the runtime's wake descriptor and hands polling to another waiter when it stops,
and servicing receives what is ready without blocking, round robin across sockets within
its budget. A factory's transport and discovery serve all its participants, so they share
one runtime: creation on another runtime while any of them exists, even disabled, or on one
whose backend waits on no sockets, fails; once they are all deleted, the next participant's
runtime takes over. On the runtime, UDP re-polls its interfaces on a runtime timer at the
configured interval, while any of its ports is listened, rather than on the monitor's
thread, and reports only a change. RTPS messages go to the transport as the
builder's gather list, which UDP passes to `sendmsg` (`WSASendTo` on Windows) without copying it into one buffer,
and on the runtime a UDP send never blocks: a full send buffer drops the datagram, counts
it (`sends_would_block`) and reports `would_block`. A writer then holds that reader's
DATA and sends it once the socket drains, best effort included, so nothing is lost to a
full buffer; protocol messages that would block are lost and regenerated. RTPS discovery runs on the participant's runtime too: SPDP's
announcements and its lease and liveness-probe checks are timers on the runtime clock,
armed for when each is next due (one for the next announcement, one for the earliest
expiry or probe), the SEDP and WLP writers' heartbeats are writer timers, and what
SPDP and SEDP receive is copied into a discovery ingress context, as user data is, rather
than processed on the transport's stack. A discovery plugin serves one participant at a
time, on that participant's runtime; after it, the next participant, on any runtime, starts
with fresh SPDP, SEDP and WLP state, so a factory creates participants again after
deleting them (in every build). A
writer's periodic HEARTBEAT is a runtime timer on the runtime clock rather than a thread,
armed while a reliable reader is matched. The participant's DEADLINE, LIVELINESS and
held-data expiry checks are one timer armed for the earliest time anything is due (no
100 ms poll thread), and timed QoS runs on the runtime clock. Reader and writer
listeners run as turns of the endpoint's own listener context, never on the stack that
changed their status: the change wakes conditions and queues one request per endpoint,
each status kind ordered by when it first became pending and claimed when the turn runs,
and progress that runs internal work only passes them over. Direct discovery still
matches synchronously on the caller's thread, but the listeners that follow run on the
runtime. Deleting a reader or writer from application code waits for a listener
running through it (as a runtime turn, or inline from `notify_datareaders`) to return;
deleting it from any callback chain does not wait. `set_listener` and
`set_listener_ex` from application code return once no callback runs through the
registration they replaced or an earlier replaced one, and do not wait from a callback
chain ([replacement completion](design/concurrency/listeners.md#replacement-completion)),
and a participant deleted from the callback such a setter waits for, or from the release
hook of the listener it replaces, is torn down once the setter returns. Builtin-topic
readers' listeners run as other readers' do. One endpoint's listeners run one at a time, and different endpoints' may
run at once on hosted workers, except that one listener runs one call at a time wherever
it is installed, including as a parent's listener: the core identifies it by its
`listener_identity`, else its `listener_data` (or the registration, when both are null), and a turn whose listener is
running elsewhere leaves the runtime until it returns. `notify_datareaders` runs a reader's
listener inline only when neither the reader's turn nor that listener is running elsewhere
(its own callback chain excepted), and otherwise leaves it to the reader's turn, which
waits for an inline call to return. A registration's `listener_identity`, when set, names
the listener instead of its `listener_data`: the C++ binding passes the object's
`DDS::Listener` subobject (a virtual base, so one per object), and the Java binding keeps
one native context per listener object, so each identifies one application object across
all of its registrations. Deleting a
participant from one of its listeners, including one called by `notify_datareaders`,
finishes once its other listeners in progress, and that traversal, return. On a manual runtime, blocking calls help: a WaitSet
created with that runtime, `wait_for_acknowledgments` on a writer or publisher, and
`wait_for_historical_data` run internal turns and due timers until they are satisfied or
their deadline (on the runtime clock) passes, never listener turns, including when called
from a listener. On a hosted runtime they only observe, except from one of its own
turns, such as a listener's: that worker may be the only one free to run what they wait
for, so they help as on a manual runtime. A RELIABLE write that finds its history full
(RESOURCE_LIMITS) waits the same way, for up to `max_blocking_time`, while readers
acknowledge, and so does a RELIABLE writer's deletion while its unregisters are
acknowledged. Without a selection, creation
uses the process's default runtime: a hosted one with two workers, started at the first
such creation and retired with its last participant (the next creation starts another),
unless the application installs a runtime of its own (creation then fails once that one
retires, until it is replaced) or disables the default. A WaitSet created without a
runtime helps the default for each wait when it is an installed manual runtime, and never
starts one. The default's options come from the process configuration's `default_runtime` (workers
and inline turns; it is always hosted), and `default_runtime_policy` can disable it.
Installing a runtime as the process default is still a Zig call: an installed runtime is an
unretained pointer, which the application keeps valid while it is installed and its
waits run. From any binding, an application creates a runtime of its own, hosted or
manual, as zzdds.idl's `ExecutionRuntime`, drives a manual one with `drive`, and has a
zzdds factory's participants run on it with `set_default_runtime`; the last of the
handle, the selecting factories and their participants to let go finishes and frees it
([first shipped subset](design/concurrency/extension-api.md#first-shipped-subset-versus-complete-design)).
Operations map the
contracts' effect states (commit and cancellation) and waits onto endpoint locks as
[operation effects](design/concurrency/operation-effects.md) describes, for every
operation it lists: waits, blocking writes, takes and WaitSets.
The first vertical slice runs one reliable reader/writer pair through the same trace
under a manual and a hosted driver: match, delivery, the acknowledgment and data waits, a
missed deadline, and retirement begun from listeners, with the runtime's last owner
deleted inside its own listener. Every participant runs on the runtime; tests that check delivery and listeners deterministically
install a manual runtime they drive themselves (`test/support/manual_runtime.zig`).
Remaining work: the gaps above. The review-era
synchronization prototype and bounded models stay on the `concurrency-broker-specs` branch
(see the [evidence inventory](design/probes/README.md)). Advanced extension objects (explicit runtime owners/refs, listener groups, resource
scopes) additionally depend on zidl's managed-reference/construction-only Config
support; the first shipped subset does not.

### Single-threaded / embedded `drive(timeout)` API

Even a minimal two-participant setup runs several background threads. An embedded target
needs a `DomainParticipant.drive(timeout)` that pumps transport polling + `checkTimers()`
from the caller's loop with no threads spawned. On the shared runtime (the default) the
readiness adapter in [transport adapters](design/concurrency/transport-adapters.md) now
exists for UDP: a manual runtime over `PollBackend` runs a reliable pair over
loopback UDP through `drive()` alone, with no thread started by zzdds, and hosted workers
service the same sockets in place of a thread per socket, and RTPS discovery runs there
too, its announcements, lease checks and heartbeats on runtime timers. Sends take the
builder's gather list and never block there, and a writer whose send would block resumes
once the socket drains. In every build, a UDP socket or TCP connection that closes is
freed once nothing uses it, rather than kept until its transport closes, and a channel
naming it fails as closed. TCP runs there too: its listen socket and connections are
sources of the same backend, so a reliable pair over loopback TCP also runs through
`drive()` alone, and dials and sends never block. TCP frames go through the participant's
ingress as UDP datagrams do, and a connection whose frame does not fit stops reading until
it does. Windows runs all of this too, over Winsock: the backend polls with `WSAPoll`,
whose wake is a loopback UDP socket connected to itself, and sockets on it are made
nonblocking, since Winsock has no `MSG_DONTWAIT`. UDP and TCP receive only on a backend,
and listening (or, for TCP, sending) without one fails. An application's own event loop
can drive a manual `ExecutionRuntime` in place of `drive()`, through the
[external-loop C ABI](design/concurrency/runtime.md#external-loop-platform-abi): zzdds
tells the loop which sockets to wait on and wakes it, and the loop calls a bounded
`service` and waits until the deadline `prepare_wait` reports. Not yet built: an MCU
adapter, which would wake the loop from network-driver callbacks, and a thread-affine
ManualDriver.

### Completion-based transport adapter (io_uring)

Not scheduled. A [completion adapter](design/concurrency/transport-adapters.md#adapter-model)
would post receives and sends ahead and consume their results, instead of servicing
readiness. It could be written directly against io_uring or built on `std.Io.Evented`,
but in Zig 0.17.0 none of Evented's backends compile, and a thread outside an Evented
pool cannot call into it, which application threads in the C, C++ and Java bindings
would need to do. Check each Zig release for Evented's status, including an official way
for outside threads to wake it (until then an Evented backend would wake through an
`eventfd`; see [adopting other `std.Io` backends](design/concurrency/transport-adapters.md#adopting-other-std-io-backends)).
Revisit when Evented builds and supports that, or when measurements show the readiness
adapter is the bottleneck.

### External-loop API v2

Not scheduled. The [external-loop platform ABI](design/concurrency/runtime.md#external-loop-platform-abi)
hands the application's loop each socket zzdds waits on, through `watch`. That covers
every source zzdds has, the shared-memory inbox's doorbell included, since it is an
AF_UNIX socket ([shared-memory inbox](design/shmem-inbox-transport.md#doorbell)).
Possible additions:
- an aggregate descriptor on POSIX: one epoll or kqueue fd for the loop to wait on,
  instead of a `watch` call per socket, for loops that prefer a single source;
- an optional Windows `HANDLE` hook, for loops built on `WaitForMultipleObjects` or IOCP
  rather than on sockets;
- the size or version field the descriptor takes at 1.0
  ([bootstrap validation](design/concurrency/runtime.md#bootstrap-validation-and-publication)).

Revisit when an application needs one, or before 1.0 fixes the descriptor's layout.

### CDR-layer allocator scoping vs. the entity layer

There is a real seam between two allocator layers that Tier 2/3 sit on top of:

- The **entity layer** already takes per-entity allocators
  (`zzdds_create_factory_with_allocator`, the `_with_allocator` entity constructors).
- The **CDR layer** (`zidl-cdr`, used to decode string/sequence fields inside samples) is a
  single **process-wide** global by an explicit zidl design decision — a decoded field is
  later freed by a generated `{Type}_free()` with no per-call context.

Consequences to resolve: (1) Tier 2's "separate data-plane allocator" premise is only
partly achievable while CDR-decoded field storage is process-wide; (2) the
generated-class-lifecycle doc documents a correctness hazard when an entity's
`_with_allocator` allocator differs from the process-wide CDR one. Options span promoting
the CDR allocator to per-participant (a zidl API change), constraining entity allocators to
always equal the process-wide CDR one, or splitting "scratch/temp" from "owned sample field
storage". Output: a design doc.

### C++ entity implementation selection

The [zzdds plugin](../tools/zidl_plugin/main.zig) generates typed wrappers for
application IDL. The C++ core binding still selects concrete entity classes through
`cpp_impl_override_args` in [build.zig](../build.zig). If that selection moves into
a plugin, both the DDS and zzdds extension passes must construct the same wrapper
for a given entity, including when a listener receives it.

### Internal (same-participant) notification mechanism

Same-participant discovery uses the RTPS built-in endpoint machinery.
[`BuiltinPair.matchRemote`](../src/discovery/builtin_endpoint.zig) marks local
proxies so the reader can skip the initial ACKNACK and the writer can skip
liveness probes and idle heartbeats. A writer with unacknowledged data can
still send heartbeats. Local delivery can still incur serialization, socket
traffic and repair work under contention.

Before introducing a direct notification path, measure the cost of local
discovery traffic and document the required ordering and delivery guarantees.
Decide whether to include user topics alongside built-in endpoints. Account for
TRANSIENT_LOCAL history, coherent sets and mixed local and remote readers.
Switching to `MemoryTransport` alone retains the RTPS state machines. Plan a
phased migration that can verify each path independently.

### Discovery bootstrap latency

A September 2026 loopback capture of two `liveliness-lost` processes showed
initial SPDP announcements within 4–9 ms of startup, but SEDP traffic between
peers only after about 1.5 s. An October capture discussed under [Testing](#testing)
showed discovery completing within milliseconds. Measure how often each case
occurs and what delays the slower matches.

[SPDP](../src/discovery/spdp.zig) announces immediately after setting up reception.
The default period is 3 s. Discovering a new participant temporarily halves the
period. A peer that joins multicast after the initial send may therefore wait for
a later announcement. The captures alone do not prove that this caused the delay.

Use zzest to measure startup to first match, varying participant count, startup
stagger, packet loss and CPU load. Record multicast join, first SPDP receipt, SEDP
exchange and matching separately. Compare retry intervals against packet counts,
CPU time and tail latency before changing defaults or shortening integration test
deadlines. Frequent announcements can compete with other discovery work, as seen
in the [TypeLookup loopback test](../test/dcps/type_lookup_loopback_test.zig)
under Valgrind.

When reading a capture, correlate the sender's GUID prefix with `INFO_DST` when
present. Built-in entity IDs repeat across participants. Check the link-layer
format before parsing loopback captures.

---

## CI / Release Platform Coverage

Audit of `build.zig` options, `scripts/run_deterministic_matrix.py`, `ci.yml`, and
`release.yml` against the platform/build-type matrix they exercise. Original ranking
2026-08-16; progress notes below from PR #65 (2026-08-18), the 2026-08-28 CI pass, and the
2026-09-02 release-prep pass (musl lane + prebuilt-bundle consume check + CHANGELOG-sourced
release notes).

### Landed

- **DebugAllocator lane on `test-other`** (PR #65) — `zig build test -Ddebug-allocator=true`
  now runs on Linux ARM64, macOS ARM64, and Windows x86_64, additive to `test-linux-matrix`'s
  existing step.
- **`ReleaseFast` built and tested** (PR #65) — `run_deterministic_matrix.py` gained a
  `release-fast` step (so `test-linux-matrix` covers it on Linux x86_64) and `release.yml`'s `test`
  job runs `zig build test -Doptimize=ReleaseFast` on all four platforms.
- **C/C++ binding smoke tests everywhere** (PR #65 for `ci.yml`; 2026-08-28 for `release.yml`)
  — `zig build test-bindings -Dc-binding -Dcpp-binding` runs on all `test-other` /
  `release.yml` `test` platforms (Java added on Linux ARM64 + macOS; Windows Java/JNI
  enabled after the Winsock socket-cleanup fix, 2026-09-25).
- **Prebuilt SDKs** — the [release workflow](../.github/workflows/release.yml)
  packages ReleaseSafe bundles for Linux, macOS and Windows on x86_64 and ARM64.
  Windows uses ZIP archives. Linux and macOS use compressed tar archives.
  `libzzdds` exports the CDR C API. The
  [bundle verifier](../scripts/verify_release_bundle.py) rejects a second static
  CDR library, checks the relocated install, and runs the bundled `zidl` with
  `zidl-gen-zzdds`. It checks CMake consumers, pkg-config where available, Java,
  the Python wheel and the Rust SDK. macOS skips the live example run.
- **musl / static Linux target lane** (2026-09-02) — `zig build test -Dtarget=x86_64-linux-musl`
  now runs in `run_deterministic_matrix.py` (so `ci.yml`'s `test-linux-matrix` covers it) and
  `release.yml`'s `test` job (Linux x86_64 only). A `-linux-musl` binary is statically linked
  and runs natively on the glibc runner, so this is full-suite execution coverage
  (1076/1076), not just a build check — closes "`-Dtarget` is never actually cross-compiled".
- **Release notes sourced from `CHANGELOG.md`** (2026-09-02) — `release.yml`'s `publish` job
  builds the GitHub-release body from the curated, date-headed `CHANGELOG.md` sections
  written since the previous release tag (`scripts/extract_changelog.py`), falling back to
  raw commit subjects only if that yields nothing, and always appending a `compare` link.
- **macOS linking** — [build.zig](../build.zig) uses
  [an export fix](../scripts/fix_macos_dylib_exports.sh) for `___dso_handle`
  in `libzzdds.dylib` (ziglang/zig#24370). Recheck the workaround at Zig upgrades.
- **`ReleaseSmall` lane** — runs the normal `zig build test -Doptimize=ReleaseSmall`
  command in the deterministic matrix and across the release platform matrix.
  The Zig 0.16 LLVM workaround was removed after the full 1,230-test suite passed
  on Zig 0.17.0's normal Linux x86_64 backend.

### Deferred (investigation trails exist)

- **TSan lane on macOS ARM64** — even `test-tsan-self-check` segfaults before app code;
  likely an upstream Zig/LLVM `libtsan` gap (`pthread_introspection_hook_install` private-API
  drift). Revisit when Zig bundles a newer LLVM. Trail:
  `zz-dev/macos-tsan-crash-investigation.md`. (TSan on Windows: Clang/LLVM has no supported
  target. Extending `examples-tsan` to macOS is a separate follow-up.)

### Still open, ranked

1. **Real vendor/self RTPS interop** (Connext / Cyclone / CoreDX / self) runs only on Linux
   x86_64 — no vendor interop on Windows, macOS, or ARM64. Windows does get zzdds-to-zzdds
   wire and discovery coverage from the examples and the integration tests (every binding
   pair). Self-interop through dds-rtps on Windows is deliberately not planned: its Python
   harness is POSIX-only (`pexpect.spawnu`, `fork`, SIGINT), and porting it upstream buys
   little over that coverage.
2. **musl coverage is x86_64-only, and there is no static-`libzzdds` bundle** — the new lane
   (see *Landed*) cross-builds and runs `x86_64-linux-musl`; `aarch64-linux-musl` would need
   qemu to execute. Separately, `build.zig` still only builds `libzzdds` as a shared library
   (`.linkage = .dynamic`, no `-Dlinkage` option), so there's no static-archive/musl variant
   in `package-libs`' bundle set — deferred until a concrete consumer asks for one. (Note:
   Linux glibc release bundles and `manylinux_2_28` wheels now target `glibc 2.28`, Intel
   macOS `macos-15-intel` and Windows ARM64 `windows-11-arm` are covered in CI and releases,
   Windows bundles ship as `.zip`, Java ships `share/java/zzdds.jar` + standalone
   `zzdds-<version>.jar` with `$ORIGIN`/`@loader_path` JNI RPATH, and releases include
   `SHA256SUMS.txt`.)
3. **`zzdds.pc` on Windows is unverified** — the CMake path is covered there (see *Landed*,
   2026-10-30), but the `-l`-style `zzdds.pc` has not been linked with a MinGW/clang
   toolchain against `lib/zzdds.lib`; `verify_release_bundle.py` runs that step only where
   `pkg-config` and a `cc` are on PATH. MSVC consumers do not use pkg-config.
4. **Valgrind has no viable non-Linux equivalent** — treat as Linux-only unless a specific
   non-Linux memory bug motivates revisiting.

---

## Deferred / Out of Scope for v1

- **DDS-RPC** — deferred; no concrete use case yet.
- **DDS-XRCE** — embedded profile; a separate project or downstream fork.
- **TRANSIENT / PERSISTENT durability** — requires a persistence service; deferred.
- **MultiTopic** — complex; deferred. `vtCreateMultiTopic` (`src/dcps/participant.zig`)
  always returns nil and no `MultiTopicImpl` exists. A binding's `create_multitopic`
  *marshaling* can work correctly all the way to the nil return with no error — easy to
  mistake for partial functionality. It isn't; nothing behind it works in any binding.
- **Retroactive unmatching for ignored publications/subscriptions** — the ignore APIs
  filter future discovery callbacks; ignoring an already-discovered endpoint is a permitted
  no-op. Actively removing existing RTPS proxies is deferred unless a use case needs it.
- **Make `InterfaceMonitor` a real, complete thing for zzdds** — three related gaps, bundled
  as one future initiative rather than three scattered items, because they share a root
  cause (only the polling backend exists, item 1 below) and a natural landing order (backends
  first, then the two consumers that would actually benefit from them):
  1. **Platform-specific backends** — `monitor/netlink.zig` (Linux), `monitor/pf_route.zig`
     (macOS/BSD), `monitor/windows.zig` (NotifyIpInterfaceChange) — deferred; the polling
     monitor is sufficient today. `InterfaceMonitor.Vtable` itself (`interface.zig:350`,
     `start`/`stop`/`enumerate`/`deinit`) needs no change — a backend is a drop-in `ctx`+
     `vtable` pair, exactly like `PollingMonitor` is today. Contract any of the three must
     satisfy: (a) **deliver, don't just detect** — `on_change(cb.ctx)` fires from the
     backend's own detection thread promptly after the underlying kernel event (netlink
     `RTM_NEWADDR`/`RTM_DELADDR`, PF_ROUTE `RTM_NEWADDR`/`RTM_DELADDR`, Windows
     `MibAddressInstanceChange`), not batched behind an arbitrary delay — a small, bounded
     coalescing window (10-50ms) to absorb a burst of near-simultaneous address changes is
     fine, since it's a fixed, documented latency floor, categorically different from
     polling's unbounded-until-next-tick latency; (b) **fall back to `PollingMonitor` on init
     failure, don't fail hard** — `polling.zig`'s own doc comment already states the intent
     ("the polling monitor is still available as a fallback and for testing", `:7`-`:9`); a
     permission failure opening a netlink/PF_ROUTE socket (e.g. a locked-down container) or an
     unsupported OS version must transparently construct a `PollingMonitor` instead of failing
     transport construction; (c) **`enumerate()` stays the single source of truth** — a
     backend may internally track structured per-address add/remove events, but must still
     answer `enumerate()` with a full, current snapshot on demand (as
     `PollingMonitor.vtEnumerate`, `:325`, does today), so every consumer's diff logic
     re-derives added/removed sets from two `enumerate()` snapshots rather than trusting a
     backend to hand over pre-diffed events — keeps reconciliation logic (and its bugs, its
     tests) in one place per consumer regardless of backend.
  2. **TCP gains topology awareness.** `design/transport-channel.md` revision 0.2 (superseded
     by 0.3, kept in git history) worked out a concrete design, deliberately not carried into
     the shipped spec or the transport-channel PR: `TcpConfig` has no keepalive, connect
     timeout, or write deadline (`config/schema.zig` `TcpConfig`, `:70`-`:86`), so a TCP
     connection whose local interface disappears is invisible until the OS's own unbounded
     passive failure detection eventually fires (commonly tens of minutes on Linux with
     default `tcp_retries2` and no keepalive). `TcpTransport.vtSetLocatorChangeHandler`
     (`tcp.zig:723`) already stores a `locator_change_handler` that is silently never
     invoked — grepped, zero `.on_change(` call sites in the file — dead plumbing this work
     would complete rather than invent. The worked-out approach: give `TcpTransport` its own
     `InterfaceMonitor` (optional-injection, mirroring `UdpTransport.init`'s existing `mon:
     ?InterfaceMonitor` parameter, `udp.zig:492`-`503`); track each connection's concrete
     local address via `getsockname()` (already used at `tcp.zig:661`,`:667` for a different
     purpose) right after `connect()`/`accept()` succeeds; on a topology event, fire
     `locator_change_handler` when the listen address itself is affected and proactively
     shut down any connection whose local address just disappeared, instead of waiting on the
     OS. The transport-channel work (`design/transport-channel.md` §5) built the API this
     should fire through — `ReceiveHandler.on_channel_closed` — so landing this needs no
     further Channel-side API change; it only needs to call the existing connection-close
     path (`closeConnFdOnce`) at the right moment.
  3. **Shared `InterfaceMonitor` instance across a participant's transports.** Once (2) gives
     TCP its own monitor, having UDP and TCP each own an independent instance (two polling
     threads, or eventually two netlink sockets, doing redundant work) is correct but
     wasteful. Sharing one instance is blocked on the same constructor-chain plumbing noted
     in (2)'s design: reaching UDP's concrete monitor from where TCP is constructed
     (`participant.zig`'s `owned_tcp_transport`, built inside `DomainParticipantImpl.init`)
     needs a new parameter threaded through `DomainParticipantFactoryImpl.init` and
     `DomainParticipantImpl.init`, rippling through at least the six call sites in
     `raw_ops.zig`/`c_abi/extensions.zig` that construct a factory directly. Do this at the
     same time as (2), not before it — no reason to duplicate the monitor for even one
     release cycle if the constructor plumbing is being touched anyway.

  None of the three is required for or blocked by the transport-channel work
  (`design/transport-channel.md`) — that spec ships `Channel`/`sendOnChannel` for both
  transports and `on_channel_closed` firing from paths that already exist today (TCP natural
  connection death; UDP's existing, pre-existing interface-monitor-driven socket teardown).
  This item is what makes TCP's own local-interface-loss detection prompt, which today it
  is not — deliberately out of scope for that PR, deliberately tracked here instead.
- **True zero-copy (zero serialization) / raw native-representation (POD) loans** — out of
  scope, not just deferred. A loan that hands the application a pointer to an unserialized,
  fixed-layout native struct is fundamentally at odds with IDL as a platform-agnostic data
  representation, and with the QoS, security, and RTPS wire assumptions the rest of the
  stack relies on. Applications needing that class of performance should use a mechanism
  that doesn't carry representation-independence, QoS, or security. The **raw-byte loan**
  APIs (`take_raw`/`read_raw`/`loan_raw` — the application serializes directly into, or
  reads directly out of, an internal CDR buffer) stay and are the supported "avoid a copy"
  path.
- **Shared memory by default** — measure the opt-in transport under real workloads
  before changing the default. Same-host participants can already exchange RTPS
  messages through [inboxes](design/shmem-inbox-transport.md) and lend larger
  payloads through [shared segments](design/shmem-payload-segments.md).
  See the [zero-copy design](design/shmem-zero-copy.md) for the role of loaned views.
- **Blocking `loan_raw`** — wait up to `max_blocking_time` for a free buffer instead of
  failing with `OUT_OF_RESOURCES`. Deferred until a producer needs it: with per-reader
  quotas and a growable SHMEM segment, exhaustion means a cap is too small, and RELIABLE
  publish already blocks under RESOURCE_LIMITS.
- **Other protocol/discovery plugins** — QUIC, MQTT, custom hardware channels, and
  mDNS/DNS-SD are extension points only; no v1 implementation is planned.
- **PKCS#11** — out of scope for v1; the security plugin interface must not preclude it.
- **Standalone `zz-iot/zzdds-examples` GitHub repo** — not yet archived/deleted after the
  fold into `examples/` (0 stars/issues/PRs, so no audience being misdirected).

---

## Open Questions

- **Key material storage** — file-based PEM certs to start when DDS Security is implemented;
  HSM abstraction deferred.
