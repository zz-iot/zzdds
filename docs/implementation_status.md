# Zenzen DDS — Implementation Status

Source-backed reference for what is and isn't implemented. See `docs/roadmap.md` for
planned work, `CHANGELOG.md` for the change history, and `docs/decisions.md` for stable
design decisions with rationale.

---

## Transport Layer

| Component | Status | Source |
|---|---|---|
| `UdpTransport` (IPv4 + IPv6) | Complete | `src/transport/udp.zig` |
| `MockTransport` (queued delivery, test harness) | Complete | `src/transport/mock.zig` |
| `MemoryTransport` (synchronous in-process) | Complete | `src/transport/memory.zig` |
| `LossyTransport` (wraps any transport, fault injection) | Complete | `src/transport/lossy.zig` |
| `InterfaceMonitor` (polling) | Complete | `src/transport/monitor/polling.zig` |
| `TcpTransport` (IPv4 + IPv6, length-prefix framing) | Complete | `src/transport/tcp.zig` |
| `ShmemTransport` (same-host inboxes; payloads of `transport.shmem.inline_below` (4 KiB) and more by reference through the writer participant's segment; opt-in, `transport.shmem.enabled`) | Complete | `src/transport/shmem/`, `src/transport/composite.zig` |

## Discovery

| Component | Status | Source |
|---|---|---|
| `SpdpSedpDiscovery` (SPDP + SEDP over UDP) | Complete | `src/discovery/spdp.zig`, `sedp.zig` |
| `DirectDiscovery` (in-process, synchronous) | Complete | `src/discovery/direct.zig` |
| Static config discovery | Not implemented | — |
| Centralized broker discovery | Partial: [zzdds-broker](discovery-broker.md) serves one domain and tag on one listener. A participant beside SPDP is admitted by the broker over one UDP or TCP address, IPv4 or IPv6, uploads its inventory, installs the broker's view into discovery, keeping remote participants only while the broker's freshness markers hold them, and reports readiness (`wait_discovery_ready`, `get_discovery_status`, `set_discovery_listener`); a lost session is re-admitted afresh; broker-only discovery (`DISCOVERY_BROKER`) runs, its own endpoints matching with the broker out; the view can be narrowed to topic candidates (`BROKER_VIEW_TOPIC_CANDIDATES`) or topic/partition candidates (`BROKER_VIEW_TOPIC_PARTITION_CANDIDATES`); broker-only peers exchange WLP and, when enabled, TypeLookup messages directly | `src/broker/` |
| mDNS / DNS-SD discovery | Not implemented | Extension point only |

## RTPS Protocol

| Component | Status | Notes |
|---|---|---|
| Message framing (parser + builder) | Complete | `src/rtps/message/` |
| History cache (KEEP_LAST, KEEP_ALL) | Complete | `src/rtps/history.zig` |
| `StatefulWriter` / `StatefulReader` (reliable) | Complete | `src/rtps/writer_sm.zig`, `reader_sm.zig` |
| `StatelessWriter` / `StatelessReader` (best-effort) | Complete | Same files |
| HEARTBEAT / ACKNACK / GAP | Complete | [Idle built-in and broker heartbeats](design/concurrency-broker-status.md#idle-heartbeats) can use Final and share UDP datagrams. To a reader reached only over shared memory or TCP, which report their losses: no HEARTBEAT per sample, and the periodic one only while it owes an acknowledgment (`docs/design/reliability-over-reliable-transports.md`) |
| DATA_FRAG fragmentation + reassembly | Implemented | Writers size fragments per reader path. Over UDP, the datagram limit can reduce the configured `rtps.fragment_size`. SEDP, WLP and TypeLookup writers also use this setting. A reassembled sample keeps fragment 1's source timestamp and inline QoS: status info (a fragmented dispose or unregister), key hash, lifespan and coherent-set membership. See [transport limits](design/reliability-over-reliable-transports.md#fragments). |
| HEARTBEAT_FRAG / NACK_FRAG | Complete | Fragment ACK/retransmit; per-proxy stale-count suppression (§8.3.8.12–13) |
| `PID_COHERENT_SET` (0x0056) inline QoS | Complete | Emitted on coherent-set members; sets end on an end marker, a sample of another set or one outside any set; incomplete sets are discarded (RTPS 2.5 §8.7.6) |
| `PID_GROUP_SEQ_NUM` (0x0064) inline QoS | Complete | Emitted by Publisher on every write under ordered/coherent access; used to sort on `begin_access` |
| `PID_GROUP_COHERENT_SET` (0x0063) inline QoS | Complete | The group set's id, on every sample and End Coherent Set marker of a GROUP coherent set; the subscriber assembles group sets by it. Sent to every reader, whatever its vendor |
| `PID_WRITER_GROUP_INFO` (0x0065) inline QoS | Emitted only | On GROUP coherent-set samples and End Coherent Set markers; not checked against discovery on receive |
| Writer Liveliness Protocol (P2P endpoints) | Implemented (RELIABLE reader only) | `src/discovery/wlp.zig`; advertised via `BUILTIN_ENDPOINTS` in `src/dcps/participant.zig`. BEST_EFFORT reader path (§8.4.13.3) not implemented |

## DCPS

| Component | Status | Notes |
|---|---|---|
| `DomainParticipantFactory` | Implemented | `get_instance()` returns the process-wide factory until `delete_instance()`. Applications can also create independent factories. See `src/c_abi/extensions.zig`. |
| `DomainParticipant` | Complete | |
| `Publisher` / `Subscriber` | Complete | `begin_coherent_changes`, `end_coherent_changes`, `suspend_publications`, `resume_publications` all implemented; `begin_access` / `end_access` implement ordered INSTANCE/TOPIC/GROUP sort; `suspend_publications` + `begin/end_coherent_changes` interplay is correct (suspension window re-armed atomically after each coherent flush) |
| `DataWriter` / `DataReader` | Complete | |
| `Topic` | Complete | |
| `ContentFilteredTopic` | Implemented | Filters incoming samples. The zzdds extension `set_filter_expression` replaces the expression in place. See [field access](#filter-field-access). |
| `WaitSet` | Complete | |
| `ReadCondition` | Complete | |
| `QueryCondition` | Implemented | Combines state masks with a filter expression during read and take. See [field access](#filter-field-access). |
| `StatusCondition` | Complete | |
| `GuardCondition` | Complete | |
| All 22 QoS policies represented + matched | Mostly complete | Runtime enforcement is broad, but keyed-instance behavior still has gaps; see known limitations |
| OWNERSHIP QoS enforcement | Partial | Per-instance when inline `PID_KEY_HASH` or registered `TypeSupport.compute_key_hash` is available; otherwise keyed samples collapse to the NIL instance handle |
| `on_publication_matched` / `on_subscription_matched` | Complete | `src/dcps/writer.zig`, `src/dcps/reader.zig` |
| `SampleLostStatus` / `on_sample_lost` | Complete | GAP-derived loss counting in `reader_sm.zig`; callback thread via `DataCallback.on_sample_lost` |
| `LivelinessChangedStatus` / `on_liveliness_changed` | Complete | Per-writer lease tracking in `DataReaderImpl`; expiry detected in `checkTimersFn` |
| `initial_peers` config wiring | Complete | `transport.udp` and `discovery` lists merged: `src/dcps/participant.zig`, `spdp.zig` |
| Instance lifecycle (ALIVE / DISPOSED / UNREGISTERED) | Complete | |
| `read()` / `take()` with all state filters | Complete | |
| `SampleInfo` core fields | Implemented | Includes state, source timestamp, handles and `valid_data`. For copied and pinned batches, `src/dcps/reader.zig` computes `sample_rank`, `generation_rank` and `absolute_generation_rank` per instance. |
| `get_builtin_subscriber` / built-in topics | Complete | Built-in Subscriber/DataReaders exist; participant/publication/subscription/topic samples are pushed; `DCPSTopic` populated from `vtCreateTopic` and SEDP callbacks. Publication and subscription samples, and `get_matched_publication_data` / `get_matched_subscription_data`, carry every policy their endpoint announces; one it didn't announce is left unset. TRANSPORT_PRIORITY and RESOURCE_LIMITS of a discovered topic are unset: endpoints don't announce them |
| `ignore_participant` | Complete | Removes from discovered list; adds to ignore list; subsequent SPDP announcements from that prefix are dropped |
| `ignore_topic` / `ignore_publication` / `ignore_subscription` | Complete | Filters future discovery callbacks; publication/subscription ignores do not retroactively remove already-matched proxies |
| `wait_for_historical_data` | Implemented | Waits for history owed by writers matched when the call begins. Later matches do not extend the wait. Volatile and best-effort readers return immediately. See `vtWaitForHistorical` in `src/dcps/reader.zig`. |
| `get_discovered_participants` / `get_discovered_participant_data` | Complete | `participant.zig` |
| `get_discovered_topics` / `get_discovered_topic_data` | Complete | Populated from SEDP writer/reader callbacks; deduplicated by (topic_name, type_name). A local topic's QoS is its own; a discovered one's is its first endpoint's |
| `contains_entity` | Complete | Checks participant, publishers, subscribers, topics, writers, readers |

### Filter field access

`ContentFilteredTopic` and `QueryCondition` share the evaluator in
[`src/dcps/filter.zig`](../src/dcps/filter.zig). The parser records up to eight distinct
field names. For multiple references, including repeats of one name, the evaluator
tries `TypeSupport.get_fields` once per evaluation. Generated wrappers for all six
languages can read those fields in one pass on types with a field mask. A single
reference, more than eight names, a missing batch callback or a failed batch uses
individual lookups.

Register the generated type support or provide `get_field` for field filtering.
Without it, [creating a query condition](../test/dcps/reader_vtable_test.zig)
with a non-empty expression returns nil. An empty expression still works as a
state filter. A [content-filtered reader](../test/dcps/get_field_refresh_test.zig)
without a getter skips the expression until a getter is registered. During
evaluation, errors such as an unknown field pass the sample through.

When a type's XTypes metadata is registered, as generated registrations do, filters also
read fields through its complete TypeObjects: nested members such as `inner.x`, which the
generated getters don't reach, and every field of a type support without `get_field`
([tests](../test/dcps/dynamic_filter_test.zig); [design](design/dynamic-data.md)). The
generated getter answers first for types registered from Zig, C and C++, and the
TypeObjects for types registered from Python, Java and Rust, where the benchmarks found
them faster (`TypeSupport.field_access`, `zzdds_set_type_field_access` in the C ABI, and
`set_type_field_access` in those runtimes). `-Ddynamic-types=false` leaves this out, and
`xtypes.dynamic_data_filtering = false` turns it off for a participant.
`zzdds_cdr_filter_match` evaluates a ContentFilteredTopic's filter over a serialized
sample, as its reader would; `zig build bench-filter` uses it to compare the two paths.
See [language bindings](language-bindings.md) for callback contracts and copy costs.

### Raw read and take loans

The [raw reader operations](../idl/dcps.idl) accept a read or query condition
in both copy and loan modes. A condition supplies the state masks in place of
the explicit masks. A zero `_maximum` on the payload sequence requests a loan.
Return the loan through the reader with `return_loan_raw`.

## Security

| Component | Status | Notes |
|---|---|---|
| Security plugin interface | Complete | `src/security/interface.zig` |
| Noop pass-through | Complete | `src/security/noop.zig` |
| DDS Security v1.2 (Authentication, AccessControl, Cryptographic) | Not implemented | See `docs/design/security-pipeline.md` |

## XTypes

| Component | Status | Notes |
|---|---|---|
| Type metadata registration | `zzdds_register_type_metadata` (C), `registerTypeMetadata` (Zig, Java), `register_type_metadata` (Python, Rust) | Takes zidl's generated TypeInformation and TypeObjects; each generated `TypeSupport` register call also makes it, for every type zidl generates them for |
| Built-in topic data members (1.3 Annex D) | `representation` and `type_information` in Publication-, Subscription- and TopicBuiltinTopicData, and `type_consistency` in SubscriptionBuiltinTopicData, when `-Dxtypes=true`. `type_information` is what the endpoint announced in `PID_TYPE_INFORMATION` (a local Topic's: its registered type's), decoded into `DDS::XTypes::TypeInformation`, Annex B's TypeObject IDL, which is in `dcps.idl` for every binding; absent when there is none or it doesn't decode. A reader that announced no `PID_TYPE_CONSISTENCY` shows the policy it is judged by | A topic first discovered through a remote endpoint keeps that endpoint's `type_information` |
| `PID_TYPE_INFORMATION` in SEDP announcements | Writers and readers, when `-Dxtypes=true` and the type's metadata is registered | |
| TypeLookup service | Server: getTypes and getTypeDependencies, from registered metadata. Client: getTypes for a remote endpoint's type when matching needs it; TypeObjects checked against their identifiers and cached, minimal ones derived from complete ones when a server sends those; the types compared under 1.3 assignability | Big-endian replies are dropped; the client never sends getTypeDependencies |
| Type consistency enforcement (1.3 §7.6.3.4) | Matching on types when both endpoints have type information: equal minimal identifiers, or the reader's type assignable from the writer's; else type names. Each reader's `type_consistency` (TypeConsistencyEnforcementQosPolicy, 1.3's defaults unless set, immutable once enabled) judges the writers it pairs with and is announced in `PID_TYPE_CONSISTENCY`; remote readers' policies are honored. INCONSISTENT_TOPIC counts endpoints whose types are inconsistent | TypeConsistencyEnforcementQosPolicy can't be set from QoS profiles. INCONSISTENT_TOPIC is counted by the 1.3 defaults, whatever a local reader's policy. A remote reader with TypeInformation but no policy is taken at the defaults, not as DISALLOW (see `design/type-consistency.md`). A pair whose remote type can't be fetched waits; in-process discovery fetches none. Without the TypeLookup service (`-Dtype-lookup=false` or `xtypes.type_lookup_enabled = false`), differing identifiers match on type names |
| Built-in types (1.3 §7.6.5, Annex E) | `DDS::String`, `DDS::KeyedString`, `DDS::Bytes` and `DDS::KeyedBytes` (`idl/builtin_types.idl`), registered with their metadata on every participant as it is created, so a disabled one can create their topics too. Typed writers and readers in Zig (`zzdds.builtin_types.DDS`), C (`builtin_types_zzdds.h`, in libzzdds), C++ (`builtin_types_zzdds.hpp`, with installed sources), Java (`io.zzdds.builtin`, in `zzdds.jar`), Python (`zzdds.builtin_types_zzdds`) and Rust (`zzdds::builtin_types`), generated by `zidl-gen-zzdds`, with Annex E's writer operations: `register_instance_w_key`, `unregister_instance_w_key`, `dispose_w_key`, `get_key_value_w_key`, `lookup_instance_w_key`, `write_string_w_key`, `write_bytes_w_key`, `write_w_bytes` and their `_w_timestamp` forms. Registering a built-in type's name again, keyed as it is, succeeds and changes nothing; keyed otherwise, it is refused. `-Dbuiltin-types=false` leaves them out | `StringDataWriter` and `StringDataReader` take `DDS::String`, the wrapper, as every generated type's do, not a bare string. `register_instance_w_key_w_timestamp` ignores the timestamp, as `register_instance_w_timestamp` does: registering sends nothing |

## Language Bindings

For application IDL, `zidl --plugin zzdds` runs
[`zidl-gen-zzdds`](../tools/zidl_plugin/main.zig) to generate typed writers, readers
and type support for Zig, C, C++, Java, Python and Rust. zzdds installs both tools
together. See [language bindings](language-bindings.md) for generation and registration.

| Component | Status | Notes |
|---|---|---|
| C ABI (`zzdds_c.h` + `libzzdds`) | Complete | Opaque handle + free-function surface; DDS API header from `zidl -b c --generate-interfaces`; C export wrappers from `zidl -b zig --zig-generate-c-api` |
| TypeSupport C-ABI shim | Implemented | `src/c_abi/typesupport.zig` bridges key hashing and field access. The `_batch` registration variants add an optional multi-field callback. |
| Build artifacts | Complete | `libzzdds` (which exports zidl-cdr's C API; no separate archive), `zzdds.pc`, `zzdds-config.cmake` (with `find_library` for cross-platform) installed by `zig build install` |
| Zig binding | Implemented | Native DDS interfaces and generated typed wrappers. `TypeSupport.register` installs the generated field accessors. See [Zig generator](../tools/zidl_plugin/zig.zig). |
| C++ binding | Implemented | Generated entity implementations and listener bridges. Typed readers, writers and type registration accept shared pointers to DDS entities. See [C++ generator](../tools/zidl_plugin/cpp.zig). |
| Java binding | Implemented with limitations | JNI bridges entity operations including `get_datareaders`, QoS and status marshaling, listener callbacks and `io.zzdds.ext` extensions. Some generated listener implementation methods still throw `UnsupportedOperationException`. See [Java smoke tests](../test/bindings/smoke/JavaSmoke.java). |
| Python binding | Implemented | Generated interfaces, the `python_runtime/` C extension and pure-Python `zidl_cdr` runtime. Build with `-Dpython-binding=true`. Release bundles and `cp311-abi3` wheels include the binding. See the [Python design](design/python-bindings-plan.md). |
| .NET binding | Not implemented | Planned; inline CDR + C-ABI layer via P/Invoke |
| Rust binding | Implemented | Generated FFI, safe wrappers in `rust_runtime/` and the pure-Rust `zidl_cdr` crate. Build with `-Drust-binding=true`. The SDK installs both crates under `rust/`. See the [Rust design](design/rust-bindings-plan.md). |

## Wire Interop Verified

The counts below record individual verification runs. For the active vendor and
platform matrix, see the [CI workflow](../.github/workflows/ci.yml).

| Peer | Status | Scenarios |
|---|---|---|
| Cyclone DDS | Verified | bidirectional; 48/48 dds-rtps test suite |
| OpenDDS | Verified | pub/sub, fragmented |
| FastDDS | Verified | bidirectional; 48/48 dds-rtps test suite |
| RTI Connext | 89/89 (Connext→zzdds); 84/89 (zzdds→Connext) | 5 open interop gaps in the zzdds→Connext direction for GROUP_PRESENTATION scenarios |

## Test Coverage

`zig build test` runs the deterministic unit/integration suite, including Tier 1
unit tests, Tier 2 mock/intraprocess DCPS tests, and fuzz corpus regression tests.
See `docs/testing.md` for how to run the full suite.

---

## Known Limitations

**Keyed instances without a usable key hash.** `resolveKeyHash` in
[`src/dcps/participant.zig`](../src/dcps/participant.zig) honors an inline
`PID_KEY_HASH`, including an all-zero hash. If absent, it calls the registered
`compute_key_hash` for a live sample or `compute_key_hash_key_only` for a key-only
dispose or unregister. Without the appropriate callback, samples share the zero
fallback hash. This can combine distinct instances for ownership, time-based
filtering, history and instance state. TypeLookup does not supply these callbacks.

**Scatter-gather fallback.** UDP, TCP and shared memory implement
`send_gather`. For transports without that hook,
[`Transport.sendGather`](../src/transport/interface.zig) forwards
one buffer directly and flattens multiple buffers on the stack up to
`max_flattened_send`. Larger lists fail with `MessageTooLarge`.

**`encode_payload` allocates on the noop path.** The `Cryptographic.encode_payload`
interface writes into an `ArrayListUnmanaged` even in the noop case. A tagged-union return
would eliminate this allocation. Deferred until a real Cryptographic implementation is begun.

**Path MTU.** UDP reports the largest datagram it can send locally. That limit
does not account for the network path. Configure `rtps.fragment_size` conservatively
when avoiding IP fragmentation matters.

**GUID generation platform fallbacks.** `.random` uses OS entropy on Linux, BSD, and Apple
platforms, but unsupported OS tags fall back to a clock/counter-seeded CSPRNG. `.host_based`
uses PID/time on supported OSes and PID `0` plus a constant clock seed on unsupported OSes.
Add target-specific entropy, PID, and monotonic-clock support before claiming production
support for those targets.

**`dds-rtps` `CoherentSets_10/11/12/19/20/21` flakiness — mostly a zzdds subscriber bug,
fixed 2026-10-07.** A zzdds subscriber committed a writer's in-progress coherent set when
a HEARTBEAT said it had every sample written so far. Vendor writers that send each sample
as it is written send such HEARTBEATs mid-set, so sets were split across
`begin_access`/`end_access` cycles, mostly the first sets after matching (later ones were
protected once the writer's first end-of-set marker arrived). A 2026-08-28 campaign had
attributed these failures to the harness's per-cycle sample counts; its analysis checked
whole-run ordering and per-instance atomicity after start-up and missed the split first
sets. With another implementation publishing, 4 of 10 local runs failed before the fix and 0 of 20
after. The harness check also assumes all DataWriters match at once (see the roadmap,
which also lists the failure modes not yet explained). `CoherentSets_8` passes.
`OrderedAccess_8` was not re-examined; RTI added timing tolerance to
`ordered_access_w_instances` upstream in Aug 2026 (`95b6f62`).

**GROUP coherent sets to subscribers of two other implementations.** zzdds sends GROUP
sets as RTPS 2.5 §8.7.6 defines them to every reader: each sample carries
`PID_GROUP_COHERENT_SET`, and every writer ends the set with an End Coherent Set marker.
Subscribers of two other implementations deliver nothing from such sets.
- One receives and acknowledges every sample and delivers none. It ends its own group sets
  with vendor-specific parameters, not the §8.7.6 marker, and numbers them through
  `PID_ORIGINAL_WRITER_INFO`. Adding that parameter, or `PID_COHERENT_SET` (either the
  writer's set or SEQUENCENUMBER_UNKNOWN) on the marker, doesn't help; leaving
  `PID_GROUP_COHERENT_SET` off the samples is the only change seen to make it deliver.
- The other drops every End Coherent Set marker, as a DATA with no payload, unless it
  carries `PID_COHERENT_SET` naming the writer's part of the set (as §9.6.4.3 Table 9.23
  shows), so it never acknowledges the markers and never ends a group set. Sent that form,
  it delivered single-topic group sets but not three-topic ones, while another
  implementation took the same marker as a member of the open set (§9.6.4.2 Table 9.22);
  zzdds doesn't send it.

Until 2026-10-12 zzdds left `PID_GROUP_COHERENT_SET` out
for those two (by vendor id, which §8.7.6 does not allow), so they took each writer's part
as a set of its own: data arrived, but a group set could be split across two reads.

**TOPIC and INSTANCE coherent sets to one other implementation.** zzdds ends each
TOPIC- or INSTANCE-scope set with a DATA that has no payload (§9.6.4.2 Table 9.22). The
subscriber of one other implementation drops that marker, with or without
`PID_COHERENT_SET`=SEQUENCENUMBER_UNKNOWN. Its reliable reader therefore never records the
marker's sequence number, its ACKNACK base stops at the first marker for the rest of the
session, and zzdds resends every marker on each ACKNACK. Nothing from that sequence
number on is ever acknowledged. The subscriber ends a set only when the next set's first
sample arrives, and commits whatever it holds at that point. A repaired sample that
arrives after a later one in the same set is left out of its set, which happens
intermittently in the multi-topic CoherentSets tests. Leaving out the marker for that
reader isn't possible on its own, because the marker's sequence number belongs to the
writer and is shared by every reader.

**SPDP liveness probes.** After silence for three observed announcement intervals
(capped at five seconds, also the fallback before an interval is known), SPDP can
probe the peer through SEDP heartbeats. Each attempt has a one-second deadline.
A successful probe refreshes the lease. Three failed attempts or earlier lease
expiry remove the peer. See [SPDP](../src/discovery/spdp.zig) and the
[lease tests](../test/discovery/spdp_lease_test.zig).

### Experimental typesupport library management

The opt-in `-Dtypesupport-library=true` build uses the zidl dependency pinned in
[`build.zig.zon`](../build.zig.zon). It supports native Zig loading, export selection,
immutable participant registration, generation replacement and retirement.
Readers retain providers through physical teardown. Complete samples use checked
provider processing before protocol admission. The API uses the restricted
experimental zidl wire ABI. TypeLookup, general assignability and live schema
migration are outside this API.
See [typesupport libraries](typesupport-libraries.md) for ownership, build flags,
validation coverage and the exact supported scope. A runnable two-provider
example checks separate-process UDP delivery and independent Fast DDS reception
for keyed and keyless types using explicit XCDR1 QoS. Static provider registration
can be built without OS dynamic loading. The `resources-typesupport` CI job runs
native checks on Linux, macOS and Windows.
