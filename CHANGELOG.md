# Changelog

Notable changes to Zenzen DDS, newest first. For current capability and known limitations
see [`docs/implementation_status.md`](docs/implementation_status.md); for planned work see
[`docs/roadmap.md`](docs/roadmap.md); for stable design decisions see
[`docs/decisions.md`](docs/decisions.md).

Dated entries (no release tags past `v0.2.1-zig.0.16.0`; `build.zig.zon` is
`0.2.1-zig.0.16.0-dev`).

## 2026-12-30

- **Every TypeSupport registration is checked** (XTypes 1.3 §7.2.2.7, §7.2.4).
  The reader decodes each received sample, or a lifecycle sample's key, with
  the type's processor before admitting it, and the processor's key hash
  replaces any inline one. A sample it can't construct is discarded: its
  sequence number is acknowledged, so it is not repaired, nothing is
  delivered, and it counts in SAMPLE_LOST. Registrations are immutable and
  precede the type's topics: an identical repeat is accepted, and any other
  registration of the name, or one after a topic of it exists, is refused.
  - **Removed:** the C ABI's unchecked `zzdds_register_type_support`, `_ctx`,
    `_batch` and `_ctx_batch`, with `zzdds_compute_key_hash_fn` and
    `zzdds_compute_key_hash_ctx_fn`; use `zzdds_register_type_support_checked`
    and its variants. The Zig `TypeSupport` drops `compute_key_hash` and
    `compute_key_hash_key_only` and requires `process`.
  - Generated code registers checked in every binding. Rust's and Python's
    `register_checked` fold into `register`; Java's `<Type>TypeSupport` has
    `HAS_KEY` and `processSampleFromCdr` in place of `computeKeyHashFromCdr`
    and `computeKeyHashFromCdrKeyOnly`, as Zig's has `processSampleFromCdr`.
    A payload may end in up to three zero octets of padding; any other bytes
    after the sample reject it.
- **Writers pad an XCDR payload to a multiple of 4 octets** and count the
  padding in the low two bits of the encapsulation options (XTypes 1.3
  §7.6.3.1.2), for `write_raw` and loaned writes. A write loan's capacity is
  its size rounded up to a multiple of 4.
- zidl is pinned to v0.6.10, whose readers end the data before that padding
  and decode `@try_construct` members.

- UDP broker sessions now combine idle CONTROL and STATE heartbeats in
  one datagram when the message budget permits. Each stream still requests
  acknowledgments independently while it has outstanding frames.

- Broker clients and servers now set Final on periodic CONTROL and STATE
  heartbeats once the peer has completed the handshake and acknowledged
  all frames. This avoids idle ACKNACK traffic while retaining the 200 ms
  repair interval, lease renewal and freshness checks.

## 2026-12-29

- Combined discovery now groups periodic Final HEARTBEATs from SEDP, WLP
  and TypeLookup into one UDP datagram where possible for each remote
  participant and unicast address. Probes and repairs still go out separately.
- After discovery history replay between zzdds participants, a final ACKNACK
  covering the history now releases held live announcements. New endpoints
  can match without waiting for the next 200 ms heartbeat. User topics and
  readers from other vendors retain their existing replay behavior.

- SEDP publication and subscription writers now set Final on idle periodic
  HEARTBEATs after handshake and replay. A liveness probe triggered by SPDP
  silence still requests an ACKNACK from each matching reader.

- TypeLookup and participant liveliness writers now set Final on periodic
  HEARTBEATs to caught-up readers after the reliable handshake and history
  replay. This avoids idle ACKNACK traffic while keeping the 200 ms repair
  interval and the existing liveliness assertions.

## 2026-12-28

- Updated zidl to 0.6.9, which `dcps.idl`'s TypeObject IDL needs: C++ forwards every
  value through the C ABI (`get_matched_*_data` and `get_discovered_topic_data` would
  otherwise be stubs with `type_information`), a C++ union's special members are in its
  header, Zig types may hold a `long double` beside listeners, and C gives an empty
  struct a placeholder member (MSVC refuses empty ones).
- With XTypes, the built-in topic data have XTypes 1.3 Annex D's `type_information`
  (Publication, Subscription and Topic), in every binding and from
  `get_matched_*_data` and `get_discovered_topic_data`: the TypeInformation each
  endpoint announced, or a local Topic's type's. `dcps.idl` has Annex B's TypeObject
  IDL (`DDS::XTypes`), the type of the member. C++ installs and release bundles
  ship zidl's `zidl_external.hpp`, which `dcps.hpp` now includes.
- Updated zidl to 0.6.6. Generated Zig, C++ and Python types keep their
  TypeObject constants in an `_xtypes` namespace (`T._xtypes.type_information`,
  `T::_xtypes::type_information`, `T._xtypes.TYPE_INFORMATION`), so members may
  take those names; the generated type supports register them from there.
  Exceptions are generated as final structs in every language.

## 2026-12-27

- Platform SDK archives now include `bin/zzdds-broker` (`.exe` on Windows)
  and a loopback configuration at `share/zzdds/broker.example.toml`.

- Broker CI now exercises three separate Linux network stacks and checks
  recovery after a live broker loses and regains network access.

- Participants can bind and advertise TCP user data on IPv6 as well as IPv4,
  independently of the broker transport. Explicit wildcard addresses (`::` and
  `0.0.0.0`) now fail TCP listener setup because peers cannot use them.

## 2026-12-26

- Updated zidl to 0.6.5. Generated types may now contain themselves through `@external`
  members (XTypes 1.3 §7.2.2.4.9), held as pointers in Zig and C, `zidl::external` in
  C++ and `Box` in Rust. Bitmask bit values take `@position`.
- DCPSPublication and DCPSSubscription samples carry every policy their endpoint
  announces, where several were left at their defaults, and so do
  `get_matched_publication_data` and `get_matched_subscription_data`, which used to give
  only the key and names. A discovered topic's DCPSTopic sample and
  `get_discovered_topic_data` carry its first endpoint's policies, and a local topic's
  carry all of its own. With XTypes, each also has XTypes 1.3 Annex D's `representation`,
  and a subscription its `type_consistency`.
- Endpoints announce their LATENCY_BUDGET, their RELIABILITY `max_blocking_time` (it was
  always zero), a writer's DURABILITY_SERVICE and a reader's TIME_BASED_FILTER, each
  omitted at its default.

## 2026-12-24

- DataReaderQos has `type_consistency`, XTypes 1.3's TypeConsistencyEnforcementQosPolicy
  (§7.6.3.4), in every binding. Its defaults are 1.3's: ALLOW_TYPE_COERCION, with sequence
  and string bounds ignored. A reader announces it in `PID_TYPE_CONSISTENCY` and judges
  the writers it pairs with by it, where readers used to use the defaults. It can't change
  once the reader is enabled.

- Participants discovered only through the broker now exchange writer
  liveliness assertions and TypeLookup messages directly. Hybrid discovery
  keeps these services while either source sustains the participant record.

- A sample reassembled from DATA_FRAGs keeps fragment 1's inline QoS and source
  timestamp, in any arrival order. A fragmented dispose or unregister from another
  implementation, which used to arrive as an alive sample of its key, now disposes or
  unregisters its instance. The sample's PID_LIFESPAN and fragment 1's key hash also
  apply now, and a repair of fragment 1 changes none of them. A sample whose fragments
  carry no PID_KEY_HASH is hashed from its payload, as a DATA is, where it used to get a
  zero hash. Each fragment from a matched writer counts toward its liveliness, as a DATA
  does.

- Build the [standalone discovery broker](docs/discovery-broker.md) with
  `zig build broker`. It serves one domain and tag over a configured UDP or TCP
  listener on IPv4 or IPv6.

- Data-representation matching follows XTypes 1.3 §7.6.3.1.1.
  - A DataWriter offers the first entry of its `DATA_REPRESENTATION`, else of its
    Topic's, else XCDR1, and announces that alone. A default writer offers XCDR1, where
    it used to announce XCDR2 while its wrappers wrote XCDR1. A writer whose offer
    zzdds can't encode, such as XML, isn't created.
  - A DataReader announces every representation it accepts: its list, or XCDR2 and
    XCDR1 by default. A writer matches a reader whose list contains its offer, where
    both first entries had to be equal.
  - `TopicQos` has `data_representation`. It can't change once the Topic is enabled,
    and `copy_from_topic_qos` copies it.
  - A remote reader's type check uses the encoding version of the local writer it's
    paired with, not its own first entry.
- `DataWriter::get_data_representation()` (zzdds extension) returns the representation
  a writer offers and writes, or -1 for a nil or deleted writer.
- The C, C++, Java, Python and Rust typed DataWriter wrappers write what their writer
  offers, and no longer take an XCDR version. A writer that should write XCDR2 says so
  in its `DATA_REPRESENTATION`.
  - C: `FooDataWriter_init(self, writer)`.
  - C++: `FooDataWriter(writer)`, with `xcdr_version()`.
  - Java: `new FooDataWriter(writer)`, with `xcdrVersion()`.
  - Python: `FooDataWriter(writer)`, with the `xcdr_version` property.
  - Rust: `TypedDataWriter::new(writer)`; `with_xcdr_version` is removed.

## 2026-12-23

- Updated zidl to 0.6.4. Generated mutable structs and unions now encode in XCDR1, as
  PL_CDR parameter lists (XTypes 1.3 §7.4.1.2), in every language.
- Mutable topic structs now get TypeSupport, DataWriter and DataReader wrappers in every
  language; before, the generator skipped them. XCDR1 writers send them as PL_CDR and
  XCDR2 writers as PL_CDR2 (XTypes 1.3 §7.4.1.2, §7.4.3.5.3).
  - The Zig wrappers wrote the plain XCDR1 header (0x0001) for mutable types.
  - A keyless mutable type's key-only form is now an empty mutable frame: PID_LIST_END
    in XCDR1, a zero DHEADER in XCDR2. Java's XCDR2 key projection left the DHEADER out.
  - The C, C++ and Java wrappers decode a whole mutable sample where they used the
    selected-field helpers, which zidl doesn't generate for mutable types.

## 2026-12-22

- Writers and readers now match on their types (XTypes 1.3 §7.6.3.4.2), not their type
  names, when both have type information.
  - Equal minimal type identifiers match at once.
  - Otherwise the remote type is fetched with TypeLookup. The pair matches if the reader's
    type is assignable from the writer's, so differently named types can match. A pair in
    XCDR1 is compared as such: appendable types inside it aren't delimited there.
  - While the remote type is fetched, the pair waits, unmatched, and a remote writer's
    data is held for it. Incompatible QoS is still reported. A type that can't be fetched
    leaves the pair waiting, with no fallback to type names. Requests are resent while
    the participant remains, and a participant that never answers can't hold up the
    fetching of others' types.
  - Without type information on both sides, type names decide, as before.
  - Readers announce `PID_TYPE_CONSISTENCY` at the 1.3 defaults (ALLOW_TYPE_COERCION,
    sequence and string bounds ignored), and remote readers' policies are honored,
    including `force_type_validation` with DISALLOW_TYPE_COERCION.
  - A remote reader that announces no policy is taken at those defaults when it announces
    TypeInformation, and as DISALLOW_TYPE_COERCION otherwise. XTypes 1.3 §7.6.3.4.1 says
    DISALLOW_TYPE_COERCION in both cases; `docs/design/type-consistency.md` explains the
    deviation.
  - INCONSISTENT_TOPIC now counts each discovered endpoint whose type is inconsistent with
    the Topic's under these rules, instead of each one with another type name.
  - In-process discovery fetches no types: its pairs with differing identifiers wait.
- The TypeLookup service can be left out of a build with `-Dtype-lookup=false` (it
  defaults to the `-Dxtypes` setting), or turned off for a participant with `[xtypes]
  type_lookup_enabled = false`. Turning it on in a library without it fails participant
  creation. Without the service, a participant doesn't advertise one, and its pairs whose
  type identifiers differ match on type names.

## 2026-12-21

- UDP sends of up to 64 KiB now work with the default settings on macOS and the BSDs.
  These platforms refuse a datagram larger than the socket's send buffer, which defaults
  to 9216 bytes there. Previously, any sample or fragment above about 9 KB failed to
  send on every attempt. A send buffer left at the OS default is now grown to 64 KiB if
  smaller. The UDP transport reports the largest datagram it can send, and writers
  shrink fragments to fit it. So an explicitly smaller `udp.send_buffer_size` on those
  platforms still works.
- Builtin endpoints (SEDP, WLP and TypeLookup) now fragment at `rtps.fragment_size`, as
  user writers do, instead of a fixed 16 KiB. SEDP readers now reassemble fragmented
  announcements, from zzdds or from peers that fragment them. Before this, an
  announcement sent in fragments was dropped, and its endpoint never discovered. A
  dispose or unregister is now sent whole while the path's largest message holds it,
  whatever the fragment size: its status and origin version don't survive reassembly.

- A TypeLookup client (XTypes 1.3 §7.6.3.3). Participants add its request writer and
  reply reader to their builtin endpoints. A remote writer or reader whose minimal
  type identifier differs from the local type of its name has its type's TypeObjects
  fetched from its participant with getTypes. Each TypeObject must match its
  identifier's hash. A server may answer with complete TypeObjects instead, as
  XTypes 1.3 §7.6.3.3.4.2 allows; the minimal ones are then derived from them,
  fetching the complete TypeObjects they name. Fetched TypeObjects are cached while a
  participant that sent them remains. The client then compares the remote type with
  the local one under the 1.3 assignability rules and logs the result. Matching was
  still by type name; it is by type from 2026-12-22.

- The installed Rust crate now uses the SDK version without the Zig toolchain
  suffix. Cargo consumers can require the matching release by version and path.

- Generated Java type supports now use one JNI payload copy and one selective
  CDR read per batch of filter fields for eligible topics. Rejected Java
  registrations also release their native context exactly once.

- Generated Python type supports now use one payload copy and one selective
  CDR read per batch of filter fields for eligible topics. This applies to
  ContentFilteredTopic and QueryCondition with either registration mode.
- Python readers now return a QueryCondition from `create_querycondition`,
  so applications can access its query methods and delete it individually.

- Updated zidl to 0.6.2 for Zig 0.17.1. The Zig generator now preserves
  unnamed bitset fields and checks wide string defaults in UTF-16 code units.
  The Java generator reports name collisions with generated fields.

## 2026-12-20

- Generated Rust type supports now decode multiple or repeated filter fields
  in one CDR pass for types with a field mask. Both checked and ordinary
  registrations support this for ContentFilteredTopic and QueryCondition.

- Generated type supports register their type's XTypes metadata. zidl 0.6.1's plugin
  requests mark the structs it generates TypeInformation and TypeObjects for. For those,
  every generated type support registration (C `<T>TypeSupport_register`, C++
  `register_type`, Java, Python, Rust and Zig `register`, and the Python and Rust
  `register_checked` variants) also registers the metadata with the participant once the
  type support registers. A failure there is ignored and leaves the
  return value unchanged. Writers and readers of these types now announce
  `PID_TYPE_INFORMATION`, and the TypeLookup server serves them, without a separate
  `register_type_metadata` call.
- The Java runtime passes strings to and from the C API as standard UTF-8. zidl's
  generated JNI bridges (entity names, filter expressions and parameters, among others)
  have done so since the zidl v0.6.0 pin (2026-12-19, v0.4.0), but the runtime kept JNI's
  modified UTF-8, which differs for characters above `U+FFFF` (emoji, for example). In
  v0.4.0 and v0.4.1, a type name with such a character registered through
  `ZzddsRuntime.registerTypeSupport` didn't match the same name given to `create_topic`.
  This covers the type name in `registerTypeSupport` and `registerTypeMetadata`, the
  `configureFromFile` path, and the field names a content filter looks up. A type name
  that runs out of memory converting now fails registration instead of reaching zzdds as
  a null name.
- Update zidl to 0.6.1 and use selective decoding in generated Python and
  Rust content filters and reader and writer key lookups. Regenerate the
  topic wrappers with the bundled compiler and plugin to use this feature.
  Existing Rust `TopicType` implementations retain full decoding by default.
- Generated Zig type supports can read multiple fields in one pass for
  content filters and query conditions. Regenerate Zig wrappers to opt in.
  Existing single-field callbacks continue to work.
- C and C++ wrappers also support single-pass filter reads. Regenerate the
  wrappers and link with the updated library to enable them. The C ABI adds
  batch variants of all four type support registration functions.

## 2026-12-18

- XTypes type metadata and a TypeLookup server:
  - `zzdds_register_type_metadata` (`include/zzdds_c.h`) copies a type's TypeInformation
    and TypeObjects, as zidl generates them, into a participant. It is also available as
    `zzdds.registerTypeMetadata` (Zig), `ZzddsRuntime.registerTypeMetadata` (Java) and
    `register_type_metadata` (Python, Rust). Registering a name again with the same bytes
    succeeds; different bytes return `PRECONDITION_NOT_MET`. zidl's generated wrappers don't
    call it yet (they do since 2026-12-20).
  - Writer and reader announcements carry the registered `PID_TYPE_INFORMATION`. Readers
    did not announce it before.
  - A TypeLookup server (XTypes 1.3 §7.6.3.3.4) answers getTypes and getTypeDependencies
    from registered metadata. It advertises the request reader and reply writer, and ignores
    requests addressed to other participants.
  - Matching is still by type name. On first discovering a remote endpoint whose minimal type
    identifier differs from the local one, the participant logs it at info level.
  - Removed `DomainParticipantImpl.registerTypeInfo`, which had no callers;
    `registerTypeMetadata` replaces it.
  - SEDP's publication and subscription writers now answer NACK_FRAG, which they
    ignored before, as the TypeLookup reply writer does.
  - A reliable reader matched to a writer that drops acknowledged changes no
    longer holds back the changes written before it matched.

## 2026-12-17

- Pin `zidl` `v0.5.5-zig.0.17.1` and expand content filtering (`ContentFilteredTopic` /
  `QueryCondition`) to support the full scalar and string filter contract:
  - **Breaking ABI change** for `zzdds_filter_value` (`include/zzdds_c.h`) and `FilterValue`:
    reordered `kind` discriminants to `0 = string` (UTF-8), `1 = i64`, `2 = u64`,
    `3 = f32`, `4 = f64`, `5 = f128`, and added `uint64_t u` and `uint8_t f128_bytes[16]`
    fields. Requires `zidl` `v0.5.5-zig.0.17.1` or newer.
  - Exact 64-bit signed/unsigned integer comparisons (including values above `2^53`,
    unsigned literals above `INT64_MAX`, and mixed signed/unsigned comparisons without
    `f64` coercion or sign wrap), lossless IEEE 754 `binary128` (`f128`) comparisons,
    precision-preserving inline float literals, and UTF-8 codepoint-aware `LIKE` (`%`/`_`)
    matching (supporting `wstring` fields transcoded to UTF-8).
  - **Behavior change**: Comparing two string values (including a string field against a
    string literal or `%n` parameter) now always compares as text rather than coercing
    numeric-looking strings (e.g., `"10" > '9'` and `"007" = '7'` are now false).
  - Updated the Java (JNI), Python (abi3), and Rust runtimes for `u64` (`BigInteger` /
    Python `int` / `Uint`), `f32` (Java `Float` and Rust `Float32`; Python `float` fields
    continue to be compared at `f64` precision), `Float128`, and standard UTF-8 string
    conversion. Note: Java-authored filter expressions and parameters containing
    supplementary Unicode characters above `U+FFFF` (e.g. emoji) currently still reach
    native code as JNI Modified UTF-8 until `zidl`'s Java JNI string marshaling is
    updated to standard UTF-8 (done with the zidl v0.6.0 pin, 2026-12-19).

## 2026-12-11

- Broker topic/partition candidates: `discovery.broker.view =
  BROKER_VIEW_TOPIC_PARTITION_CANDIDATES` is now supported. The broker narrows the
  participant's topic-candidate view to endpoints whose partitions match one of the
  participant's own opposite endpoints on the topic, by the DDS partition rules
  (default partition, `*` and `?` wildcards on either side). Changing a Publisher's or
  Subscriber's partitions, or another participant's, brings matching records or
  withdraws those no longer matching. The client advertises the topic/partition feature
  as well, and a broker not serving the view refuses it, with no fallback.
- Broker candidate views also re-read an endpoint whose record changes, rather than
  keeping its first topic.

## 2026-12-10

- Broker topic candidates: `discovery.broker.view = BROKER_VIEW_TOPIC_CANDIDATES` is now
  supported. The participant's broker client advertises and requires the topic-candidate
  feature, and the broker sends it only other origins' endpoints whose topic the
  participant has an endpoint on in the opposite direction, plus their participants. As
  the participant creates or deletes endpoints, matching records arrive or are
  withdrawn. Endpoint records without a readable topic name are kept as candidates. A
  broker that does not serve the view refuses the participant; there is no fallback to
  the whole view. `BROKER_VIEW_TOPIC_PARTITION_CANDIDATES` is still refused.
- Broker-only discovery: a participant configured with `DISCOVERY_BROKER` (or peer
  discovery off with the broker enabled) is now created. SPDP announces to no one and
  ignores what peers announce, so remote participants come only from the broker's
  view, at most `discovery.max_remote_participants` of them; the participant's own
  writers and readers still match through its own SEDP, whether the broker was never
  reachable or is out. Not yet: WLP with participants known only through the broker.
- Broker reconnect: a participant whose broker session is lost (its path closes, or
  the broker stops challenging its lease) no longer reports FAILED. It reports BACKOFF
  with TRANSPORT_FAILURE or TIMEOUT, retries admission afresh with backoff, and once
  re-admitted uploads a fresh inventory and installs the broker's view anew, becoming
  READY again with a new marker. Meanwhile remote participants known through the
  broker stay in discovery only while their freshness grants last, and a readiness wait
  follows the recovery to its deadline.
- Broker freshness: a participant's broker client asks for a freshness marker once
  the broker's view installs, when a participant joins it, and again halfway to the
  soonest deadline the last marker granted. The broker answers with how long each
  participant in the view stays valid: what remains of its registration's lease, as a
  common horizon plus exceptions. A remote participant known only through the broker
  now reaches discovery only while its grant holds, and leaves it when the grant
  lapses (for example, when its broker registration stops renewing), coming back with
  a later grant. READY now also needs a marker applied to the installed view.

## 2026-12-09

- Broker origin lease: the broker challenges each confirmed registration at confirmation
  and then every third of its lease, the client answers, and a registration is withdrawn
  with its records a lease after its last challenge proved in time was sent (or, unproved,
  a lease after confirmation). A client that hears no challenge for a lease (its first
  counted from ACCEPT plus the broker's establishment timeout) reports its session FAILED
  with TIMEOUT and closes its channel (over TCP, its connection). The lease never exceeds
  the participant lease the client's SPDP advertises at admission, and the client refuses
  an ACCEPT whose lease does; a participant whose SPDP lease is below the broker's
  shortest is now refused as UNSUPPORTED (before, it was admitted at the shortest).
- `BROKER_REQUIRE_READY`: creating a participant whose broker uses it waits, up to the
  broker's `startup_timeout_ms` (default 10 s), for the participant to be READY, by the
  readiness wait's own rule, before returning it. If it isn't READY by then, or the broker
  refuses it sooner, creation deletes it and returns nil, logging the phase and failure.
  Retries during the wait don't extend the deadline. A factory that creates participants
  disabled (`autoenable_created_entities = false`) can't use it, since nothing could
  enable the participant during the wait: creation refuses at once. Staged startup uses
  `BROKER_ALLOW_DEGRADED`, `enable()`, then `wait_discovery_ready`.

## 2026-12-08

- TCP throughput from 24 KiB samples up: a writer's request for acknowledgment (a
  HEARTBEAT) to a reader whose socket was full was lost, and the writer took the reader
  as asked until the next 200 ms tick, so a flood's writes waited on a full history.
  A request to a reader that is held, or whose send would block, now waits for output
  and is sent once the reader has the rest; a HEARTBEAT answering a first ACKNACK counts
  only once sent. A flood of 64 KiB samples goes from 22 to 278 MiB/s, and of 256 KiB
  from 90 to 347 MiB/s.
- zidl v0.5.4: generated Zig config structs no longer carry `_toml_applied`. A config string
  is owned unless it is empty or still its `@default`, the rule every generated struct
  follows, so `deinit` is safe on an untouched or partly applied config. Zig code that sets a
  config string must give it one `deinit` may free with the same allocator.

## 2026-12-07

- zidl v0.5.3: a generated Zig struct carries `_toml_applied` only when it owns a string,
  so string-free structs such as `DiscoveryStatus`, `DriveResult`, `RtpsConfig`,
  `QosDefaults` and `RuntimeConfig` match the C header and cross the C ABI without a
  converted copy. The discovery status listener and `ExecutionRuntime.service` pass them
  directly. Structs with an `@optional` member keep their C-ABI mirror.
- Broker discovery status listener: `zzdds::DomainParticipant` gains
  `set_discovery_listener` and `get_discovery_listener`, and the `@callback` interface
  `DiscoveryStatusListener` with `on_discovery_status(participant, status)`, in every
  binding. Once installed, whatever the participant's enablement or broker, it is told
  the current status, then each change, as a turn of the participant's runtime, never
  on the stack that changed it; changes made before its turn runs coalesce into one
  call. Replacing or removing it from application code returns once no call of the old
  one runs; from a callback it does not wait. Needs zidl v0.5.2, whose Zig callbacks
  take mirrored struct params without `--zig-generate-c-api`.

## 2026-12-06

- Reliability over shared memory and TCP
  (`docs/design/reliability-over-reliable-transports.md`): a transport says whether it
  reports its losses to a locator (`Transport.reportsLoss`: shared memory and TCP do,
  UDP doesn't). A reliable writer sends a reader reached only through such transports
  no HEARTBEAT after each sample, unless the sample doesn't follow the last one that
  reader was sent, and the periodic HEARTBEAT only while the reader owes an
  acknowledgment, which also repairs any loss on that path within one period. It asks
  such a reader for an acknowledgment at once when `wait_for_acknowledgments` begins, a
  write blocks on RESOURCE_LIMITS, a shared-memory loan fails for want of space, or the
  reader's unacknowledged changes reach half of RESOURCE_LIMITS, at most once until the
  reader answers. Readers are unchanged.
- Fragments per path: a transport gives the largest message it takes to a locator
  (`Transport.maxMessage`: 1 MiB over TCP, 64 KiB over shared memory, none of its own
  over UDP), and a reliable writer sizes each reader's samples by its path. A sample of
  up to that limit less 1 KiB goes as one DATA. Over TCP, whose full connection blocks a
  send rather than drop it (`Transport.blocksWhenFull`), a larger one goes as
  DATA_FRAGs of 64,512 bytes, every one sent at once, with no HEARTBEAT_FRAG. Over shared
  memory and UDP, a larger one goes as before: fragment 1 and a HEARTBEAT_FRAG, then
  NACK_FRAG, at `rtps.fragment_size`. A DATA over 64 KiB has length 0, extending to the
  end of its message. A send reported dropped (a full lane) stops that sample's
  fragments and brings a HEARTBEAT with the next sample, for a prompt NACK. A reader drops
  a fragment laid out otherwise than its sample's first.
- A reliable writer also asks a shared-memory or TCP reader for an acknowledgment once it
  has sent it 512 KiB of payload since the last acknowledgment or request, whatever its
  RESOURCE_LIMITS, so that a writer without limits doesn't hold every sample until the
  periodic HEARTBEAT. When the answer leaves `wait_for_acknowledgments` short, it asks
  again at once rather than at the next tick.
- The parser reads an empty PAD or INFO_TS (submessage length 0) as empty, not as the
  rest of the message: RTPS 2.5 §9.4.5.1.3 excepts these two from length 0's "extends to
  the end of the message". A peer's INFO_TS invalidating the timestamp no longer swallows
  the DATA after it.
- A DATA_FRAG shorter than the fragments it claims no longer marks the missing ones
  received: the reader could otherwise deliver a sample with uninitialized bytes in their
  place.
- `transport.tcp.no_delay`, on by default, sets TCP_NODELAY on every connection: each
  RTPS message is whole when sent, so Nagle's algorithm could only delay it.
- A HEARTBEAT to a reader whose sends are held, waiting for its connection to drain,
  announces only what it was sent, and a NACK of the rest is left to the resume. A
  HEARTBEAT that overtook the held data drew a NACK of it, and over TCP the writer then
  sent a sample's fragments twice.
- Perf: `perf/transport-bench` measures latency, throughput and messages per sample of
  one reliable writer and reader in two processes, over UDP, TCP or shared memory, and
  `perf/run_transport_bench.py` tabulates them across sample sizes (`perf/README.md`).
  A participant counts the user-data messages it receives
  (`DomainParticipantImpl.ingress_messages`), for messages per sample.
- Broker readiness: `zzdds::DomainParticipant` gains `wait_discovery_ready(max_wait)`
  and `get_discovery_status(status)` (`docs/design/broker/api.md`), in every binding.
  The status is one snapshot: phase (DISABLED, WAITING_FOR_ENABLE, CONNECTING,
  INTRODUCING, REGISTERING, SYNCHRONIZING, READY, BACKOFF, FAILED), the current failure,
  the session's broker epoch, session ID and owner generation, the view's generation and
  completeness, and the local records with broker work outstanding or refused; a
  revision advances with each change. READY means admitted, the participant's inventory
  committed at the broker, and the broker's view installed whole and followed. The wait
  returns OK once READY, TIMEOUT at its deadline, ERROR (OUT_OF_RESOURCES for a local
  capacity failure) once FAILED, ALREADY_DELETED if the participant is deleted first,
  NOT_ENABLED before enable and UNSUPPORTED without the broker; on a manual runtime it
  runs the runtime meanwhile. Not yet: the freshness marker in READY, the status
  listener and `BROKER_REQUIRE_READY`. A session whose path closes is FAILED until
  reconnect is implemented.
- Broker inventory and view: an admitted participant uploads its SPDP sample and
  endpoint announcements to the broker, then each change, and installs the broker's view
  of other participants. Discovery keeps each record's evidence by source, broker or
  direct SPDP/SEDP, installs the newest by origin version, and matches participants it
  learns only from the broker.

## 2026-12-04

- Locator kinds: zzdds's shared-memory and TCP kinds become 0x011B0001 (shared memory),
  0x011B0002 (TCP/IPv4) and 0x011B0003 (TCP/IPv6), with zzdds's vendor ID in the upper
  half, in the range RTPS 2.5 reserves for vendors (§9.3.2.4). They were 0x01000000,
  Connext's shared-memory kind, and 0x10 and 0x11, the first of them Fast DDS's: every
  vendor picks its kinds from that range. SPDP and SEDP now read a locator of one of these
  kinds as zzdds's transport only from a zzdds participant; from any other vendor it stays
  that vendor's own. Participants of earlier releases no longer reach zzdds over shared
  memory or TCP.
- Shared-memory payloads by reference (`docs/design/shmem-payload-segments.md`): with
  `transport.shmem.enabled`, each participant creates a payload segment, and a writer's
  loans and copies of payloads of `transport.shmem.inline_below` (4 KiB) and more come
  from it. A DATA to a same-host reader reached through its inbox carries a reference
  (`PID_ZZDDS_PAYLOAD_REF`, 0xC003) instead of the payload, decided per reader on every
  send path, so the same chunk can go by reference to one reader and inline or in
  DATA_FRAGs to another. The reader resolves each reference into a held payload before
  dispatching the message, and its history keeps the hold, not a copy. A reference is
  sent only while the reader holds an entry in the writer's segment, claimed when one of
  its readers matches the writer, and within `transport.shmem.reader_quota_bytes`;
  otherwise the payload goes inline. A reference whose message is dropped (a full lane,
  a message too large for ingress, one discarded at close) is given back. A reader that
  dies has its accounting reset when its connection hangs up or a sweep finds it dead; a
  reader that keeps a dead writer's samples keeps its segment mapped. With no chunk free
  under `transport.shmem.segment_max_bytes`, a large write fails with
  `OUT_OF_RESOURCES`, as `shmem-zero-copy.md` decided. New settings: `payloads`,
  `inline_below`, `segment_extent_bytes`, `segment_max_bytes`, `reader_quota_bytes` and
  `readers`, under `transport.shmem`. The unused shared-memory locator PIDs 0x8001 and 0x8002 are gone.
- `SendOutcome.dropped`: a transport reports a message lost at its receiver (a
  shared-memory lane full, or its reader gone); senders treat it as sent, except a
  reference, which is taken back.
- Integration tests: `shmem-payloads`, in every binding, sends 256 KiB frames between
  processes by reference, reliable and best-effort, and kills a reader holding frames
  and a writer whose reader holds them. The interop suite's shared-memory lane sends
  every payload by reference.

## 2026-12-03

- Reliable writers pace repairs: a NACK of SNs just repaired to the same reader is not
  answered again for one heartbeat period (200 ms), nor with a HEARTBEAT, unless the
  reader has acknowledged more since (RTPS nackSuppressionDuration). A sample lost on
  every send is now repaired about once per period instead of once per round trip,
  which had flooded the link. Not applied while a reader's history replay holds live
  data back.
- Origin versions: each zzdds participant has one incarnation and a revision counter
  (`src/discovery/origin.zig`). Every SPDP sample it builds, and every endpoint change it
  prepares, takes the next revision, carried in vendor PID 0x8003. The broker client
  registers with the same incarnation. A received version is passed up with the discovered
  participant, writer or reader, and is read only from zzdds participants. A zzdds
  announcement with a zero, short or repeated version is dropped. An endpoint's disposal
  carries a later revision, prepared with its announcement, in the DATA's inline QoS;
  a zzdds disposal with a malformed one is not applied.
- Broker established streams: past ACCEPT, the broker client and the broker each install
  the session's reliable CONTROL and STATE streams (`src/broker/established.zig`), the
  RTPS reliable writer and reader on the admission's channel, with the endpoint GUIDs
  REGISTER and ACCEPT exchanged. The client confirms ACCEPT with a VIEW_REQUEST on
  CONTROL; the broker confirms the registration when it arrives, and only then starts
  its own output. An unconfirmed registration retires with its streams at its
  establishment deadline. Over UDP, established messages are fragmented to fit
  `udp_payload_limit_bytes`. Nothing acts on established frames past confirmation yet.

## 2026-12-02

- Broker client over TCP and IPv6: the participant's broker address may be `udp://` or
  `tcp://`, IPv4 or IPv6. A UDP request leaves from the metatraffic port, on the
  address's family (each listened UDP port now also binds an unannounced `::1`, as it
  does `127.0.0.1`); a TCP client connects on a transport of its own, with
  `transport.tcp`'s socket options, and its SPDP sample must fit
  `tcp_sample_limit_bytes`. Still one address, `BROKER_VIEW_ALL` and
  `BROKER_ALLOW_DEGRADED`.
- Broker client in the participant: with `discovery.broker.enabled` beside SPDP, a
  participant announces itself as a broker discovery client in SPDP and runs bootstrap
  from its metatraffic unicast port to the broker's ACCEPT
  (`src/broker/participant_client.zig`). Nothing runs past ACCEPT yet. It needs one IPv4
  `udp://` address, `BROKER_VIEW_ALL` and `BROKER_ALLOW_DEGRADED`. Other broker settings
  still fail creation with a logged reason. `Discovery` gains an optional
  `copy_local_sample`, which the SPDP/SEDP plugin implements.
- Shared memory between participants on one host: with `transport.shmem.enabled`, a
  participant creates a shared-memory inbox beside its UDP or TCP transport, announces
  its locator first, and sends user data through the inboxes of same-host peers that
  announce one (`docs/design/shmem-inbox-transport.md`). Discovery stays on UDP. Opt-in;
  `lanes`, `lane_bytes`, `directory` and `sweep_interval_ms` configure it, and a
  participant that can't create its inbox runs without it. `DirectDiscovery` now filters
  what it tells a participant of another's locators through the told participant's own
  `data_reachable`, as SEDP does, and tells a participant without one no shared-memory
  locators.
- Broker discovery configuration: `zzdds.idl` `DiscoveryConfig` gains
  `peer_discovery_enabled` and `multicast_enabled` overrides of the `kind` preset, and
  `broker` (`BrokerDiscoveryConfig`: `enabled`, `addresses` as `udp://` or `tcp://`
  `ADDRESS:PORT`, `view`, `startup` and the optional `bootstrap` limits and timing). The
  config is resolved and checked when it is converted and again at participant creation
  (docs/design/broker/api.md). **Behavior change:** a participant whose resolved
  discovery is anything but SPDP with peer discovery and multicast is no longer created.
  That includes the `DISCOVERY_STATIC` and `DISCOVERY_BROKER` presets, which until now
  silently ran SPDP. `discovery.initial_peers`, previously ignored, now seeds SPDP
  together with `transport.udp.initial_peers`. Needs zidl v0.3.49, whose C-ABI mirror
  gives an optional boolean the default `false`.

- Broker bootstrap drivers: `src/broker/bootstrap_driver.zig` runs client and broker
  admission on a transport and a runtime. `ClientDriver` sends its directed request from
  a listening channel (`openChannel`) and accepts replies only from the broker on that
  path; `ServerDriver` replies on the channel each request arrived on. Each runs its
  received messages, channel closures and timer in one runtime context. Each attempt
  after the first opens its own channel, and a closed channel ends the attempt; the
  broker drops what was bound to a closed connection. Buffers are sized from the
  samples at create. A client reaches ACCEPT against a server over UDP and TCP
  loopback. Nothing creates them yet. `QueuedReceive` queues channel closures for a
  target that handles them.

## 2026-12-01

- SPDP announces broker service capabilities: `ParticipantAnnouncement.service_parameters`
  adds zzdds vendor parameters (the 0x8004 capabilities) to the participant's canonical
  SPDP sample, and `SpdpEndpoints.copyLocalSample` copies the exact announced bytes for
  binding to a broker introduction. Nothing sets them yet.

- Ordinary SPDP ignores broker service introductions: zzdds directed SPDP carrying the
  broker service request or offer is no longer installed as a discovered participant,
  whether it arrives on the SPDP port or is relayed from the metatraffic unicast port
  (`bootstrap_rtps.isServiceIntroduction`).

- Transport `openChannel`/`closeChannel`: a channel for sending before anything has
  arrived, so replies return where the transport receives. UDP picks the listening
  socket on the given port that routes to the peer; TCP dials a dedicated connection that
  ordinary sends never use, closed with `closeChannel`.

- RTPS parser: a submessage's length is read in that submessage's byte order, so
  big-endian submessages with an explicit length are no longer dropped. An inline-QoS
  parameter whose padding would run past the end of its submessage is now a parse error
  instead of a panic (or, in ReleaseFast, a read past the buffer).

## 2026-11-30

- Broker bootstrap messages: `src/broker/bootstrap_rtps.zig` builds and recognises the
  RTPS messages for broker bootstrap: directed SPDP carrying the service request or offer
  in inline QoS, and Frames on the predefined introduction endpoints. The RTPS message
  builder takes extra encoded inline-QoS parameters, and the parser keeps the received
  inline-QoS list's exact bytes. Nothing sends or receives these messages yet.

- Broker server admission: `src/broker/server_admission.zig` is the broker's side of
  admission for one scope, as a state machine its owner drives with the time and
  received messages. It challenges UDP requests with a random cookie within the bytes
  they brought in, offers an introduction once the path is validated (directly on TCP),
  and answers REGISTER with ACCEPT or ADMISSION_REJECT, replaying the retained outcome to
  identical retries. One registration per participant GUID; unconfirmed ones retire at
  the establishment deadline. Nothing drives it yet.

- Broker client admission: `src/broker/client_admission.zig` takes a client from its
  directed SPDP request through UDP path validation, the broker's offer and REGISTER to a
  validated ACCEPT, as a state machine its owner drives with the time and received
  messages. It resends the current message until the attempt's deadline, backs off and
  retries with fresh identities, and stops or backs off on ADMISSION_REJECT by reason.
  `wire.writeFrame` serializes a body type into a Frame. Nothing drives it yet.

- Broker service introduction: `src/broker/introduction.zig` reads and writes the
  provisional vendor SPDP parameters that announce the broker service (0x8004) and carry a
  client's directed request (0x8005) and the broker's offer (0x8006), in either byte order,
  and checks their values. It computes the client-sample, server-sample, service-path,
  registration and rejected-request hashes, and selects the protocol version and features.
  Nothing sends these parameters yet.

## 2026-11-29

- Broker wire, the start of the broker's first slice. The provisional draft-3 schema moves
  to `idl/broker_wire.idl` and is generated with borrowed `View` types.
  `src/broker/wire.zig` checks a received Frame's length, encapsulation, magic, version,
  operation, encoding and padding without decoding its body. It decodes bodies in place
  rather than into storage sized for the schema's 1 MiB ceilings, and writes Frames.
  Bootstrap bodies decode strictly, and every body must be consumed exactly. Nothing uses
  it yet.

- `publish_loan_raw` takes a `source_timestamp`, as `write_raw` does (`TIME_INVALID` is now);
  the Zig facade gains `publishLoanRawWithTimestamp`. With zidl v0.3.48, every
  generated write in C, C++, Zig and Java (timestamped or not, builders included)
  serializes into a write loan, which the writer's history adopts: no copy after
  serializing. Only `write_raw`'s caller-owned bytes are still copied.

- RTPS domain tags (DDSI-RTPS 2.5 `PID_DOMAIN_TAG`, 0x4014), the first broker
  prerequisite. `DomainConfig.tag` (TOML `[domain] tag`, empty by default, at most 256
  bytes) is announced in SPDP when nonempty, and participants associate only with peers
  whose domain ID and tag both match (§8.5.5.1): a foreign domain or tag neither installs
  nor refreshes a participant, over RTPS discovery and direct discovery alike. The tag is
  compared exactly; untagged and tagged participants do not match. SPDP also drops an
  announcement that repeats its domain ID or tag, or carries a must-understand parameter
  zzdds does not know (Table 9.6). Needs zidl v0.3.48, whose PL_CDR decoder matches 0x4014
  as itself rather than as 0x0014 (zidl #114).

## 2026-11-28

- `Topic.set_qos` refuses a change to an immutable policy (DURABILITY, DURABILITY_SERVICE,
  LIVELINESS, RELIABILITY, DESTINATION_ORDER, HISTORY, RESOURCE_LIMITS, OWNERSHIP) once the
  Topic is enabled, returning `IMMUTABLE_POLICY` and keeping its QoS (DDS 1.4 §2.2.2.1.1.1).
  Before `enable` they still change.

- A published write loan is the sample's payload in the writer's history: the history
  adopts the buffer instead of copying it (phase 3 of `docs/design/shmem-zero-copy.md`).
  Write loans come from the history (`ProtocolWriter.loanPayload`). Generated C and C++
  writes, and every loaned builder, already serialize into a loan, so they now make no copy
  after serializing. `write_raw` still copies the caller's bytes.

- zidl v0.3.47: loaned builders (`docs/design/loaned-builders.md`). With
  `--generate-views`, zidl generates a builder per struct, the write twin of its view: a
  typed write whose primitive sequences are filled in place in a write loan
  (`loan_builder`, then `publish_builder` or `cancel_builder`) instead of copied in by the
  serializer. The C, C++ and Zig view smoke tests write through builders, cancelled and
  published, and read the published sample back with `take_view`.

## 2026-11-27

- zidl v0.3.46. Generated code and zzdds's own encoders count a sample, then write it
  into one exact buffer, with no growable output: built-in topic samples, SEDP's PL_CDR
  and the C/C++ write paths. A sample that changes between the two passes is an error,
  not a torn write. Generated C/C++ key hashes stream into MD5 without allocating, and
  the C/C++ key projection writes straight into zzdds's buffer. C ABI writes are about
  twice as fast. The Zig raw-loan example serializes straight into the loaned buffer.

## 2026-11-26

- Write loans (`loan_raw`) are 8-byte aligned, so a typed store into a zidl reservation
  of elements up to 4 bytes wide is aligned. Zig gains the write loans beside `writeRaw`:
  `zzdds.loanRaw` returns a `WriteLoan` whose `data` is filled in place, ended by
  `publishLoanRaw` (with the length used) or `returnLoanRaw`. Groundwork for zidl's
  loaned builders (`docs/design/loaned-builders.md`, now accepted).
- An application's own event loop can drive a manual `ExecutionRuntime` in place of
  `drive()` (`zzdds_c.h`'s `zzdds_ExecutionRuntime_attach_external_loop`). zzdds tells
  the loop which sockets to wait on through its `watch` hook (always before a socket
  closes), wakes it through its `wake` hook at most once per wait, and reports the next
  timer deadline from `zzdds_ExecutionRuntime_prepare_wait`; the loop calls the bounded,
  nonblocking `zzdds_ExecutionRuntime_service`. The loop may supply the runtime's clock.
  This settles the last open concurrency design item, the external-loop platform ABI.
- `zzdds::ExecutionRuntime` (zzdds.idl): an application creates a runtime of its own
  from any binding, hosted with its own worker threads or manual, running only in its
  `drive()` calls and the blocking calls that help it. `DomainParticipantFactory::
  set_default_runtime` makes a zzdds factory's new participants run on it, and
  `get_default_runtime` returns the selection. The handle, each selecting factory and
  each participant hold the runtime; the last to let go finishes it (draining a manual
  one, joining a hosted one's workers) and frees it, so no stop call is needed. `destroy`
  refuses while anything else uses it. Before, only Zig could supply a runtime, by
  installing it as the process default. zidl is pinned to `v0.3.45-zig.0.17.1`, whose C++
  and Java bindings convert an operation's enum result.
- The generated C++ and Java bindings now report a listener that throws, or whose
  arguments cannot be built, through `zzdds_listener_invocation_failed` (zidl's
  `--listener-failure-report`). Such a failure is logged, rate-limited, and makes
  `Subscriber::notify_datareaders` return ERROR. The C++ listener test and the Java smoke test check it.
- zidl is pinned to `v0.3.44-zig.0.17.1`, whose `--generate-views` gives the C, C++ and
  Zig typed readers `take_view`: a sample taken on loan and decoded in place, its strings
  and primitive sequences pointing into the loaned payload until the view is returned.
  The view smoke tests (`c_view_smoke`, `cpp_view_smoke` and `view_take_test`) check it
  over a live reader. Part B of `docs/design/shmem-zero-copy.md`, phase 1.

## 2026-11-25

- `set_listener` returns OUT_OF_RESOURCES, keeping the listener it would have replaced,
  when it cannot allocate the new registration or its listener's identity record, on
  every entity. Before, it panicked. The registration it was given is released, as a
  failed `create_*` releases its. A listener's identity record is now made when it is
  registered, so its callbacks can no longer run unexcluded for want of one.
- `zzdds_listener_invocation_failed` (`zzdds_c.h`) lets a binding's listener bridge
  report that its listener threw or could not be given its arguments. zzdds logs such
  failures at most once per 10 seconds, with a count of the rest, and
  `Subscriber::notify_datareaders` returns ERROR when a reader's listener failed,
  stopping there. The C++ and Java bridges do not call it yet.

## 2026-11-24

- C++ and Java `WaitSet::wait` and `get_conditions` build their results from each
  attachment's own keep-alive, which zzdds holds for the conversion
  (`zzdds_waitset_wait_leased`, `zzdds_waitset_get_conditions_leased`), so a condition
  detached and deleted on another thread meanwhile is never read freed. A failed
  conversion is OUT_OF_RESOURCES with no conditions.
- `WaitSet::shutdown` no longer runs its conditions' release hooks, so it never waits on
  application code: they run when the WaitSet is freed, by `destroy` or by a wait that
  returns after it. Detaching after `shutdown` stays ALREADY_DELETED.
- `QueryCondition::set_query_parameters` wakes the WaitSets the condition is attached to,
  since the query may now match a sample it did not. Replacing a QueryCondition's
  parameters while a read, a take or a WaitSet evaluates its query no longer frees them
  under that evaluation.
- A ReadCondition's trigger applies its state masks, and a QueryCondition's its query,
  too: it is true while a read or take with them would return a sample. Before, either was
  true while the reader held any sample, so a WaitSet woke for one its read could not
  return, such as a NOT_READ condition over READ samples.
- Within an ordered access (`Subscriber::begin_access`), every read and take keeps to the
  samples `begin_access` ordered, next-instance and copy-mode ones too, and a condition's
  trigger sees only those. A sample whose lifespan ends within that batch no longer lets
  a later arrival in.
- A blocking call from a listener on a hosted runtime helps the runtime, as on a manual
  runtime, rather than block the worker running it, which may be the only one free to
  process what the call waits for: `wait_for_acknowledgments` on a writer or publisher,
  `wait_for_historical_data`, a RELIABLE write waiting for room under RESOURCE_LIMITS,
  and a RELIABLE writer's deletion waiting for its unregisters to be acknowledged, which
  from a listener used to skip that wait. With one worker these timed out, or waited
  forever without a deadline. The call runs internal turns and due timers only, never
  another listener (docs/design/concurrency/operations.md#stable-helping-policy).
- A WaitSet holds itself while a thread waits on it: destroying it meanwhile ends the wait
  with ALREADY_DELETED; before, it freed the WaitSet under the waiting thread. The new
  `WaitSet::shutdown` closes a WaitSet for good without freeing it: it detaches its
  conditions and ends a wait in progress, and later waits, attaches, detaches and
  `get_conditions` return ALREADY_DELETED; shutdown again is OK. `destroy` shuts the
  WaitSet down first. A second wait on a WaitSet while one is in progress, even with a
  zero timeout, is PRECONDITION_NOT_MET. Attaching a condition that is already true now
  wakes a wait in progress. A condition that becomes true at the deadline or later is a
  TIMEOUT; only a wait's first look may still find one true.
- The Zig examples, integration tests and stress tests register their types through
  zidl `v0.3.43-zig.0.17.1`'s generated `{Type}TypeSupport.register`, as the C, C++ and
  Java ones do, instead of building the TypeSupport by hand. Each now registers every
  generated callback: `delete-contained-entities`' ContentFilteredTopic is evaluated in
  the reader, which had no `get_field`, and `source-timestamp`'s keyed type registers
  `has_key`, which it left out.
- A typed read or take keeps a sample its binding cannot decode rather than lose it, with
  zidl `v0.3.42-zig.0.17.1`. The binding takes on loan, decodes from the reader's own
  buffers, and returns what failed with the new `DataReader::return_loan_raw_failed`. By
  default the reader drops such a sample, logging a warning once, as before. A reader that
  calls `set_keep_undecodable(true)` keeps it instead, READ and marked
  `UNDECODABLE_SAMPLE_STATE`, for the application to collect with `take_raw` (that bit
  in its mask): to log it, save it, or read the fields it can. The bit is outside
  `ANY_SAMPLE_STATE`, so typed reads and takes and ReadConditions pass over such a
  sample, and restoring it raises no DATA_AVAILABLE. A restored sample goes back to its
  place by arrival and keeps to the history and RESOURCE_LIMITS: under KEEP_LAST it is
  replaced as an arrival would be, and under KEEP_ALL one that no longer fits is counted
  SAMPLE_LOST. A typed batch read or take now returns the samples that decoded, where one
  failure failed the batch and lost all of it.
- A Zig `OwnedRawSample` (`takeRaw`, `takeFilteredRaw` and the rest) is a loan of the
  reader's sample, not a copy: `deinit` ends it, `failed` names one that did not decode,
  and its reader cannot be deleted while one is out.
- A sample taken on loan holds its instance from being forgotten until the loan ends, so a
  loan's instance handles stay valid. A copy-mode take of a sample a read loan still pins
  copies it, made before the take changes anything; before, it freed it under the loan.
- Within an ordered access (`Subscriber::begin_access`), a loan-mode read or take, and so
  a typed one in any binding, returns only the samples `begin_access` ordered; later
  arrivals wait for `end_access`. Before, only the Zig `takeRaw` kept to that.

## 2026-11-23

- A raw read or take (`read_raw`, `take_raw` and the next-instance forms, copy or loan)
  that runs out of memory changes nothing: it makes its output, copies and loan slot before
  it takes, marks READ or pins a sample. Before, a take that ran out of memory building its
  output lost the samples it had taken, and a read left some samples READ that it never
  returned. A read-loan that runs short now fails whole, rather than returning part of its
  batch.
- A write blocked on RESOURCE_LIMITS reserves the room it is given, so writes waiting at
  once can no longer all take one freed slot and overfill the history. The oldest waiting
  write with room goes first. Deleting the writer ends a blocked write with
  ALREADY_DELETED; before, it could still commit after the delete returned.
  `max_samples_per_instance` bounds each instance, where it capped a keyed writer's whole
  history. Under KEEP_LAST, a write that replaces its instance's oldest change takes no
  room, where it was refused once the history held `max_samples`. A write that fails no
  longer leaves registered an instance it registered. A handle naming another of the
  writer's instances is PRECONDITION_NOT_MET, as DDS 1.4 §2.2.2.4.2.11 says, and one naming
  none is still BAD_PARAMETER. A loan published after its writer's deletion began is
  ALREADY_DELETED.
- `wait_for_historical_data` waits for the writers that owe the reader history when it is
  called, and returns OK at once when there are none. Before, a nonzero wait on a reader
  no writer had matched yet waited for a first match. An application that needs a writer to
  match first now waits for that (SUBSCRIPTION_MATCHED); the catchup examples do. A
  BEST_EFFORT reader returns OK at once, and logs a warning once. A writer that unmatches
  before delivering its history ends the wait with ERROR, and deleting the reader ends it
  with ALREADY_DELETED; before, deleting the reader from another thread freed it under the
  waiting call. A writer matched during the wait does not extend it, and the wait sleeps until
  woken rather than polling every millisecond. History the reader received but could not
  keep, because RESOURCE_LIMITS rejected it or memory ran out, fails the wait with ERROR
  rather than counting as delivered. A negative or unnormalized `max_wait` is
  BAD_PARAMETER. Taking a loan from a reader being deleted can no longer pin its freed
  protocol reader. The `wait-for-historical-data` integration scenario now asserts that an
  unmatched reader returns OK at once, and waits for the writer to match first.
- Deleting a DataWriter unregisters the instances it has registered, as DDS 1.4
  §2.2.2.4.1.6 says, whether by `delete_datawriter`, `delete_publisher` or a Publisher's or
  participant's `delete_contained_entities`: under `autodispose_unregistered_instances`
  its readers see them NOT_ALIVE_DISPOSED, and NOT_ALIVE_NO_WRITERS without it. A RELIABLE
  writer waits for its readers to acknowledge the unregisters, for up to RELIABILITY
  `max_blocking_time`, before discovery withdraws it. Before, it sent nothing for them, so a
  reader saw the writer lost and its instances NOT_ALIVE_NO_WRITERS whatever the policy.
- The Zig examples, integration tests and stress tests register their types' key
  projection (`projectKeyFromCdr`), as zidl's C, C++ and Java registrations do: their
  writers and readers keep each instance's key-only CDR rather than its first sample.
- zzdds pins zidl `v0.3.41-zig.0.17.1`, whose typed readers take a sample without valid data
  or a serialized key, as a dispose or unregister may carry its key hash alone, rather than
  failing on it: the value is left as it was, or given its default in a batch.
- `wait_for_acknowledgments` keeps its writer, or its Publisher's writers, alive while it
  waits. Before, deleting the writer from another thread, or from a callback the wait
  helped run, freed it under the waiting call. Deleting the writer now ends a DataWriter's
  wait with ALREADY_DELETED. Deleting one of its writers ends a Publisher's wait with ERROR,
  and deleting the Publisher with ALREADY_DELETED. Either wait covers what was written and
  the reliable readers matched when it began: a later write or match no longer extends it,
  and a reader that unmatches owes nothing more. An acknowledgment arriving at the deadline
  or later is a TIMEOUT; a zero `max_wait` only checks. A negative or unnormalized
  `max_wait` is BAD_PARAMETER. A Publisher's wait on a hosted runtime now sleeps until
  woken rather than polling every millisecond.
- Socket buffer sizes are configurable for both transports: `transport.udp.send_buffer_size`
  joins `recv_buffer_size`, and `transport.tcp` has both, for every connection. All default
  to 0, the OS default. An OS that refuses a size, as macOS and the BSDs do past their limit,
  is asked for half as much until it accepts; what was asked for and what the OS then
  reports is logged at debug. The participant's two unicast receive sockets, bound early to
  reserve their ports, now get `recv_buffer_size` too; before, it reached only the others.
- A reader bounds the fragmented samples it reassembles at once for each matched writer:
  `rtps.reassembly_max_samples` (16) and the bytes they declare, `rtps.reassembly_max_bytes`
  (256 MiB); 0 is no bound. Past either, a reliable reader sets aside the highest SN and a
  best-effort one the lowest. A sample declaring more than the byte limit is never
  reassembled, and a reliable reader counts it lost, as a GAP would. Before, a reader
  allocated whatever size a DATA_FRAG declared, up to 4 GiB, for any number of samples.
- WRITER_DATA_LIFECYCLE `autodispose_unregistered_instances` defaults to TRUE, as DDS 1.4
  §2.2.3.21 says (`@default(TRUE)` in `idl/dcps.idl`): a DataWriter's unregister now also
  disposes the instance unless the application turns this off, so readers see
  NOT_ALIVE_DISPOSED where they saw NOT_ALIVE_NO_WRITERS. The shape and registry examples
  turn it off where they unregister to show NOT_ALIVE_NO_WRITERS, as the OMG interoperability
  suite's `shape_main` does.
- A DataReader applies READER_DATA_LIFECYCLE's autopurge delays (DDS 1.4 §2.2.3.22): once
  an instance has been NOT_ALIVE_NO_WRITERS for `autopurge_nowriter_samples_delay`, or
  NOT_ALIVE_DISPOSED for `autopurge_disposed_samples_delay`, its queued samples are dropped,
  read or not, and it is forgotten unless a writer still has it registered. The reader's
  timer check does this, as it does DEADLINE. A zero delay, the policy's zero-initialized
  value, means never, as DURATION_INFINITE does.
- The participant keeps its discovered participants, DataWriters and DataReaders by GUID,
  and its discovered topics by name and type, rather than in lists it searched for each
  announcement, lookup and handle release.

## 2026-11-22

- An unregister under WRITER_DATA_LIFECYCLE `autodispose_unregistered_instances` is sent as
  dispose and unregister (PID_STATUS_INFO 0x3, both flags) rather than as a dispose alone
  (0x1), so a reader learns that the writer no longer has the instance registered. A reader receiving 0x3 makes the instance NOT_ALIVE_DISPOSED, where it made it
  NOT_ALIVE_NO_WRITERS before. `ChangeKind` has `not_alive_disposed_unregistered` for it.
- A DataWriter forgets an instance it unregisters (DDS 1.4 §2.2.2.4.2.7) rather than keeping
  it for its lifetime: `lookup_instance` then gives HANDLE_NIL, its old handle names nothing
  (BAD_PARAMETER from `get_key_value`, `write` and the others that take one), its key is
  freed, and writing it again registers it under a new handle. The writer's history keeps
  what it wrote. RESOURCE_LIMITS `max_instances` now bounds a writer's instances: writing a
  new one beyond it gives OUT_OF_RESOURCES, and `register_instance` HANDLE_NIL.
  `get_key_value` copies the key while it holds the writer's or reader's lock, as it can now
  be freed: the endpoints' `storedKey` and `keyValue` copy into a buffer the caller gives
  (`KeyCopy`), and `zzdds_get_key_value_writer`/`_reader` copy into theirs directly.
- A DataReader forgets an instance once it is not alive, no matched writer has it
  registered, and none of its samples is cached, queued or in a coherent set (DDS 1.4
  §2.2.3.22), checked as each read or take ends, or as a writer is lost. Before, a reader
  kept every instance a topic ever had. A later sample of its key starts a new instance:
  NEW, under a new handle, with generation counts of 0. A disposed instance whose writer
  still has it registered is kept, so its generation counts carry on. RESOURCE_LIMITS
  `max_instances` now counts the instances the reader holds rather than those with samples
  queued, found with a scan of the queue per sample: a sample of a new instance beyond it is
  rejected (REJECTED_BY_INSTANCE_LIMIT, with HANDLE_NIL as its instance). A synthetic
  NOT_ALIVE_NO_WRITERS sample carries its instance's key hash, which `take_raw` returns.
- UDP and TCP receive into a scratch buffer the runtime's backend lends each service call,
  not a 64 KiB stack buffer per call. Safe builds fill a stack buffer declared `undefined`,
  and the backend reads one datagram per call, so every datagram cost a 64 KiB fill: 29% of
  a ThreadSanitizer subscriber's time receiving large fragmented data, which then fell
  behind and lost fragments. The backend allocates the scratch once, from the runtime's
  allocator, so a transport's own allocations stay small.
- A reliable reader asks for just the missing fragments of a partly received sample when a
  HEARTBEAT lists it, with a NACK_FRAG (RTPS 2.5 §8.4.14.1.4). Before, its ACKNACK asked
  for the whole sample again. When a writer's burst overflowed the socket, every resend lost
  the same fragments at its end, so the sample never completed and a KEEP_ALL writer
  blocked. A GAP now also frees the fragments held for an SN it settles.
- Zig: the generated interfaces have their static operations and constructors, as every
  other binding does: `DDS.DomainParticipantFactory.get_instance()` and `delete_instance()`,
  `DDS.WaitSet.create(allocator)` and `DDS.GuardCondition.create(allocator)`. They call
  zzdds's C-ABI provider, which `src/root.zig` now exports as `zidl_provider`, and zidl
  checks its signatures at compile time (zidl's `--zig-provider-module`; needs zidl
  v0.3.40, pinned). The generated modules import zzdds as `zzdds_provider`, so each zzdds
  module rooted at `src/root.zig` has generated modules of its own. `zzdds.createFactory()`,
  `createWaitSet` and `createGuardCondition` remain.
- The hello_world and waitset examples use the process-wide factory
  (`get_instance`/`delete_instance`) in C, C++, Java and Zig, and Zig's waitset uses the
  generated `WaitSet.create` and `GuardCondition.create`. Each now deletes its
  participant's entities, the participant and the factory, and fails if any is refused.
  Before, releasing a factory of their own deleted the participant for them, and Java's
  never released its factory.
- A runtime timer no longer stops for good when it fires again just as its previous turn
  ends. The fire found the turn's request still running and left it to that turn, which had
  already finished; the timer then stayed marked as fired, so every later `armTimerNoLater`
  was skipped. That could stop a participant's DEADLINE and LIVELINESS checks, its SPDP
  announcements, lease expiry and locator refresh, or a reliable writer's heartbeats and
  resends. A fire that finds its timer's turn running now queues it again when that turn
  ends. Seen as a rare Windows CI failure of the `set_qos` DEADLINE test, which re-arms the
  checks on every call.

## 2026-11-20

- `get_key_value` keeps each instance's key rather than its first sample, answers for every
  instance it knows, and returns DDS return codes (`docs/decisions.md`). An instance keeps
  the key-only CDR `register_instance` passes, or a dispose or unregister carries; or its
  first alive sample's, projected to key-only by the type's new key projection
  (`TypeSupport.key_projection`, or `zzdds_set_key_projection` from C, which zidl's
  generated typesupport registers), or else kept whole. Before, it kept only the first alive
  sample: an instance only registered, or a reader's instance known only from a dispose, got
  BAD_PARAMETER, and each instance held a whole sample. `zzdds_register_instance_raw`,
  `raw_ops.registerInstanceRaw` and the Java runtime's `registerInstanceRaw` take the key-only
  CDR. `zzdds_get_key_value_writer` and `zzdds_get_key_value_reader` say whether a key is
  key-only and return DDS return codes rather than `-1` and `-2`: BAD_PARAMETER for a handle
  whose instance has no key (DDS 1.4 §2.2.2.4.2.9, §2.2.2.5.3.29) or a NULL argument,
  ALREADY_DELETED, NOT_ENABLED for a disabled writer or reader (§2.2.2.1.1.7), and
  PRECONDITION_NOT_MET for a buffer too small, with the size still reported; a NULL buffer
  of size 0 asks for it. They, `zzdds_register_instance_raw` and both
  `zzdds_lookup_instance_*` now hold the entity's quiesce reference while they use it, so a
  concurrent delete cannot free it under them. `raw_ops` `getKeyValueWriter` and
  `getKeyValueReader` return a copy of the key, made while they hold the writer or reader,
  or `error.AlreadyDeleted`, `NotEnabled` or `BadParameter`, and the Java runtime's
  `getKeyValueWriter` and `getKeyValueReader` the return code; they replace
  `getKeyValueRaw*`. Needs zidl v0.3.38 (pinned), whose generated `get_key_value` passes the
  return codes on, takes `(key_holder, handle)` in C and C++, and is `int
  get_key_value(Foo key_holder, long handle)` in Java; the registry examples use them.
- **Breaking:** the deprecated factory functions are removed, now that rmw_zzdds uses the
  generated ones (rmw_zzdds#19). In C, use `zzdds_DomainParticipantFactory_create` and
  `_create_with_allocator` instead of `zzdds_create_factory` and `_with_allocator`, and
  `zzdds_DomainParticipantFactory_release` instead of `zzdds_destroy_factory`. In C++, use
  `zzdds::DomainParticipantFactory::create([allocator])` instead of `zzdds::create_factory`.
  In Java, use `Zzdds.zzdds.DomainParticipantFactory.create()` instead of
  `ZzddsRuntime.createFactory`. Zig's `zzdds.createFactory` and the language spikes now
  use the generated construction too. CI tests against rmw_zzdds at its #19 merge.
- The language spikes build and run again: they found zzdds's install under the old
  `zzdds-examples` layout, and declared or called `zzdds_register_type_support[_ctx]` and
  `DDS_DataReader_return_loan_raw` with older signatures (the Rust spike crashed returning
  its loan). A new CI job, `language spikes`, checks their hand-written
  C declarations against the headers, builds them all and runs each probe expected to
  pass, with `examples/spikes/build_all.py --run`.
- A disabled entity takes what DDS 1.4 §2.2.2.1.1.7 lets it take, the same on every entity
  (`docs/decisions.md`). Deleting from a disabled DomainParticipant, Publisher or
  Subscriber now works: `delete_publisher`, `delete_subscriber`, `delete_topic`,
  `delete_contentfilteredtopic`, `delete_datawriter`, `delete_datareader` and their
  `delete_contained_entities` returned NOT_ENABLED, so a tree built disabled could not be
  taken apart until enabled. A disabled DataReader takes `create_readcondition` and
  `create_querycondition`; `lookup_topicdescription`, `find_topic`, `lookup_datawriter`,
  `lookup_datareader` and `contains_entity` work on a disabled entity; and the get-status
  operations of a disabled Topic, DataWriter or DataReader return the initial status
  rather than NOT_ENABLED. `get_current_time` on a disabled DomainParticipant now returns
  NOT_ENABLED, and `register_instance` on a disabled DataWriter HANDLE_NIL. A DataReader's
  `delete_contained_entities` deletes its ReadConditions and QueryConditions; it returned
  OK and deleted nothing.
- The default QoS operations are safe to call from several threads at once:
  `set_default_participant_qos`, `set_default_publisher_qos`, `set_default_subscriber_qos`,
  `set_default_topic_qos`, `set_default_datawriter_qos` and `set_default_datareader_qos`, and
  their `get_default_*_qos`. Each replaced its value with no lock, so two replacements
  could free the same value, and a copy could read one being freed. So could a
  DomainParticipant's `get_qos`, while `set_qos` replaced its QoS, and creating a
  Publisher, Subscriber or Topic read its ENTITY_FACTORY without the lock. The
  DomainParticipantFactory's `set_qos` and `get_qos` now take a lock too, and
  `create_participant` reads its ENTITY_FACTORY once, so a participant is started
  exactly when it is created enabled.
- A Publisher's or Subscriber's `set_qos` no longer races with the operations that read
  its PRESENTATION: creating a DataWriter or DataReader, `end_coherent_changes`,
  `begin_access` and `end_access`. `set_qos` replaced the whole QoS under its lock, and
  those operations read PRESENTATION without it; they now read it under the lock. Unlike
  a reader's or writer's fixed policies, PRESENTATION may change until the Publisher or
  Subscriber is enabled, so #184's fix, which stops rewriting the fixed policies, did not
  apply.
- zzdds, its examples and its test apps require Zig 0.17.1, so release tags end in
  `-zig.0.17.1`. zzdds pins zidl `v0.3.37-zig.0.17.1`. Interop CI and releases use the
  dds-rtps harness tag `zenzen-76cd6f4-zig.0.17.1`.

## 2026-11-19

- A DataReader's or DataWriter's `set_qos` no longer races with the threads that read its
  QoS. It replaced the whole QoS under its lock, while the timer checks, the receive path
  and the write path read it without that lock; ThreadSanitizer caught the deadline check
  doing so. `set_qos` now changes only the policies that may change, so the rest are
  never written after creation, and the changeable values those paths read (DEADLINE,
  TIME_BASED_FILTER, autodispose) are kept as atomics it updates.
- C and C++ programs get zidl-cdr from libzzdds alone. `zzdds.dll` now exports all of
  zidl-cdr's C API, both `zidl_cdr.c` and the Zig wire functions, as `libzzdds.so`
  already did. The install tree no longer ships the static `zidl_cdr` archive: in the
  CMake package `ZZDDS::zidl_cdr` forwards to `ZZDDS::zzdds`, and `zzdds.pc` drops
  `-lzidl_cdr`. A program, the JNI glue and libzzdds therefore share one zidl-cdr and one
  allocator; before, on Windows, each had its own copy, so a generated `_free` in the
  DLL could free with a different allocator from the one that allocated. The macOS
  archive repack and the separate MSVC-ABI archive build go with the archive.
- A DomainParticipant allocates the handles of the entities it names
  (`docs/design/handle-registries.md`) instead of hashing GUIDs and topic names into them,
  so two can no longer share a handle. A participant or endpoint that is lost and found
  again gets a new handle, and the old one names nothing. A Topic's handle is the one its
  DCPSTopic sample and `get_discovered_topics` give; before, it came from a separate
  counter. Handles are scoped to the participant, so every participant's own handle is the
  same. `ignore_publication` and `ignore_subscription` record the endpoint's GUID, so an
  ignore outlives the handle. A handle that names no DataWriter or DataReader now returns
  BAD_PARAMETER, as `ignore_participant` and `ignore_topic` already did. An endpoint can
  therefore be ignored only once it is discovered. `get_matched_subscription_rtps_guid`
  and `get_matched_publication_rtps_guid` no longer return PRECONDITION_NOT_MET, which
  reported a collision. `zzdds.dcps.guidToHandle` is removed.
- A participant no longer loses a peer that announces itself while the participant is
  starting. SEDP listens before SPDP starts and passed a peer's unicast SPDP announcement
  on to it; with no callbacks yet, SPDP recorded the peer without discovering it, and
  ignored its later announcements as repeats. SPDP now drops announcements until it has
  started, and the peer is discovered when it announces again. This was also a data race
  (`SpdpEndpoints.start` set its callbacks with no lock), seen under ThreadSanitizer.
- Under `-Ddebug-allocator`, a factory on the DebugAllocator also registers it as the
  process-wide C ABI allocator, unless the app has registered one. The generated
  `{Type}_free` functions free through that allocator, so a sequence an entity returned
  (C++ `ContentFilteredTopic::get_expression_parameters`, say) no longer goes to libc's
  `free`. A C ABI block allocated before the first factory still goes back to libc. CI
  now runs the C/C++ binding smoke tests with `-Ddebug-allocator`.
- A reader or writer deleted by a cascade (a factory's `release`, `zzdds_destroy_factory`)
  while it has an outstanding loan keeps its handle until the last loan comes back, so C++
  and Java can return it; the return frees the entity. Every other operation on it,
  including its zzdds extension operations, returns `ALREADY_DELETED` (nil for an entity),
  and `publish_loan_raw` returns the loan and `ALREADY_DELETED`. A deleted writer's
  protocol writer stops its heartbeat at deletion. Under `-Ddebug-allocator`, the leak
  check waits for such entities.
- A DataReader allocates its instance handles too, so two instances can no longer share
  a handle, and with it their KEEP_LAST history, instance state, TIME_BASED_FILTER window
  and owner. Each built-in topic sample now names its own participant or topic: all
  DCPSParticipant samples were one instance, as were all DCPSTopic samples, under a handle
  `get_discovered_participants` and `get_discovered_topics` did not return.
- A DataWriter allocates its instance handles (`docs/design/handle-registries.md`) instead
  of hashing the key hash into one, so two keys can no longer share a handle.
  `lookup_instance` returns HANDLE_NIL for a key the writer never registered or wrote, as
  the spec says; it used to return a handle for any key. A handle names an instance of the
  writer that issued it: `write`, `dispose` and `unregister_instance` given another
  writer's handle return BAD_PARAMETER. The C ABI's `zzdds_register_instance_raw` and
  `zzdds_lookup_instance_writer` use the writer they are given (they ignored it), and
  raw_ops's `registerInstanceRaw`, `lookupInstanceWriter` and `lookupInstanceReader` take
  the entity and a key hash (zidl v0.3.36's generated Zig code passes them).
- A Zig application's keyed KEEP_LAST DataWriter keeps `depth` samples per instance, as
  a C or C++ one does. The generated Zig code's write path gave the writer's history no
  instance, so it kept `depth` samples across all instances, and a late-joining
  TRANSIENT_LOCAL reader or a reliable reader repairing a loss missed the rest.
  `DataWriterImpl.writeRaw`, `publishLoan`, `disposeRaw` and `unregisterRaw` lose their
  `instance_handle` argument: the instance is the key hash.

## 2026-11-18

- The DomainParticipantFactory moves onto zidl's generated construction
  (`docs/design/factory-construction.md`). A factory of one's own is
  `zzdds_DomainParticipantFactory_create[_with_allocator]` in C,
  `zzdds::DomainParticipantFactory::create([allocator])` in C++ and
  `Zzdds.zzdds.DomainParticipantFactory.create()` in Java (`AutoCloseable`). Its strict
  `destroy()` returns PRECONDITION_NOT_MET while participants remain; `release()`, which
  C++ and Java run when the owner is dropped or closed, deletes them first, as
  `zzdds_destroy_factory` always did. Java factories are now deleted on `close()`.
- The spec's process-wide factory: `DDS::DomainParticipantFactory::get_instance()`
  creates it on first use and returns it, borrowed, to every caller, and
  `delete_instance()` deletes it, or returns PRECONDITION_NOT_MET while it has
  participants (zidl's `@static`). The next `get_instance()` creates a new one.
- `DomainParticipantFactory::delete_contained_entities()` deletes every participant and
  everything in it, or returns PRECONDITION_NOT_MET and deletes nothing while any of them
  has an outstanding loan.
- Deprecated: `zzdds_create_factory[_with_allocator]`, `zzdds_destroy_factory`, C++'s
  `zzdds::create_factory` and Java's `ZzddsRuntime.createFactory`. They stay until
  rmw_zzdds moves over. The hand-written C++ `DomainParticipantFactorySupport` is gone:
  zidl's generated class is concrete. `ZzddsRuntime.asZzddsFactory` returns a factory
  that is already the zzdds view as is.
- Every example and test creates its factory through the generated functions.
- `zzdds_factory_is_nil` is removed: a failed `zzdds_create_factory` is NULL, so check for
  that. The examples, integration tests, spikes and the C++ and Java runtimes now do.
  **Breaking** for C callers of `zzdds_factory_is_nil`.
- At the C ABI, NULL is every interface's nil (zidl v0.3.34's provider contract,
  `docs/design/c-abi-provider.md` there). A function that finds or makes nothing returns
  NULL: a failed `create_*`, `lookup_*` or `find_topic`, a failed `zzdds_create_factory`,
  and a `DDS_X_as_zzdds_X` conversion of a handle zzdds did not issue. They used to
  return a nil handle, which is not NULL, so C callers' NULL checks never fired. NULL
  given as a function's object or argument is the nil, which refuses the call, where a
  NULL object used to crash; downcasts and conversions of NULL are NULL.
  `zzdds_factory_is_nil` is deprecated and true for NULL. C++ and Java `create_*`
  failures are now `nullptr` and `null`. **Breaking** for C callers that called through
  a failed `create_*`'s result unchecked: it is NULL now, which still refuses the call.
- `attach_condition` and `detach_condition` of a nil condition, and `delete_readcondition`
  of a nil, return `BAD_PARAMETER`. A NULL condition from C used to reach them with an
  undefined vtable.

## 2026-11-17

- Removed the deprecated C functions `zzdds_create_waitset`/`zzdds_create_guardcondition` (and
  `_with_allocator`), `zzdds_waitset_is_nil`/`zzdds_guardcondition_is_nil` and
  `zzdds_destroy_waitset`/`zzdds_destroy_guardcondition`. Use the generated
  `DDS_WaitSet_create`/`DDS_GuardCondition_create` (and `_with_allocator`), which return NULL
  on failure, and `DDS_WaitSet_destroy`/`DDS_GuardCondition_destroy`. rmw_zzdds, their last
  user, has moved to the generated functions.
- A Topic's INCONSISTENT_TOPIC status works (DDS 1.4 §2.2.4.1). Each discovered DataWriter
  or DataReader with the Topic's name and another type name counts once, including those
  discovered before the Topic was created; announcing it again does not count it again. It
  wakes the Topic's StatusCondition and calls `on_inconsistent_topic`, the Topic's or else
  its participant's, with the Topic's handle. A disabled Topic's listener is called once it
  is enabled. Nothing used to set it.
- A participant's Topics and ContentFilteredTopics each have their own name (DDS 1.4
  §2.2.2.2.1.12; DDS-XTypes 1.3 §7.6.4.1 states the restriction it lifts): `create_topic` and
  `create_contentfilteredtopic` return nil for a name already taken, whatever the type, and
  release the listener given. `find_topic` counts the Topic it returns: `delete_topic`
  deletes it with the last of its `create_topic` and `find_topic` references (§2.2.2.2.1.11),
  and one before the last succeeds even while the Topic is in use. A second Topic of the
  same name used to be created, and the first `delete_topic` deleted a Topic found again.
  **Breaking** for applications, rmw_zzdds among them, that call `create_topic` for each
  endpoint of a topic: the second gets nil, so look the Topic up with `find_topic` first.
- A `create_*` that fails releases the listener it was given (`release_listener_data`),
  once, wherever it fails: inconsistent QoS, another participant's Topic, out of memory, or
  a nil parent. It used to free the registration without releasing it. The C++ and Java
  bindings, which read the new entity's listener back to release theirs, no longer do (zidl
  v0.3.33); that read-back could release a registration twice when a callback of the new
  entity replaced it first.
- `WaitSet::detach_condition` returns `PRECONDITION_NOT_MET` for a condition whose entity was
  deleted, as it already did once the entity was freed. Deleting an entity detaches its
  StatusCondition and ReadConditions from every WaitSet at once, as `wait` and `get_conditions`
  already showed. While a runtime thread still held the entity, `detach_condition` used to
  return `OK`.

## 2026-11-16

- A Subscriber's DATA_ON_READERS status works (DDS 1.4 §2.2.4.2.2, §2.2.4.4). Data arriving
  at any of its readers sets it and wakes its StatusCondition; a read or take of any of its
  readers, or a reader's `on_data_available`, resets it. When the Subscriber's listener, or
  else its participant's, takes it, `on_data_on_readers` is called in place of the reader's
  `on_data_available` and resets only DATA_ON_READERS, so `notify_datareaders` from it then
  calls the readers' own. It used to be neither set nor called.
- SPDP announces a participant's USER_DATA as `PID_USER_DATA` (0x002C), and a peer's shows up
  in the DCPSParticipant built-in topic. A participant's `set_qos` that changes it announces
  the participant again at once, and a peer reports the change as a new DCPSParticipant
  sample. It used to be decoded and dropped, and never sent.
- **Breaking** for discovery plugins written in Zig: `Discovery.Vtable` has an optional
  `update_user_data`, which participants call with their new USER_DATA. A plugin that
  leaves it null keeps announcing the USER_DATA it started with.
- SEDP announces each endpoint's Topic TOPIC_DATA as `PID_TOPIC_DATA` (0x002E), and a peer's
  shows up in the DCPSPublication and DCPSSubscription built-in topics. A reader on a
  ContentFilteredTopic announces its related Topic's. A Topic's `set_qos` that changes it
  announces the Topic's DataWriters and DataReaders again. It used to be neither sent nor
  reported.
- `WaitSet` and `GuardCondition` are created by generated constructors: C
  `DDS_WaitSet_create()`/`DDS_GuardCondition_create()` and their `_with_allocator` forms
  (NULL on failure), C++ `DDS::WaitSet::create()`/`DDS::GuardCondition::create()`, and Java
  `Dcps.DDS.WaitSet.create()`/`Dcps.DDS.GuardCondition.create()` (AutoCloseable). The
  creator's wrapper owns the object: dropping the C++ wrapper, or closing the Java one,
  destroys the object, and `destroy()` does so explicitly, once. A Java wrapper that is
  never closed does not yet release its object when collected. C++ WaitSets keep attached conditions alive as before.
- Removed C++ `zzdds::create_waitset`/`create_guardcondition` and Java
  `ZzddsRuntime.createWaitSet`/`createGuardCondition`/`destroyWaitSet`/
  `destroyGuardCondition`: use the generated `create()` and `destroy()`/`close()`. The examples
  and integration tests use the generated constructors in every language.
- Deprecated: the C functions `zzdds_create_waitset`/`zzdds_create_guardcondition` (and
  `_with_allocator`), `zzdds_waitset_is_nil`/`zzdds_guardcondition_is_nil` and
  `zzdds_destroy_waitset`/`zzdds_destroy_guardcondition`. They remain only until rmw_zzdds
  calls the generated functions.

## 2026-11-15

- SEDP announces each endpoint's Publisher or Subscriber GROUP_DATA as `PID_GROUP_DATA`
  (0x002D), and a peer's shows up in the DCPSPublication and DCPSSubscription built-in topics.
  A Publisher's or Subscriber's `set_qos` that changes it announces its endpoints again. The
  PID used to be defined but never sent, and a peer's was never reported.
- QoS whose policies are inconsistent (DDS 1.4 §2.2.3) is refused.
  `create_topic`, `create_datawriter` and `create_datareader` create nothing, and `set_qos`
  and `set_default_*_qos` return `INCONSISTENT_POLICY`. The checks: a KEEP_LAST HISTORY
  no deeper than RESOURCE_LIMITS' `max_samples_per_instance`, which `max_samples` is no
  smaller than, the same within DURABILITY_SERVICE, and a reader's DEADLINE period no
  shorter than its TIME_BASED_FILTER separation. Unlimited limits and an unset DEADLINE
  always pass. Such QoS, which the spec prohibits, used to be accepted.

## 2026-11-14

- The process config (`zzdds.toml`, or `zzdds_process_configure_from_file`) gains a
  `[default_runtime]` table and a `default_runtime_policy`. The table sets the implicit default
  runtime's `hosted_workers` (previously fixed at 2) and `inline_turns`. Its `mode` cannot be
  manual, and such a config, or one with no workers, is refused with `BAD_PARAMETER`.
  `DEFAULT_RUNTIME_DISABLED` makes participant creation without a selected runtime fail. The
  C, C++ and Java `ProcessConfig` types gain the matching fields.
- **Breaking** for Zig: `trace.AsyncRingSink.startFlushThread` is removed, so zzdds starts no
  thread of its own. `attachRuntime(rt)` replaces it: the sink holds an owner reference to
  `rt` and drains there, within 5 ms of an event arriving in an empty ring, on a hosted
  worker or inside a manual runtime's `drive`. An idle ring never wakes the runtime. An
  unattached sink is still drained by `flush()` and its `deinit`.
- A participant announces its new unicast locators as soon as its host gains or loses an
  interface address, and peers move to them. It used to keep announcing the locators it
  started with, so after DHCP renumbering, a VPN or Wi-Fi roaming, remote hosts kept
  sending to an address it no longer had and never learned the new one. On the peer,
  SPDP matches SEDP's and WLP's built-in endpoints for it afresh, so they replay its
  endpoints, whose existing matches then move to the new locators too. The UDP transport
  logs each change of interface addresses.
- **Breaking** for discovery plugins written in Zig: `Discovery.Vtable` has an optional
  `update_locators`, which participants call with their new locators. A plugin that
  leaves it null keeps announcing the locators it started with.
- A remote participant whose SPDP announcements stop is lost only once three liveness
  probe attempts (1 s each) have gone unanswered, or its lease runs out, rather than
  after the first: one lost HEARTBEAT or ACKNACK no longer evicts a live participant.

## 2026-11-13

- Add opt-in checked native/C typesupport registration, including ctx callbacks,
  before-history processing of DATA/fragments/prematch, immutable installation
  and callback-context retirement pins. Preserve legacy registration contracts.
  Generated-callback tests cover keyed/keyless values and evolution defaults.
- A `set_qos` on a DataReader or DataWriter (or a Subscriber's or Publisher's
  PRESENTATION) counts each discovered remote endpoint it makes incompatible in
  `REQUESTED_INCOMPATIBLE_QOS` / `OFFERED_INCOMPATIBLE_QOS`, as the change is made,
  including one it was not matched with because of PARTITION. It used to count only the
  matches its announcement removed, so an endpoint in another partition was never
  counted.
- A DataReader's or DataWriter's `set_qos` keeps the endpoint alive until it returns. One
  deleted meanwhile, by a listener running on a runtime worker (such as the
  incompatible-QoS listener the change itself raises), makes it return
  `RETCODE_ALREADY_DELETED`; it used to write into the freed endpoint. `set_qos` calls
  on one endpoint, from a listener its change raised say, take effect one at a time, so
  `get_qos` reports the QoS the endpoint was last announced and matched with.

## 2026-11-12

- `REQUESTED_INCOMPATIBLE_QOS` and `OFFERED_INCOMPATIBLE_QOS` count each incompatible
  remote endpoint once, as DDS defines `total_count`, rather than each of its
  announcements. A known endpoint announced again counts only if it was compatible
  before; one discovered again after its loss (lease expiry, goodbye, failed liveness
  probe, SEDP dispose) counts again. In-process
  discovery counted a reader's incompatible writers twice when the reader was created
  after them, and every other incompatible reader on the topic again too.
- `on_reliable_reader_ready` and `on_reliable_writer_ready` (`DataWriterListenerEx`,
  `DataReaderListenerEx`) now come after the `on_publication_matched` or
  `on_subscription_matched` call for the same match, when there is one. On the shared
  runtime a BEST_EFFORT match always reported ready first, and a RELIABLE handshake
  finishing on another runtime worker occasionally did too.
- **Breaking** for contributors: the `-Dshared-runtime` build option is removed, along with
  the matching option in the example, integration-test and stress builds and their runner
  scripts' `ZZDDS_SHARED_RUNTIME` variable. Every participant runs on the shared runtime.
- **Breaking** for Zig: `DomainParticipantFactoryImpl.selectRuntime` no longer returns
  `error.SharedRuntimeDisabled`, and `zzdds.runtime.enabled` is removed.
- The binding smoke tests check one-callback-at-a-time listener identities and released
  rejected registrations unconditionally.
- **Breaking** for Zig: the UDP transport no longer starts a receive thread per socket.
  Its sockets receive only as sources on a progress backend, so `listen` on a
  `UdpTransport` not attached to one (`Transport.attachBackend`) fails with
  `error.NoProgressBackend`. Participants attach it for you. `PollingMonitor` no longer
  re-polls interfaces on a thread of its own, and `PollingMonitor.init` drops its
  interval argument: the transport re-polls them on its runtime.
- `zzdds.runtime.testing.HostedPoll` runs a hosted runtime over the readiness backend,
  for tests that drive a transport without a participant.
- **Breaking** for Zig: the TCP transport no longer starts an accept thread or a receive
  thread per connection, and never dials or sends blocking. `listen` and `send` on a
  `TcpTransport` not attached to a progress backend fail with `error.NoProgressBackend`.
  A refused dial now fails after `send` returns, when the backend finds the connect
  refused and closes the connection, and a send while an earlier frame waits on the
  connection reports `would_block`. A closed connection is freed as soon as it closes,
  not by the next dial or accept.
- A participant no longer has a timer thread or a path that runs without a runtime: its
  DEADLINE, LIVELINESS and held-data checks run only as a timer on its runtime, and what it
  receives always goes through its ingress context. The factory attaches the runtime before
  checking the participant's own TCP transport, so a participant that fails there is torn
  down like any other.
- A writer no longer starts a heartbeat thread. Its periodic HEARTBEAT, probe deadlines and
  reconnection repair run as a timer on its runtime; a `StatefulWriter` used without a
  runtime sends no periodic HEARTBEAT.
- SPDP no longer starts a timer thread. Its announcements and lease checks run as timers on
  its runtime; `SpdpEndpoints` used without a runtime announces only once, at `start`, and
  checks leases only when its owner calls `checkLeases`.
- **Breaking**: the `timer_clock_name` participant setting is removed, from `zzdds.idl`'s
  `ParticipantConfig` (and so the generated C, C++ and Java config types), configuration
  files and the Zig schema, along with the factory's `ClockRegistry`. Timed QoS runs on the
  participant's runtime clock. Configuration files should drop it: it is no longer a known
  key, which a strict read rejects.
- **Breaking** for Zig: the `shared_runtime_ready` flag is removed from `Transport.Vtable`
  and `Discovery.Vtable`, and `tcp_transport.shared_runtime_ready` with it. Participant
  creation no longer checks it: a plugin that cannot run on the runtime fails creation from
  `attach_backend` or `attach_runtime`, whose docs now state the contract (no threads of its
  own; no fixed `wlp_tick` period).
- **The shared runtime is the default.** Participants run on its hosted workers: receive,
  discovery, heartbeats and timers are runtime turns instead of a thread per socket and per
  concern. Listeners run as runtime turns too, so one can run after the call that caused it
  has returned (`on_data_available` after `wait_for_historical_data()`, for example).
  `-Dshared-runtime=false` still builds the threaded implementation, for contributors only,
  until it is deleted.
- CI runs every lane on the shared runtime and drops the duplicate shared-runtime lanes;
  nothing tests the threaded implementation any more. The shared-runtime interop lane's
  packet capture goes with it.
- CI's new `resources-typesupport` job tests loadable typesupport, resource construction,
  authoring and provider bindings on every PR: Linux in Debug and ReleaseSafe, macOS and
  Windows in ReleaseSafe, and Linux under ThreadSanitizer. It replaces the separate,
  path-filtered typesupport-platforms and resource-construction workflows.
- The example, integration-test and stress Zig apps build their own zzdds on the shared
  runtime by default. Their runner scripts pass `-Dshared-runtime=false` when
  `ZZDDS_SHARED_RUNTIME=0`, rather than `-Dshared-runtime=true` when it is `1`.
- With `-Dshared-runtime` on, the runtime's own tests reuse the main library build instead
  of compiling a second one.
- On the shared runtime, a DataReader or DataWriter kept alive past its participant's
  deletion (for example by its protocol endpoint's retirement) no longer refers to the
  participant's freed listener group: it leaves the group when it is deleted.

## 2026-11-11

- The wire trace is configured per participant: a `-Dwire-trace` build traces what its
  `[trace]` config section (`zzdds::TraceConfig`) asks for, so C, C++ and Java applications
  can trace from `zzdds.toml` with no code. It sets the sink (`"none"`, the default,
  `"stderr"`, `"stdout"` or a file path), the scope (discovery's built-in endpoints, user
  endpoints or both), the format, and a participant filter (include or exclude listed GUID
  prefixes, matching an event's sender or destination). Discovery traffic is now traced too
  without extra wiring. Without `-Dwire-trace` the section is validated and ignored, with
  one warning when a sink is set.
- Trace events record the participant a message was sent to, where known (`dst`), and the
  NDJSON format's ACKNACK and GAP lines are valid JSON.
- **Breaking** for Zig: `DomainParticipantFactoryImpl.setTraceConfig` and
  `trace.TraceConfig` are replaced by `setTraceSink`, which replaces the configured sink
  with the application's own while the config's scope and filter still apply. The
  `-Dguid-filter` build option is removed: filtering is configuration.
- `-Ddebug-allocator` builds check for leaks. When the last factory created with the default
  allocator is destroyed, nothing it or its entities allocated may still be live: the
  DebugAllocator logs each allocation that is, and the process panics. Before, its leak
  check never ran. A factory destroyed from a listener is not checked, since entities deleted
  there are freed once the listener returns.
- The shared-runtime interop lane keeps a failing run's packets, as the TSan lane does.
- The readiness backend's tests wait until every loopback datagram they send has arrived
  before servicing. On macOS a datagram can arrive after `sendto` returns, which
  intermittently failed a test expecting all three of its datagrams.
- The Java `shape` example's run script keeps its subscriber reading until it is stopped.
  It used to stop after 10 read periods (about 2s), which on a slow runner ended before the
  publisher's JVM had matched and written a sample.
- The `cft-reconfigure` integration test's publishers wait for the subscriber's readers to
  match, and later to disconnect, by polling the writer's matched status, not the count
  their listener last saw.
  On the threaded runtime one endpoint's listener callbacks can run at once and arrive out
  of order, which left the listener at 1 of 2 matches. docs/roadmap.md records the gap.

## 2026-11-10

- Update zidl to 0.3.29 and adopt its split runtimes. zzdds exports zidl's codec as the
  `zidl_cdr` module and its binding support as `zidl_bindings`, also reachable as
  `zzdds.zidl_cdr` and `zzdds.zidl_bindings`. **Breaking** for Zig consumers: the `zidl_rt`
  module and `zzdds.zidl_rt` are gone; import `zidl_cdr` or `zidl_bindings` through the zzdds
  dependency, so generated and handwritten code share one copy of each.
- The C ABI library and the installed `zidl_cdr` archive use zidl's shared native codec, so
  building them from source requires Zig. C and C++ applications keep their own compiler,
  the installed headers and the same link names. On Windows the installed archive is built
  for the MSVC ABI, which MSVC needs to link it.
- C++ and Java bindings release a listener that `set_listener` or `set_listener_ex` rejects
  (any result but `RETCODE_OK`, such as `RETCODE_ALREADY_DELETED` on an entity being
  deleted). Java previously kept a rejected listener alive, and C++ leaked the registration
  a rejected `set_listener_ex` built. `ReturnCode_t` is annotated `@success_result(RETCODE_OK)`
  for this.
- Interop CI and releases use the dds-rtps harness tag `zenzen-76cd6f4`.
- The `presence` example subscribers detach their listener before deleting the reader.
  Deleting it while `on_data_available` ran made `take()` return `ALREADY_DELETED`, which
  the C subscriber reported as a failure.

## 2026-11-05

- `set_listener` and `set_listener_ex` on any entity, called from application code, return
  only once no callback is still running through the listener they replaced, or through one
  replaced before it. A listener may still replace or clear itself from a callback, which
  does not wait. Clearing a reader's own listener before deleting the reader therefore leaves
  no callback running through that listener. It does not wait for a callback about the reader
  running through its subscriber's or participant's listener; clear those too if they use
  the reader.
- On the shared runtime, a received datagram queued for a participant or for discovery is
  freed before its context can close. Before, a runtime worker could free it after
  `delete_participant` returned, with an allocator the application might already have
  torn down.
- On the shared runtime, discovery creates the WLP endpoints before SEDP starts listening.
  WLP receives through SEDP's listener, so a runtime worker could hand WLP traffic to
  endpoints still being created.
- RequestedIncompatibleQosStatus and OfferedIncompatibleQosStatus fill `policies` with a
  count for each policy found incompatible. A writer created after an incompatible reader
  was discovered now reports that incompatibility; before, only a later QoS change that
  removed a match counted it.
- CI runs every unit test on a `-Dshared-runtime` build. Tests that check delivery at points
  they choose drive a manual runtime on their own thread, and `build.zig`'s
  `not_yet_on_shared_runtime` list is gone.
- CI runs the ThreadSanitizer examples (waitset, shape and custom-allocator) on a
  `-Dshared-runtime` build too.
- Update zidl to 0.3.27 and enable its retirement query for C++ and Java bindings.
  Late callbacks cannot recreate wrappers for deleted entities, including when a
  callback first exports its native handle after deletion.
- Retire C++/Java entity handles when deletion completes, even when an in-flight
  native operation delays freeing storage. Cover deferred containers, participant
  teardown and owned conditions; waitsets no longer return retired conditions.
  Keep retirement notifications single-shot and add deterministic lifetime tests.
- Deleting a Topic or ContentFilteredTopic retires its wrappers before the delete returns,
  even when a deleted reader or writer still finishing keeps it alive. Deleting a participant
  does the same for its builtin subscriber, readers and topic descriptions when its teardown
  is deferred.
- The `wait-for-historical-data` integration test starts the publisher first and the
  subscriber only once the historical batch is written. Starting the subscriber first let
  discovery match its reader mid-batch, which intermittently failed the test. The negative
  `wait_for_historical_data()` check now uses a reader on a topic no process writes.
- CI runs the stress suite on Linux ARM64 and macOS ARM64, on the default and
  `-Dshared-runtime` builds.
- In CI's stress lanes, the stress apps' own zzdds now allocates through a DebugAllocator
  (`ZZDDS_DEBUG_ALLOCATOR=1`). Before, `-Ddebug-allocator` reached only the root build,
  so double-frees and uses after free inside zzdds went unchecked there. The stress apps
  build it with the new `-Ddebug-allocator-stack-traces=false`, which keeps every check
  but records no allocation or free sites. The stress runs now fail on its double-free and
  mismatched-free reports, which it logs without stopping the process.
- The `participants` stress scenario announces participants every 100 ms and waits for each
  endpoint's first match, so participants created apart match too.
- On macOS, every participant on a host can bind the domain's discovery port. The UDP
  transport now sets `SO_REUSEPORT` there as well as `SO_REUSEADDR`. Without it, only the
  first participant got the port, and the others received no multicast SPDP.
- CI runs the stress tests on a `-Dshared-runtime` build too, and logs the stacks of a stress
  process that outlives its timeout. Every `lifecycle_churn` scenario now runs under
  ThreadSanitizer, on both builds.
- CI runs rmw_zzdds and the dds-rtps interop suites on a `-Dshared-runtime` build: every vendor,
  and self-interop under ThreadSanitizer.
- CI runs the unit tests on a `-Dshared-runtime` build, plain and under ThreadSanitizer, except
  the files in `build.zig`'s `not_yet_on_shared_runtime`. The mock transport can run on the
  shared runtime, and the lossy transport can when the transport under it can.
- `delete_topic` and `delete_contentfilteredtopic` return `PRECONDITION_NOT_MET` while a
  DataWriter, DataReader or (for a Topic) ContentFilteredTopic uses it, and for one belonging
  to another participant. They used to free it regardless, leaving a reader on a deleted
  ContentFilteredTopic to evaluate a freed filter on its next sample. `create_datawriter`,
  `create_datareader` and `create_contentfilteredtopic` now fail on a topic of another
  participant, or a nil one. A reader on the builtin Subscriber counts as a user like any other.
  A reader with a delivery in flight keeps its topic alive through `delete_contained_entities`
  and `delete_participant`.
- The mock-loopback tests use `c_allocator` under Valgrind. `std.testing.allocator` captures
  a stack trace on every alloc and free, which under Valgrind made delivery slow enough for
  discovery's timers to outrun it, so a test could time out intermittently. Memcheck also
  now sees these tests' individual allocations, so it reports reads past the end or after
  free. The test that recreates entities also skips the not-alive sample a lapsed lease
  produces instead of comparing it to the data written.

## 2026-11-04

- **"Did not disconnect" test timeouts say what each side knew.** They now print each writer's
  listener and status matched counts, and the process metadata beside integration test logs
  records when each process really exited. This tells a listener that wasn't told, a match
  discovery kept and a peer still shutting down apart.
- **A UDP receive thread that stops now says so.** An unexpected `recvfrom` or `poll` error
  ended a socket's receive thread silently, leaving the socket deaf for the rest of the
  process. It now logs a transport warning with the port and OS error code, and other
  unexpected receive errors are reported once per socket. Receiving behaves as before.
- **Integration-test timeouts name what was and wasn't matched.** On timeout, the
  `cft-reconfigure`, `source-timestamp` and `wait-for-historical-data` apps in all four
  bindings print each local endpoint's matched count. Writers waiting on their listener print
  both the listener's count and the status count, which separates a listener that wasn't told
  from a match discovery never made.

## 2026-11-03

- C++ and Java wrappers of deleted entities are retired. The core reports every entity
  handle it frees, cascading deletes included (`zzdds_handle_retire_observe`, zidl's
  handle-retire hook), and the binding drops the handle's wrapper: its operations return
  `RETCODE_ALREADY_DELETED` without reaching the core, and a new entity at the same address
  gets a new wrapper. Fixes the Java `ignore-entities` test's intermittent
  `IncompatibleClassChangeError` on Windows, where a new `DataWriter` came back as the
  wrapper of a deleted `DataReader`.
- C++ `get_listener()` returns the listener installed on the entity, including one passed
  to `create_*`. `get_listener` retains a registration it hands out to a binding
  (`retain_listener_data`), so a concurrent `set_listener` cannot free it.
- Builds against zidl 0.3.26.

## 2026-11-02

- Listener identity in the C++ and Java bindings: one application listener object is one
  listener to the core wherever it is installed, so on the shared runtime it runs one call
  at a time. Callback structs gain a trailing `listener_identity`, which the core prefers
  over `listener_data`; `DDS::Listener` is `@shared_base` (a C++ virtual base). Needs a
  zidl release with the matching generators.
- C++ listener lifetime: each registration owns a reference to its listener, released
  through `release_listener_data`. A listener replaced or cleared while one of its
  callbacks runs, or passed only to a `create_*` call, no longer has to be kept alive by
  the application.
- The C++ binding compiles and works without RTTI or exceptions (`-fno-rtti
  -fno-exceptions`), and uses RTTI where the compiler provides it. Entity parameters
  convert through a virtual handle accessor instead of `dynamic_cast`. A condition or
  entity the binding did not create now gets an error code (`attach_condition` returns
  `RETCODE_BAD_PARAMETER`) instead of a thrown `std::invalid_argument`. A listener that
  implements a listener interface directly, rather than through the generated
  `FooListenerBase`, is now installed. `test-bindings` also builds the C++ tests with
  `-fno-rtti -fno-exceptions`.
- `integration-tests/run_all.py --strict` finds `bin/zidl.exe` on Windows.
- The ignore and wait-for-historical-data unit tests keep their mock discovery on the heap;
  the factory kept a pointer to a copy that `Harness.init` returned by value.
- When a matched-status listener fires after teardown has begun, the
  delete-contained-entities integration test's session now says whether it fired during
  or after `delete_contained_entities()`, and names the callback, the endpoint's topic
  and the status counts.
- The delete-contained-entities integration test's session waits for both of its readers
  to match the peer's writer before the samples are exchanged. Its ContentFilteredTopic
  reader could match after the plain reader had its samples, and the first match then
  fired its listener during `delete_contained_entities()`, failing the test.

## 2026-11-01

- CI runs the examples and every integration-test scenario on a `-Dshared-runtime` build
  too, on Linux and Windows. The example and integration-test Zig apps take a
  `-Dshared-runtime` option for their own zzdds build, which the runner scripts pass when
  `ZZDDS_SHARED_RUNTIME=1`.
- The wait-for-historical-data subscribers confirm the historical batch by taking it from
  the reader once `wait_for_historical_data()` returns, attaching their listener only
  afterwards. The call promises the samples are in the reader, not that
  `on_data_available` has run, which on the shared runtime happens later.

## 2026-10-31

- `set_qos` on a DataWriter or DataReader announces the change to peers, and a partition
  change on a Publisher or Subscriber announces each of its enabled endpoints again. The
  change is prepared first: when it cannot be, `set_qos` returns
  RETCODE_OUT_OF_RESOURCES and nothing changes. A refreshed endpoint is unmatched from
  the remote endpoints it no longer matches, as a remote refresh is. Peers used to see
  only the QoS and partitions an endpoint had when it was enabled.
- `set_qos` returns RETCODE_IMMUTABLE_POLICY for a change to a DataWriter's or
  DataReader's immutable policies (RELIABILITY, HISTORY, DURABILITY and the others DDS
  marks unchangeable), before `enable()` too, and to an enabled Publisher's or
  Subscriber's PRESENTATION. Such changes used to be accepted and reported by `get_qos`,
  while the endpoint kept the QoS it was created with.
- The discovery plugin interface gains `adopt_*`/`abandon_*`: `prepare_*` for an endpoint
  prepared already holds the replacement until one of them. The participant calls
  `announce_*` for an endpoint again only once the call before has returned.
- A local DataWriter's or DataReader's SEDP announcement and disposal can no longer fail
  once it exists. Discovery reserves what both need when the endpoint is created:
  creation returns nil when it cannot. A failed announcement used to be only logged, and the endpoint never announced;
  a disposal that could not be encoded was dropped.
- An endpoint deleted while its announcement is being written is disposed of once, after
  the announcement. Peers used to be able to see it announced again after its disposal,
  then disposed a second time.
- A matched remote endpoint announced again with QoS or partitions that no longer match a
  local endpoint is unmatched from it (`on_*_matched`, with REQUESTED/OFFERED
  _INCOMPATIBLE_QOS for a QoS mismatch). It used to stay matched.
- The discovery plugin interface's `announce_writer`/`announce_reader` are split into a
  fallible `prepare_*` and an infallible `announce_*(guid)`.
- The shared runtime's readiness backend, and UDP and TCP on it, now run on Windows
  (`-Dshared-runtime`): the backend polls with `WSAPoll` and wakes through a loopback
  socket, sockets on it are nonblocking, and sends take the builder's gather list
  (`WSASendTo`, `WSASend`) instead of UDP flattening it into one buffer.
- The C and C++ enable-defer peers time their premature-match window by a monotonic
  clock rather than by counting sleeps, which on Windows overran it into the enable.

## 2026-10-30

- Re-export the enabled zidl typesupport ABI module for downstream linked-provider
  builds, sharing the exact runtime/ABI instance used by zzdds.

- Add bounded incremental resource construction with owner-scoped, generation-checked
  handles, explicit dependencies, leaf deletion and retryable cleanup. Share topic,
  registration and endpoint construction with whole-graph Instances. Add checked
  provider writes for incremental writers; no XRCE session policy is introduced.

- Build the prebuilt C/C++ library bundles `-Doptimize=ReleaseSafe` on all platforms
  instead of Zig's default Debug, and run the test suite in ReleaseSafe in the release
  workflow. A Debug `zzdds.dll` overflowed the 1 MiB default main-thread stack of an
  MSVC-built consumer inside `zzdds_create_factory()`.
- The bundle's `zzdds-config.cmake` names `bin/zidl.exe` on Windows, so
  `find_package(ZZDDS)` configures there. The release workflow now runs the full
  bundle consume check on Windows: CMake consumer and C/C++ hello_world built with MSVC
  against the relocated bundle, and the hello_world pairs run.
- Run the integration-test scenarios on Windows as well as Linux in CI. Their Zig ports
  (and the stress tests) read arguments through the portable
  `std.process.Args.Iterator.initAllocator`, their C/C++ ports build with MSVC, and the
  runners find `.exe` binaries and CMake's `Debug/` outputs.
- Windows GUID prefixes now come from the system RNG (`ProcessPrng`) instead of a
  fallback PRNG seeded only from the performance counter, and `host_based` GUIDs carry
  the real process ID on Windows instead of 0.

## 2026-10-29

- Add explicit XCDR1/XCDR2 resource endpoint representation, retaining XCDR1
  defaults. Carry selection through generated authoring, profiles, inspection,
  DDS QoS and provider capability checks; no sample conversion is implied.

## 2026-10-28

- Add optional resource provider bindings: explicit per-participant selections,
  pinned preparation, exact Minimal identifiers/capabilities, compiled adapters and
  checked provider writes. Add multi-library startup with artifact hashes and an
  offline validate/plan versus native inspect example. Keep the zidl pin unchanged.

- Pin zidl v0.3.23-zig.0.17.0 and enable the shared runtime configuration reader
  by default, preserving resolver compatibility and allocator contracts. Keep
  `-Dconfig-authoring=false` as an explicit legacy fallback.
- Run resource authoring and configuration qualification against the released
  dependency in the native Debug/ReleaseSafe matrix and Linux ThreadSanitizer job.
  Include the optional frontend in LLVM coverage and Valgrind artifacts.
- A factory whose participant was deleted creates a working participant again
  with the same RTPS discovery plugin. The plugin gave the new participant the
  deleted one's SPDP and SEDP state instead of fresh state: the earlier
  announcement, built-in writers and readers were leaked and its peers kept.
- A discovery plugin serves one participant at a time: creating a second
  participant while another uses the factory's plugin now fails, instead of
  taking over the running participant's discovery, and deleting a participant
  whose discovery never started no longer stops another's.
- A participant whose `enable()` fails after its discovery started now stops
  what started, so `enable()` can be called again.

## 2026-10-27

- Add a development-only runtime configuration adapter (`-Dconfig-authoring=true`)
  preserving existing resolver policies, with strict diagnostic companions and
  conditional `_setting` support. Keep the released zidl pin and default path.

- Extend the existing TOML parser with located records/arrays, quoted names, strict
  duplicates and owned failure cleanup. Preserve its legacy accessor API.
- Add experimental resource authoring with generated presence-aware records,
  single-base writer/reader QoS profiles and provenance into concrete builder plans.
  Development requires the coordinated zidl changes via an explicit local-source
  override; the released dependency pin remains unchanged.

## 2026-10-26

- Recover endpoint discovery after a participant is lost and rediscovered. A
  lost participant's SEDP and WLP built-in proxies are now dropped with it, so
  its endpoint announcements are delivered again when it returns; before, they
  counted as already received and its endpoints stayed unmatched.
- A liveness probe that times out no longer drops the peer's SEDP built-in
  proxy itself: SPDP decides whether the participant is lost. A peer that
  re-announced meanwhile kept its participant but lost that proxy, so endpoints
  created later on this side never reached it.
- Report each participant's discovery and loss to DCPS and SEDP in the order
  they happened, so a loss reported late cannot undo the rediscovery after it.
- A reader's ACKNACK count no longer restarts when a writer is matched again.
  A writer ignores counts no higher than the last one it acted on, so after a
  rematch that only this side saw, the writer ignored the reader until its
  count climbed back past the old one, which could take hours.
- Add opt-in experimental programmatic resource plans and whole-graph construction
  with static type bindings, bounded validation, reentrant cancellation and retryable
  cleanup. Includes generated-type writer/reader acceptance fixtures and native CI;
  configuration frontends, provider libraries and XRCE integration remain follow-ons.

## 2026-10-24

- Run TCP user data on the shared runtime (`-Dshared-runtime`, POSIX). A participant
  with TCP enabled no longer fails creation there: its listen socket and connections
  are sources of the runtime's readiness backend, so `drive()` alone runs a reliable
  pair over TCP with no thread started by zzdds, and hosted workers service the
  connections in place of an accept thread and a thread per connection. Dials and sends
  never block there, and a writer whose connection fills resumes once it drains. TCP
  sends now take the message builder's gather list without flattening it, in every
  build.

## 2026-10-23

- Free a UDP socket or TCP connection that closes once nothing uses it, rather than
  keeping it until its transport closes, so a long-running process no longer grows with
  interface changes or reconnecting TCP peers. A channel naming a freed socket or
  connection still fails with `ChannelClosed`, also after its slot is reused.

## 2026-10-22

- Keep a writer operation reference across typesupport validation and hashing;
  concurrent deletion now leaves the in-flight write safe to return AlreadyDeleted.
- Preserve legacy RTPS endpoint kinds for registrations that omit keyedness,
  including the pinned dds-rtps adapter. Use explicit generated keyedness in the
  handwritten Zig examples, and retain descriptor-based kinds for loaded providers.
- Quiesce allocator-injection test fixtures before replacing their allocator and
  distinguish generation retirement from OS image residency in the macOS checks.

- Pin zidl v0.3.22-zig.0.17.0 and use its released generator and ABI helpers with
  `-Dtypesupport-library=true`. Native qualification no longer needs a separate
  zidl checkout; explicit local overrides remain available for development.
- Collect coverage from the LLVM test builds using stock elfutils, and fail CI
  on collector errors or empty reports instead of uploading partial results.
- **History a lost writer never delivered is now reported in SAMPLE_LOST.** When a
  TRANSIENT_LOCAL writer (or its participant) went away before a late-joining reader
  had all of its history, `wait_for_historical_data` returned OK, since that history can
  no longer arrive, but nothing recorded the shortfall. The samples its first HEARTBEAT
  announced and the reader never received, including any held back behind a missing
  one, are now added to the reader's SAMPLE_LOST status, as they already are when a
  writer reports history it no longer has. A writer lost before its first HEARTBEAT
  reaches the reader still reports nothing, since the reader never learned how much
  history it had.

## 2026-10-20

- Add opt-in experimental typesupport library loading, explicit export selection,
  immutable participant registration and reference-counted generation retirement.
  Existing readers retain their provider through deferred teardown; candidate
  replacement affects future selections. Include checked sample/key processing for
  complete DATA, reassembly and prematch input, and validated registered writes.
  See `docs/typesupport-libraries.md` for opt-in usage and limits.
- Add a runnable two-library inspection/pub/sub example with separate-process UDP
  checks and an optional independent Fast DDS subscriber. Derive registered
  writer/reader RTPS entity kinds from type keyedness, so keyless topics match
  peers that enforce the endpoint kind.
- Separate provider ownership from OS loading, add macOS/Windows backends and a
  static-only build option. Require absolute artifact paths and restrict Windows
  DLL dependency search. Add linked-provider C ABI, allocation-failure and native
  unload checks plus a native platform qualification workflow. Non-Linux
  native qualification remains pending. Build IDL generators for the build host
  when cross-compiling DDS.
- Fix C-ABI typesupport adapter cleanup on registration allocation failure: the
  participant already consumes the adapter, so the shim must not destroy it again.
  Run legacy typesupport cleanup outside the participant lock.
- **A RELIABLE write blocked on RESOURCE_LIMITS can now succeed, and blocks for
  `max_blocking_time`.** A writer never dropped acknowledged samples from its history, so a
  RELIABLE KEEP_ALL writer that reached `max_samples` stayed full: each later write polled
  for a fixed 10 s and returned TIMEOUT however quickly its readers acknowledged. A RELIABLE
  VOLATILE writer now drops a sample once every matched reliable reader has acknowledged it
  (a TRANSIENT_LOCAL writer keeps its history for readers that match later, and a
  BEST_EFFORT writer is unchanged). A write that finds the history full waits, without
  polling, for acknowledgments to free space, for up to `reliability.max_blocking_time`,
  then returns TIMEOUT. A Publisher's default DataWriter QoS now has the DDS default
  `max_blocking_time` of 100 ms (it was 0, which the write ignored). Code that builds a
  `DataWriterQos` from scratch gets 0: such a write fails at once when the history is full.

## 2026-10-18

- **Deleting an endpoint while it is being announced no longer reads freed memory.**
  `enable` on a disabled DataWriter or DataReader captured its SEDP announcement under the
  participant's lock and wrote it after releasing it, still reading the endpoint's QoS,
  partition and topic storage. A `delete_datawriter`/`delete_datareader` in between freed
  that storage, and its disposal could reach peers before the announcement, leaving them
  with a deleted endpoint they took for alive. The announcement now has its own copy, and
  one overtaken by a deletion is followed by another disposal. An endpoint also joins its
  Publisher or Subscriber before it is announced, so a matched callback raised during
  creation gets an endpoint `lookup_datawriter`/`delete_datawriter` can find; if that
  callback deletes it, creation returns nil rather than the freed endpoint. Only the
  `enable` call that enables an endpoint announces it. In-process discovery
  (`DirectDiscovery`) now keeps its own copy of the announcements it stores rather than
  the caller's, and each announcement works from copies of the peers' endpoints, so a
  retraction meanwhile cannot free what it is reporting.
- **Fixed an intermittent "only 9/10 historical samples" failure in the catchup example.**
  Each subscriber counted the samples its listener had taken as soon as
  `wait_for_historical_data` returned, but that call waits for the samples to reach the
  reader, not for a listener to take them. The subscribers now take the historical batch
  themselves after the call returns, then attach the listener for the live batch.
- **DATA_AVAILABLE now resets as DDS specifies.** A reader's DATA_AVAILABLE status stayed
  set until a read or take left its cache empty, and `on_data_available` never reset it.
  So a StatusCondition on DATA_AVAILABLE stayed triggered while samples remained, and one
  whose application read without taking woke immediately on every wait. Every read and
  take variant now resets it, and `on_data_available` claims it before running, as the
  other statuses are claimed: a change during the callback stays pending, and a callback
  whose change a read or take already consumed doesn't run (including from
  `Subscriber::notify_datareaders`, which no longer calls readers with nothing new). An
  application that takes only part of what is available and waits on DATA_AVAILABLE again
  now waits for new data; it should wait on a ReadCondition instead
  (`docs/design/concurrency/listeners.md#reader-data-available-reset`).

## 2026-10-17

- **A remote endpoint lost while its match was being made is no longer matched.**
  Discovery decided a match under the participant's lock and added the proxy after
  releasing it, so the same remote endpoint's loss, or a newer announcement of it, could
  come first. The match then went ahead anyway: a reader kept a proxy (and per-writer
  state) for a writer already gone, or a writer for a reader already gone, and an older
  announcement could overwrite a newer one's ownership strength, lifespan or liveliness
  lease. A writer lost that way was also marked as matched for the pre-match hold, so if it
  came back, what it sent before being matched again was not held for the readers that then
  matched it. Each announcement of a remote endpoint now gets a discovery generation, and
  its matches are installed only while that generation is current; a loss withdraws it
  (`docs/design/concurrency/architecture.md#remote-endpoint-match-and-loss`). A reader's
  per-writer state, and both sides' matched status, now change in the same step as the
  proxy, so `current_count` follows the proxies exactly. `on_liveliness_changed` now fires
  when a live writer is unmatched.
- **A plain status change can no longer be lost while its listener runs.** DataReader and
  DataWriter status listeners (`on_subscription_matched`, `on_publication_matched`,
  `on_requested_incompatible_qos`, `on_offered_incompatible_qos`, `on_sample_lost`,
  `on_sample_rejected`, `on_liveliness_changed`, `on_liveliness_lost`,
  `on_requested_deadline_missed`, `on_offered_deadline_missed`, whichever level of the
  listener chain handles them) reset the status's change counts and changed flag after the
  callback returned. A change that arrived during the callback was therefore lost: no
  getter, StatusCondition or later callback ever saw it. The status is now taken and reset
  together, before the callback runs, as DDS 1.4 §2.2.4.2.1 specifies. A change during the
  callback stays pending, so the `*_change` fields are exact. A getter called inside the
  callback now sees the status already reset, and a StatusCondition is no longer briefly
  triggered by a status a listener takes.

## 2026-10-13

- **GROUP End Coherent Set markers never carry `PID_COHERENT_SET`.** Readers of one other
  implementation, which rejects a DATA with neither payload nor inline QoS, get end markers
  with `PID_COHERENT_SET = SEQUENCENUMBER_UNKNOWN` (RTPS 2.5 §9.6.4.2 Table 9.22, Example
  2). They now get it only on TOPIC/INSTANCE-scope markers: a GROUP marker always carries
  the §8.7.6 group parameters, and that reader accepts it without `PID_COHERENT_SET`.
- **CI: known interop failures don't fail the vendor-interop jobs.**
  `.github/interop-known-failures.toml` lists dds-rtps tests by vendor, direction and
  reason; `scripts/check_interop_results.py` reports a listed failure as a warning and in
  the job summary instead of failing the job, unless its output shows a sanitizer report
  or a crash, and flags a listed test that passed so the entry can be removed. The first
  entry is the four GROUP-publisher, GROUP-subscriber `CoherentSets` tests with zzdds
  publishing to one other implementation, whose subscriber delivers nothing from the
  RTPS 2.5 form (see `docs/implementation_status.md`).

## 2026-10-12

- **Data that arrives before its writer is matched is held once per participant, and
  only until discovery settles that writer.** Each reliable reader used to keep its own
  copies of data from writers it had not matched. That was up to 64 samples from each of
  32 writers, with no limit on partly reassembled samples and no expiry. Data sent to
  every reader, as multicast data is, includes writers on other topics, and stayed in
  every reader until the reader was deleted. Now the participant holds one copy for all
  its readers, and only from writers discovery has not yet announced and matched against
  them. Each reader that then matches the writer takes the data, in sequence-number
  order, ahead of anything the writer sends next; best-effort readers now get it too.
  - **When it is dropped:** once discovery has matched the writer against every local
    reader, when the writer or its participant is lost, or one lease duration of the
    writer's participant after it arrived. While that participant is undiscovered, this
    participant's lease is used. Either way it is at most 5 minutes.
  - **Bounds:** 16 MiB, 256 writers, and 64 samples plus 8 partly reassembled samples per
    writer.
  - **Built-in discovery readers no longer hold it:** a discovery announcement that
    arrives before its sender's participant is discovered is dropped, and a reliable
    discovery reader gets it by repair once matched.
- **GROUP coherent sets carry `PID_GROUP_COHERENT_SET` to every reader.** Since
  2026-10-09, readers from two other implementations got GROUP sets without it, picked by
  vendor id, because their subscribers delivered nothing from sets carrying it. RTPS 2.5
  §8.7.6 requires it on every sample and End Coherent Set marker of a group set, so zzdds
  now sends it to them too. Those subscribers deliver nothing from zzdds GROUP sets again;
  before, they took each writer's part as its own set, and a group set could be split
  across two reads.

## 2026-10-10

- **A reliable writer resends only the sequence numbers an ACKNACK requests.** A
  non-final ACKNACK used to make it resend every cached sample and end marker from the
  ACKNACK's base up, whether the reader had asked for them or not. Against a reader that
  kept asking for an SN it would never accept, that meant resending the whole history
  on every ACKNACK. An ACKNACK requests exactly the SNs in its bitmap; a non-final one
  that requests none now draws a HEARTBEAT (capped at the history floor while a
  `TRANSIENT_LOCAL` reader's live data is held back), and the reader NACKs what it lacks
  from that.
- **A `BEST_EFFORT` DataReader never delivers a sample out of order, and sends no
  ACKNACKs.** It used to drop only exact duplicates, so a sample older than one it had
  already delivered was still delivered. It now drops any sample at or below the highest
  sequence number it has received from that writer (RTPS 2.5 §8.4.12.1.4). It also used
  to send one ACKNACK on matching, which made a `TRANSIENT_LOCAL` writer replay its
  history a second time; a best-effort reader sends none (§8.4.2.3), and a writer ignores
  any that arrive. To keep that history from being dropped as out of order, a
  `TRANSIENT_LOCAL` writer now sends a newly matched best-effort reader its history in
  sequence-number order, holding live samples to that reader until the history has gone
  out. A best-effort reader that matches the writer after the writer has sent its history
  no longer gets a second chance at it, but gets what arrived before the match (see
  2026-10-12).

## 2026-10-09

- **A DataReader that matches while a coherent set is being written gets that set
  whole.** The set isn't published until `end_coherent_changes`, after the match, but a
  zzdds writer treated it as already written:
  - A `TRANSIENT_LOCAL` reader was held back as though the set were history, so the
    set's samples, end marker and HEARTBEAT skipped it, and its NACKs for the set were
    refused. The set reached it only through the periodic HEARTBEAT, two sets per burst:
    the late topic ran a set behind (the intermittent dds-rtps `Test_CoherentSets_21`
    failure with zzdds publishing). A reader is now held back only for samples already
    sent, and is sent the set-end HEARTBEAT even while held back.
  - A `VOLATILE` reader started at the writer's next sequence number, inside the set,
    and then received the set's samples below that start. It now starts at the set's
    first sample.
  - HEARTBEATs answering an ACKNACK no longer announce an open set's samples. A reader
    NACKed them, the writer refused, and each NACK drew the same HEARTBEAT until the set
    ended.

## 2026-10-07

- **Exclusive ownership no longer switches to a weaker writer right after matching.** A
  DataReader with `EXCLUSIVE` ownership recorded a writer's strength only after the
  writer's samples could already arrive, and kept the owner's strength from when it
  claimed an instance. A stronger writer whose first sample came first claimed the
  instance at strength 0, lost it to a weaker writer, then took it back, so the reader
  delivered samples from both (the intermittent dds-rtps `Test_Ownership_3` failure). The
  strength (and lifespan) is now recorded before the writer's samples can arrive, and the
  owner's current strength is used when comparing.

Coherent sets now follow RTPS 2.5 §8.7.6 end to end.

- **A HEARTBEAT no longer ends a coherent set.** With `coherent_access`, a zzdds
  subscriber committed a writer's in-progress coherent set whenever a HEARTBEAT said it
  had every sample written so far, until that writer's first end-of-set marker. Writers
  that send each sample as it is written (zzdds's own writer holds a set until it ends)
  send HEARTBEATs in the middle of a set, so the first sets from them were split across
  `begin_access`/`end_access` cycles; in GROUP scope that could also leave one reader a
  set behind the others. A set now ends only as RTPS 2.5 §9.6.4.2 defines: an end-of-set
  DATA, a sample of another set, or a sample without `PID_COHERENT_SET`. This was the
  cause of most `Test_CoherentSets_10`–`12` interop failures with zzdds as the subscriber.
- **Incomplete coherent sets are discarded.** A subscriber now checks that every sequence
  number from a set's first sample up to the change that ends it arrived, and discards the
  set otherwise, as §8.7.6 requires. That includes the partial set a reader receives when
  it matches in the middle of one, which used to be delivered. A sample the reader drops
  itself (ownership, time or content filter, resource limits) still counts as arrived.
- **End-of-set markers are kept and sent again.** When a reader NACKed a set's end
  marker, the writer GAPed it, and it announced that GAP with every set, so a reader that
  missed the marker could not tell whether the set was complete. Writers now keep each
  marker until its set's samples are gone from the writer's cache and every reliable
  reader acknowledged it, resend it on NACK, and include it in history replay. Best-effort
  history replay also left out the samples' coherent-set inline QoS, best-effort readers
  ignored end markers, and a fragmented sample lost its coherent-set inline QoS on
  reassembly; all three are fixed.
- **GROUP coherent sets use the RTPS 2.5 wire format.** `PID_GROUP_COHERENT_SET` and
  `PID_GROUP_SEQ_NUM` are sent as `0x0063` and `0x0064` again. Since 2026-06-20 they had
  been sent as `0x0039` and `0x0038`, values RTPS 2.5 does not define, so other
  implementations ignored zzdds's and zzdds ignored theirs. Every sample of a group set now
  carries the set's id (the group sequence number of its first sample, where zzdds used
  to send the last one on the last sample only) and `PID_WRITER_GROUP_INFO`. Every writer
  of the publisher, including one that wrote nothing in the set, ends it with an End
  Coherent Set marker. zzdds v0.3.6 and earlier don't read the new ids and keep pairing
  sets by position. Subscribers from two other implementations were observed to deliver
  nothing at all from GROUP sets carrying `PID_GROUP_COHERENT_SET` that end with these
  markers; readers from those vendors got the sets without it, as each writer's own
  coherent set, which is how they handled zzdds sets before (removed 2026-10-12).
- **GROUP-scope subscribers assemble group sets by id.** `begin_access` used to pair each
  reader's oldest coherent set, so a reader that matched later than its siblings stayed a
  set out of step with them. It now exposes a publisher's group set once every one of its
  writers matched to the subscriber is done with that set, and discards the whole set if
  any part is incomplete. A part still arriving holds its set back however long it
  takes. Sets from writers that send no group set id are still paired by
  position.

## 2026-10-05

- **ContentFilteredTopic filter expressions can be changed in place.** New zzdds extension
  `zzdds::ContentFilteredTopic::set_filter_expression(expression, parameters)`; DDS only
  allows changing a CFT's parameters. Readers on the topic keep their matches, history and
  reliable readiness; the new filter applies to samples received afterwards. A malformed
  expression returns BAD_PARAMETER and leaves the filter unchanged. Available in every
  binding: C via `DDS_ContentFilteredTopic_as_zzdds_ContentFilteredTopic`, C++ by
  `dynamic_pointer_cast` to `zzdds::ContentFilteredTopicImpl`, Java via
  `ZzddsRuntime.asZzddsContentFilteredTopic`, and Zig via
  `zzdds.asZzddsContentFilteredTopic`.
- **Listeners no longer run while zzdds holds one of its own locks.** A listener that
  called back into its entity, its parent or its participant could deadlock. Affected:
  - `on_data_available`, `on_sample_rejected`, `on_sample_lost` and
    `on_liveliness_changed`, raised while the participant's lock and the protocol reader's
    lock were held during message processing (DATA, DATA_FRAG, GAP, HEARTBEAT) or while a
    newly matched writer's buffered samples were delivered;
  - `on_reliable_reader_ready`, raised from ACKNACK processing under the participant's
    lock;
  - `on_requested_incompatible_qos` and `on_offered_incompatible_qos`, raised during
    discovery under the participant's lock;
  - `on_publication_matched` for a remote reader that went away, raised under the
    participant's lock;
  - `on_data_available` raised by `Subscriber::notify_datareaders`, under the
    subscriber's lock;
  - discovery and liveliness callbacks driven by the built-in SEDP and WLP readers, which
    ran under those readers' locks.

  Each is now collected under the lock and raised after it is released, in the same
  order as before. Releasing a listener's data during `delete_contained_entities` can
  still run under the parent's lock; see the roadmap.
- **Fixed a possible use-after-free when deleting a DataReader.** Deleting a reader
  could free it while the receive thread was still delivering to it (data,
  sample-lost, heartbeat or end-of-coherent-set callbacks). The protocol reader now
  keeps its DataReader alive until it is torn down itself, as it already did for the
  reliable-readiness callback.
- **Fixed memory leaks in the filter-expression parser.** A malformed expression that
  failed after a complete operand (e.g. `x = 1 AND`), or running out of memory while
  parsing, leaked the part of the expression already parsed. Affected
  `create_contentfilteredtopic` and QueryCondition creation.

## 2026-10-03

- **Fixed a writer or reader that could stay at zero matches.** `create_datawriter` and
  `create_datareader` add the new endpoint to the participant before registering its
  matched-status callback, then announce it, which is where it is matched. A remote
  endpoint discovered in that window was matched without the callback, so the
  announce's match was a repeat and the matched status (and `on_publication_matched` /
  `on_subscription_matched`) never counted it. Exposed by the 2026-10-02 change that
  reports only new matches; before it, the repeat counted. Discovery now skips an
  endpoint until its callback is registered, leaving the match to the announce. Seen as
  an intermittent `rmw_service_server_is_available` timeout in rmw_zzdds's conformance
  tests: the client's request writer never counted the service's request reader.
- **A sample's publisher GUID resolves as soon as the sample can be taken.** A RELIABLE
  reader buffers DATA that arrives before it has matched the writer, and adding the
  match delivers it before the writer-matched callback that recorded the writer's GUID,
  so `get_matched_publication_rtps_guid` for that sample's `publication_handle` could
  return NO_DATA. The reader now records the GUID when each sample arrives. Seen as an
  intermittent "failed to resolve the publisher RTPS GUID" in rmw_zzdds's
  `take_sequence` conformance test.

## 2026-10-02

- **zidl pinned to v0.3.20.** Generated C++ and Java now accept an imported file's
  subtypes wherever an operation takes a base entity type from that file, which the new
  extension operations below need: `create_datareader_ex` takes a `DDS::TopicDescription`,
  and passing a `ContentFilteredTopic` or `Topic` crashed the Java binding before this fix.
- **Extended listeners can be installed at creation.** New zzdds extension operations
  `zzdds::Publisher::create_datawriter_ex` and `zzdds::Subscriber::create_datareader_ex`
  take a `DataWriterListenerEx` / `DataReaderListenerEx` and a mask. A remote endpoint
  discovered earlier matches inside entity creation, so an extended listener installed
  afterwards with `set_listener_ex` could miss `on_publication_matched` /
  `on_subscription_matched` and the reliable-ready callbacks. Available in every binding:
  C via the new `DDS_Publisher_as_zzdds_Publisher` / `DDS_Subscriber_as_zzdds_Subscriber`
  upcasts, C++ by `dynamic_pointer_cast` to `zzdds::PublisherImpl` /
  `zzdds::SubscriberImpl`, Java via `ZzddsRuntime.asZzddsPublisher` / `asZzddsSubscriber`,
  and Zig via `zzdds.asZzddsPublisher` / `asZzddsSubscriber`.
- **C++: extended-listener callbacks receive the application's own entity object.** The
  `DataWriterListenerEx` / `DataReaderListenerEx` bridges wrapped the writer or reader in a
  plain `DDS::DataWriterImpl` / `DDS::DataReaderImpl`, replacing the cached wrapper, so
  the callback's entity was a different object from the one the application held and did
  not upcast to `zzdds::DataWriterImpl` / `zzdds::DataReaderImpl`. All generated C++ now
  uses zzdds's wrapper classes, which publishers and subscribers also get, so they upcast
  to `zzdds::PublisherImpl` / `zzdds::SubscriberImpl`.
- **Matched statuses are no longer double-counted.** When the participant re-reported a
  writer/reader pair (direct discovery replays readers on each writer announcement; SEDP
  re-delivers on updates), `total_count` and `current_count` in
  `PublicationMatchedStatus` / `SubscriptionMatchedStatus` grew again and the matched
  callback fired again. A match is now reported only when the RTPS layer adds a new
  proxy for the remote endpoint; a repeated report just refreshes the existing proxy. A
  match whose proxy could not be added is no longer reported either; previously its count
  never came back down.
- **Fixed intermittent "never matched" failures in examples and integration tests.** The
  apps created writers and readers without a listener and installed it afterwards, losing
  the matched callback whenever discovery finished first. Every app now passes its
  listener at creation, using the new extension operations where it needs the
  reliable-ready callbacks.

## 2026-10-01

- **zidl pinned to v0.3.19: XCDR2 encoding fixes for user types.** Generated code now
  writes the XCDR2 collection DHEADER before sequences, arrays and maps of non-primitive
  elements (strings, enums, bitmasks, structs, unions), as the XTypes specification and
  other implementations require; earlier output omitted it, so such members did not
  interoperate under XCDR2. Also from this release: nested sequences and sequences of
  array typedefs generate correctly in every binding, `@appendable`/`@mutable` top-level
  types use the D_CDR2/PL_CDR2 representation identifiers, EMHEADER length codes 5-7 are
  decoded, and minimal TypeObject hashes match other implementations. XCDR1 encodings and
  types without such members are unchanged.
  **C++ API change:** generated typed-reader condition methods (`read_w_condition`,
  `take_w_condition`, `*_next_instance_w_condition`) now take
  `std::shared_ptr<DDS::ReadCondition>` instead of a raw C `DDS_ReadCondition` handle; a
  `QueryCondition` passes directly. The C++ waitset example is updated accordingly.
- **Concurrency and discovery-broker specifications.** Contracts under
  `docs/design/concurrency/` and `docs/design/broker/`, indexed by
  `docs/design/concurrency-broker-status.md`, with the draft broker schema, independent
  wire vectors and a generated-codec probe checked by `zig build test-design-models` in a
  new `design-validation` CI job. Design only; nothing is implemented yet.

## 2026-09-30

- **SPDP carries and enforces the participant's domain ID.** Every SPDP announcement
  now includes `PID_DOMAIN_ID` (0x000f). Received SPDP that names a different domain is
  dropped before its locators are learned, so it neither discovers a participant nor
  refreshes an existing participant's lease. This matters wherever
  port mapping alone doesn't keep domains apart: a shared TCP or unicast locator, or
  colliding port mappings. SPDP without the PID is treated as belonging to the
  receiver's domain, as the spec requires, so peers that omit it still interoperate.

## 2026-09-25

- **Full four-language example mesh on Windows.** All nine mesh runners support
  Windows executable names and CMake's Debug output directory. Zig examples use
  portable argument handling, and the shape example uses portable output and
  platform-specific console handling. Shape tests no longer depend on `stdbuf`
  or terminate subscribers after a fixed number of discovery polls. Windows CI
  now runs the strict examples suite, excluding only optional OpenCV explicitly.
  Native Windows validation passed all 88 mesh pairs and all four shape filters.
- **Windows socket cleanup and Java/JNI restored.** UDP and TCP now close Winsock
  sockets with `closesocket`, rather than the CRT's `close`. The latter could
  leak sockets or terminate the host through its invalid-parameter handler:
  native debugging reproduced both the custom-allocator cross-binding failure
  (`0xC0000409`, reason 5) and Java's silent exit code 9 on this path. Regression
  tests verify that closing each transport's socket releases its bound port.
  Windows Java binding smoke tests are enabled in CI and release validation.
- Java example scripts select `zidl.exe` and the JNI DLL's `bin/` directory on
  Windows, and reserve sufficient Java thread stack space for native config parsing.
  Removed temporary config/custom-allocator checkpoints and shortened repeated
  CMake stack-size investigation comments.

## 2026-09-16

- **`userDataOnReceive` also listens on the metatraffic unicast port, fixing a
  zzdds-as-publisher regression against hdds (Durability/OrderedAccess, ACKNACK-gated
  tests).** Found via the `zz-iot/dds-rtps` interop matrix (0.2.0 vs. 0.3.1 comparison,
  2026-09-15): a writer/reader with no explicit SEDP locator inherits the participant's
  `default_unicast_locator`, distinct from `metatraffic_unicast_locator` per RTPS §8.5.4 —
  zzdds correctly advertises both as separate ports (confirmed on the wire), but hdds's
  reader unconditionally routes ACKNACK/HEARTBEAT/GAP to `metatraffic_unicast_locator`
  regardless of entity kind (confirmed directly against hdds's own source,
  `hdds-team/hdds:crates/hdds/src/dds/reader/heartbeat.rs`'s `resolve_metatraffic_dest`,
  tagged `v219` — added to work around an unrelated FastDDS quirk, applied too broadly).
  `src/discovery/sedp.zig`'s `onReceive`, the sole listener on the metatraffic port, only
  recognizes builtin SPDP/SEDP/WLP entities, so the misdirected traffic was silently
  dropped — the writer's `suppress_live_data` durability-replay gate only ever clears
  inside `handleAckNack`, which was never reached, so no live data was ever sent.
  - Fix: `participant.zig`'s `start()` now also registers `userDataOnReceive` on the
    metatraffic port (when it's a genuinely different port from the dedicated data-listen
    port), as a second fan-out handler via `Transport.listen()`'s existing
    reuse-`PortEntry`-via-`addHandler` path. `sedp.zig` is untouched — SEDP still only
    knows about builtin entities, `userDataOnReceive` still only knows about
    `active_writers`/`active_readers`; the two dispatchers stay fully decoupled, they just
    both now see metatraffic-port traffic.
  - Corrected two comments asserting the wrong reason WLP shares SEDP's listener instead
    of opening its own (`src/discovery/wlp.zig`, `docs/roadmap.md`) — `vtListen`'s
    reuse-existing-`PortEntry` path has existed since the initial commit; it was never a
    transport limitation.
  - `hdds` promoted into `ci.yml`'s gated default vendor matrix so a regression on either
    side gets caught automatically going forward.
  - Verified against the actual regression set (`Test_Durability_{5,9,10,13,14,15,17}`,
    `Test_OrderedAccess_{11..17}`, all previously failing 100% reproducibly against hdds,
    now passing) plus zzdds-self, connext, and coredx sanity checks (no change in
    behavior — the new listener only ever matters for a peer that sends to the wrong
    port).
  - Longer-term direction (not this change): `docs/design/rtps-submessage-routing.md`
    proposes routing decoded submessages by entity ID instead of registering more
    listeners — would make this whole class of "peer sent to an unexpected port" issue
    structurally impossible, at the cost of a real `ReceiveHandler` contract change.
    Deliberately deferred; not scheduled.

## 2026-09-14

- **`resolveKeyHash`'s fallback now dispatches on change kind, not one shared function for
  both ALIVE and DISPOSE/UNREGISTER.** Found via the `instance` stress scenario
  (`stress-tests/README.md`): a non-zzdds peer that omits the inline `PID_KEY_HASH` sends a
  *complete* payload for an ALIVE change but a *key-only* one for DISPOSE/UNREGISTER (RTPS
  §8.7.9's K-flag convention) — calling the same reconstruction function for both misreads
  one of the two shapes. This depends on zidl splitting `computeKeyHashFromCdr` into a
  full-payload-safe default and a `computeKeyHashFromCdrKeyOnly` sibling (zidl PR, same
  date) — the unsuffixed name changing meaning is a drop-in swap for the ALIVE case (no
  zzdds source change needed there), but the DISPOSE/UNREGISTER case needs its own callback.
  - `TypeSupport` gained an optional `compute_key_hash_key_only` field alongside the
    existing `compute_key_hash` (now documented as the ALIVE/full-payload one).
    `ActiveReader` gained a matching `key_hash_only_fn`, set alongside `key_hash_fn` at
    reader-creation and TypeSupport-replacement-refresh time.
  - `resolveKeyHash` now takes the change's `kind` (already in scope at all three call
    sites) and picks `key_hash_fn` for `.alive`, `key_hash_only_fn` otherwise. When a
    registration leaves the new field unset, it falls back to `zeroes([16]u8)` rather than
    risk calling the ALIVE-shaped function on a key-only payload — a known incomplete
    instance handle for that registration instead of a confidently wrong one.
  - The C-ABI surface the C/C++/Java bindings register through
    (`zzdds_register_type_support`/`_ctx`) now also carries the key-only function pointer —
    see the entry directly below. Every one of zzdds's own `examples/`/`stress-tests/`
    registrations passes it.
  - Regression: `test/dcps/type_support_test.zig` — two new tests, one proving the kind-based
    dispatch (distinct constant-hash functions per kind, asserted via resulting instance
    handles), one proving the zero-hash fallback when `compute_key_hash_key_only` is
    unregistered. Both verified to actually fail against the pre-fix dispatch (reverted
    locally and re-run) before landing.
  - zidl pin → `v0.3.17-zig.0.16.0` (`build.zig.zon`), the tagged release containing the
    `computeKeyHashFromCdr` split (zidl PR #52). Developed and verified against a `.path`
    override of the unreleased branch; re-verified against the real tag once it landed.

- **`zzdds_register_type_support`/`_ctx` (the C-ABI TypeSupport registration surface the
  C/C++/Java bindings all funnel through) gained a `compute_key_hash_key_only_fn`
  parameter**, closing the gap the entry above left open. Both entry points now take it as
  a new argument (inserted right after `compute_key_hash_fn`) and thread it into the new
  `TypeSupport.compute_key_hash_key_only` field via `c_abi/typesupport.zig`'s two adapters
  (`CTypeSupportAdapter`/`CtxTypeSupportAdapter`), each gaining a matching
  `computeKeyHashKeyOnly` method. `include/zzdds_c.h` updated to match.
  - **zidl side**: the C and C++ backends' generated `{Type}TypeSupport_register(...)`
    wrapper now passes `{Type}_compute_key_hash_from_cdr_key_only` too — a C++ consumer
    (which always goes through that generated wrapper) needed no source change at all.
  - **Java/JNI**: `zzdds_java_runtime.c`'s `registerTypeSupport` now also resolves
    `computeKeyHashFromCdrKeyOnly` via `GetStaticMethodID` (optional — cleared like
    `getFieldFromCdr`'s lookup if the class predates this contract) and wires a new
    `zzdds_java_compute_key_hash_key_only_ctx` trampoline. Java examples needed no source
    change either (reflection-based).
  - **C examples**: unlike C++ (which always calls the generated
    `{Type}TypeSupport::register_type(dp)` wrapper), every one of these called
    `zzdds_register_type_support` directly, naming the generated key-hash/get-field
    functions explicitly — an unexplained asymmetry with no documented rationale, and
    exactly the fragility that made this a mandatory 19-file fix instead of a no-op. Fixed
    at the root instead of just patched: all 19 call sites across `examples/c/*/src/*.c`
    now call the generated `{Type}TypeSupport_register(dp, type_name)` wrapper too (which
    the C backend already generated, unused, alongside C++'s), matching C++'s pattern and
    insulating the examples from any future C-ABI signature change the way C++ already was.
  - **Native Zig registrations**: `examples/zig/*/{publisher,subscriber}.zig` (15 files) and
    `stress-tests/zig/{entity_lifecycle_stress,lifecycle_churn}/main.zig` (7 call sites)
    now all pass `.compute_key_hash_key_only = {Type}.computeKeyHashFromCdrKeyOnly` too.
  - Regression: `test/c_abi/typesupport_test.zig` — new tests for both entry points proving
    `compute_key_hash_key_only_fn` is wired to a real, independently-callable second slot
    (not aliased to `compute_key_hash_fn`) and that a `NULL` value falls back to a zero hash
    rather than leaving the field genuinely unset (it's the same "always wire the adapter
    method, let the method check its own null" pattern the pre-existing, required
    `compute_key_hash_fn` slot already used).
  - Verified end to end against the real generated+compiled artifacts, not just unit tests,
    re-run after the C-examples wrapper switch above: `examples/c/hello_world`,
    `custom-allocator`, and `discovery` all built via CMake against a real
    `zig build install` tree, `hello_world` actually run (publisher/subscriber exchanged all
    10 samples); every `examples/zig/*` and `stress-tests/zig/*` binary built standalone;
    `lifecycle_churn --scenario instance` run for real (`SUMMARY: OK`); TSan clean.

## 2026-09-13

- **SPDP discovery codec is now zidl-generated too**, completing the SEDP swap
  (2026-09-10): `SPDPdiscoveredParticipantData` goes through the same generated
  `idl/rtps_discovery.idl` codec (`--zig-pl-cdr`, `@pl_retain_unknown` — every
  unrecognised PID round-trips losslessly), closing the last gap toward lossless
  discovery retention for a future broker relay. The hand-rolled `spdp.zig`
  encoder/parser are gone.
- **New `discovery/wire_codec.zig`** — GUID <-> wire-byte conversion, PL_CDR framing, and
  `Locator_t` sequence conversion in both directions, factored out of `sedp.zig` (which
  had its own private copies) so SPDP and SEDP share one implementation.
- `SPDPdiscoveredParticipantData.participantGuid` / `.leaseDuration` are now `@optional`
  in the IDL, purely for the decode side (a peer may omit either PID); decode falls back
  to the RTPS message header's `guid_prefix` and a 10s lease default, matching the
  pre-codec parser exactly. zzdds's own encoder always fills both, so the wire is
  unaffected — verified byte-exact against the existing `EXPECTED_SPDP` golden fixture in
  `test/discovery/wire_golden_test.zig`, no wire deltas (unlike SEDP's two).
- `test/fuzz/fuzz_plcdr.zig`'s big-endian and repeated-known-PID tests now assert the
  actually-decoded values, not just that decode doesn't crash — caught by Greptile review
  on PR #85: both would have passed even if the codec swap silently mis-decoded BE fields
  or kept the *first* occurrence of a repeated PID instead of the last. The repeated-PID
  case in particular needed two *differing* values (10s then 5s) to prove "last wins" at
  all — two identical occurrences pass regardless of which one "won".
- zidl pin → `v0.3.16-zig.0.16.0` (`build.zig.zon`). That release's changes are all on the
  generated-union `deinit()`/`deserializeInto` safety path (three Greptile-review rounds on
  zidl PR #51 — discriminant-before-payload, `@mutable`-loop payload/discriminant staleness,
  and an owning-default-discriminant early-failure case); zzdds's own discovery IDL (SPDP,
  SEDP, `EndpointDisposal`) declares no unions, so no zzdds source change was needed. Full
  suite re-verified against the new pin: `zig build test` 1094/1094, `test-tsan` clean.

## 2026-09-11

- zidl pin → `v0.3.15-zig.0.16.0`. Fixes a PL_CDR decode bug the discovery codec swap
  (2026-09-10) exposed against real vendor traffic: the generated
  `deserializeFromPlCdr` switch dispatched on `pid & 0x3FFF`, but RTPS 2.5 §9.6.4.2.1
  reserves bit `0x8000` for vendor-specific PIDs whose low 15 bits are the vendor's own
  private numbering. RTI Connext's vendor PID `0x8021` (a compressed TypeObject blob)
  aliased `PID_PRESENTATION` (`0x0021`), so zzdds failed to decode any Connext (and TOC
  CoreDX) SPDP/SEDP announcement — a live-interop-only regression the golden fixtures and
  self-interop suite couldn't see, since zzdds's own encoder never emits vendor PIDs. No
  zzdds source change needed; the fix is entirely upstream (zidl PR #50).

## 2026-09-10

- **SEDP discovery codec is now zidl-generated** from `idl/rtps_discovery.idl`
  (`--zig-pl-cdr`, `@pl_retain_unknown` — every unrecognised PID round-trips losslessly,
  the groundwork for a discovery-broker relay). The hand-rolled `sedp.zig` encoders/parsers
  are gone; `discovery/qos_adapter.zig` maps the typed `DDS.DataWriterQos` /
  `DataReaderQos` (+ Publisher/Subscriber `PresentationQosPolicy`) to/from the wire structs.
- **Removed:** the flat `disc.QosSnapshot`, `participant.zig`'s `writerQosSnapshot` /
  `readerQosSnapshot` / `reprFromQos`, and `src/qos/policy.zig` + `qos_match.checkWriterReader`
  / `checkPresentation` (all orphaned). QoS matching is now `qos_match.checkDiscovered`,
  operating directly on the RTPS discovery wire structs. Discovery callbacks carry
  `qos: *const Discovered{Writer,Reader}Data` (borrowed) plus a `raw_parameter_list` for a
  future broker.
- **Wire deltas** (all spec-legal; `test/discovery/wire_golden_test.zig` is the contract,
  validated against the live interop suite): a default writer/reader now advertises
  `PID_DATA_REPRESENTATION [2]` (matching the real `reprFromQos` path, not the old golden
  capture); `PID_TYPE_INFORMATION` is replayed after `PID_PARTITION` rather than before.
- SPDP encode/decode is unchanged (hand-rolled — it carries no QoS).
- SEDP decode re-seeds `RELIABILITY` after decode when a peer omits `PID_RELIABILITY` for
  its spec default (Connext does this for a default-RELIABLE writer): the generated decoder
  leaves `kind == 0` (invalid), which QoS matching would read as weaker than BEST_EFFORT.
  Writer branch seeds `0 → RELIABLE`, reader branch `0 → BEST_EFFORT` (RTPS 2.5
  §8.5.4.2/§8.5.4.3). The old hand parser applied RTPS defaults inline.
- SEDP decode: PARTITION names are no longer capped at 32 per endpoint (the IDL type is an
  unbounded `sequence<string>`; the fixed decode buffer silently dropped the rest and broke
  matching for endpoints with many partitions) — `partitionNamesOwned` now sizes to the
  actual count. The legacy `PID_PARTITION` (`0x0035`) hand-parse reads its sequence count
  and string lengths with the payload's byte order instead of assuming little-endian, so a
  big-endian peer's legacy partitions decode correctly.
- zidl pin → `v0.3.14-zig.0.16.0` (fixes `@optional` sequence / array codegen the SEDP
  structs rely on).

## 2026-09-03

- **Release workflow — first real run shook out three `package-libs` bugs.** That job
  (`release.yml`-only, never exercised by `ci.yml`) had shipped unrun since 2026-08-28.
  1. **`Verify install tree is complete` false negative.** The dynamic-lib probe was
     `if ! ls <4 candidate paths> 2>/dev/null | grep -q .` under `set -o pipefail`; on any
     one platform 3 of the 4 paths are absent so `ls` exits non-zero, `pipefail` propagates
     that over grep's success, and `!` inverts it to a bogus "no dynamic libzzdds found" —
     with `libzzdds.{so,dylib,dll}` sitting right there. Replaced with a `test -f` loop.
     Also added `--summary all` to the install build.
  2. **macOS static archive not linkable by Apple `ld64`.** The `libzidl_cdr.a` that
     `Step.Compile`'s GNU-format archiver writes has member offsets Apple's linker rejects
     (`64-bit mach-o member 'zidl_cdr.o' not 8-byte aligned`). `zig cc` (LLD) tolerates it —
     so `test-bindings` never saw it — but the new prebuilt-bundle consume check, which
     links with Apple clang/ld, did. `build.zig` now installs the macOS `libzidl_cdr.a` by
     re-packing the object with the `zig ar` subcommand (`--format=darwin`, 8-byte
     aligned) instead of `b.installArtifact`; the internally-linked `zidl_cdr` static lib
     is unchanged. Fixes a local `zig build install` on macOS and a macOS bundle
     cross-compiled from another host, not just the release runner. (ziglang/zig#1981;
     Linux `ar` output is fine.)
  3. **macOS dylib not linkable by Apple ld-prime C++ consumers.** Zig 0.16 publishes its
     Mach-O linker-synthesized `___dso_handle` in `libzzdds.dylib`'s export trie. When a
     C++ consumer registers a destructible static with `__cxa_atexit`, Apple ld 1267 binds
     the reference to that dylib export and fails with `target '___dso_handle' does not
     have address`. `zig c++`/LLD do not, so `test-bindings` was green; the new
     prebuilt-bundle consume check building `examples/cpp/hello_world` with Apple clang++
     caught it. The macOS install step now post-processes the dylib
     (`scripts/fix_macos_dylib_exports.sh`) to filter only that private runtime symbol
     from its export trie (`strip -s` with the kept-symbol list; `strip -R` alone leaves
     `LC_DYLD_EXPORTS_TRIE` untouched); the raw compile artifact is unchanged for Zig's
     in-tree links. macOS builds also now default to Zig 0.16's supported deployment floor
     (13.0) instead of stamping the build host's current OS version (which produced an
     `LC_BUILD_VERSION` skew warning). `verify_release_bundle.py` gained a `check_structure`
     guard that fails if the dylib re-exports `___dso_handle`. (ziglang/zig#24370.)
- **Convention — dry-run `release.yml` before merging any change to it.** Documented in the
  workflow header and `docs/binding-release-plan.md`: run it from the PR branch with
  `dry_run: true` (skips `publish`) and confirm `test`, `self-interop`, and all four
  `package-libs` legs pass, since `package-libs` is release-only.

## 2026-09-02

- **Pinned `zidl` v0.3.12-zig.0.16.0** (`build.zig.zon`) — the selective-parse family
  (`deserialize_selected` / `KEY_FIELD_MASK` / `skipPrimitives`) that rewires
  `get_key_value` and `get_field_from_cdr` off the key-only deserializer. The
  `lifecycle_churn` `instance` scenario now **asserts** `get_key_value`'s returned
  `subject_id` (non-leading `@key`) on both the writer and reader sides — it was
  call-only-not-asserted while the fix was unreleased. Verified: 8 threads × 6 s, plus
  ThreadSanitizer, clean; full stress suite green.
- **Fix — keyed writers now always send inline `PID_KEY_HASH`; a present all-zero hash is
  honoured.** Two connected key-hash bugs the `instance` stress scenario exposed for a
  zero-valued key (`subject_id == 0`):
  1. `writer_sm.zig` suppressed the inline `PID_KEY_HASH` parameter whenever the computed
     hash was all-zero bytes — indistinguishable from "keyless topic" but also true for a
     legitimate zero key. A subscriber then had to reconstruct the per-instance hash from
     the payload.
  2. `resolveKeyHash` treated a *received* all-zero hash as "absent, recompute" rather
     than as the value the writer sent.
  Now: `TypeSupport` gains `has_key`; `pubCreateProtoWriter` marks the RTPS `StatefulWriter`
  keyed (via new `setKeyed` / adapter passthrough); a keyed writer emits `PID_KEY_HASH` on
  every DATA/DATA_FRAG including an all-zero key (`writer_sm.zig` `inlineKeyHash` helper).
  `decodeKeyHash` returns `?[16]u8` and `resolveKeyHash` returns a *present* hash verbatim,
  even all-zero. The C-ABI `zzdds_register_type_support{,_ctx}` infer `has_key` from a
  non-NULL `compute_key_hash_fn` (per their documented contract); Zig-native callers set it
  explicitly (stress harness updated). Regression: `test/dcps/type_support_test.zig` — a
  keyed writer's zero-key sample routes by the wire hash and bypasses `key_hash_fn`, with a
  control test showing the unchanged non-`has_key` fallback. Verified by re-breaking.
- **Known follow-up.** `TypeSupport.compute_key_hash`'s contract is "full CDR payload in,
  hash out", but zidl's generated `computeKeyHashFromCdr` runs the key-only deserializer,
  so a non-`has_key` fallback still misreads a non-leading `@key` from a non-zzdds peer that
  omits the inline hash. Completion — route the fallback through
  `deserialize_selected(KEY_FIELD_MASK)` on a full payload, K-flag-gated — needs a
  `TypeSupport.compute_key_hash` signature change (`is_key_only: bool`) rippling to the
  C ABI mirror and a further zidl release, so it is a follow-up beyond the v0.3.12 bump.
  Tracked in `docs/roadmap.md` "Selective CDR parse — deferred follow-ups".
- **Release prep — prebuilt-bundle consume check.** `release.yml`'s `package-libs` job used
  to verify only the *contents* of the install tree it built, in place. It now also extracts
  the finished per-platform tarball into an unrelated directory and drives a real downstream
  consume of it (`scripts/verify_release_bundle.py` + committed fixtures under
  `test/release-bundle/`): structural completeness, pkg-config / CMake-package
  relocatability (no baked-in absolute build path), the bundled `bin/zidl` runs, and
  `find_package(ZZDDS)` + `pkg-config` build `examples/{c,cpp}/hello_world` and a minimal
  consumer against the *relocated* prefix — on Linux the hello_world pair also exchanges its
  10 samples. This is the consumption path `rmw_zzdds` (and any C/C++ CMake consumer) takes;
  the in-tree `test-bindings` step never exercised a moved prefix. Linux: full; macOS:
  `--skip-example-run` (skips only the live-UDP pair run — `cmake_consumer` still links and
  runs against `libzzdds.dylib`). Windows keeps the structural check only: the generated
  `zzdds-config.cmake` / `zzdds.pc` are POSIX-shaped (search `lib/` for the shared lib, no
  `IMPORTED_IMPLIB`, `bin/zidl` not `bin/zidl.exe`), so `find_package(ZZDDS)` can't configure
  a bundle there yet — tracked in `docs/roadmap.md` "CI / Release Platform Coverage".
- **Release prep — musl / static Linux target lane.** `-Dtarget` was never actually
  cross-compiled anywhere in CI. New `zig build test -Dtarget=x86_64-linux-musl` step in
  `run_deterministic_matrix.py` (so `ci.yml`'s `test-linux` covers it) and `release.yml`'s
  `test` job (Linux x86_64 only). A `-linux-musl` binary is statically linked and runs
  natively on the glibc runner, so this executes the full suite (1076/1076), proving zzdds
  is musl-clean for Alpine / static-binary / container consumers. In
  `run_deterministic_matrix.py` the step is gated to x86_64-Linux hosts (elsewhere the
  cross-built binaries can't run, and Zig would silently skip them); CI's `ubuntu-latest`
  runs it unconditionally. `aarch64-linux-musl` (needs qemu) and a static-archive `libzzdds`
  bundle variant remain deferred — `docs/roadmap.md` "CI / Release Platform Coverage".
- **Release prep — GitHub-release notes now come from `CHANGELOG.md`.** `release.yml`'s
  `publish` job built its release body from raw `git log --pretty=%s` subjects. It now
  quotes the `CHANGELOG.md` sections added since the previous release tag —
  `scripts/extract_changelog.py` emits the leading run of sections whose heading is not
  present in `CHANGELOG.md` as of that tag (whole-heading, not date, comparison), falling
  back to the leading date-headed run when the tag predates the file, and to raw commit
  subjects only if that yields nothing. Always appends a `compare` link. Two releases on
  the *same calendar day* under one `## <date>` heading aren't distinguished — the second
  gets the git-log fallback (fine for a hotfix; the notes are hand-editable).
- **Decision recorded — pre-1.0 has no stability guarantee.** `docs/decisions.md` gains a
  "Versioning / Releases" section: any release may break the Zig API, the C ABI, the
  QoS/config schema, or the bundle layout, with no deprecation cycle; the C ABI stays in
  flux until zzdds and Zig mature toward a distant 1.0; `--runtime-version <N>` stays
  unimplemented until there is a tier worth pinning. Consumers pin an exact
  `vX.Y.Z-zig.A.B.C` tag / bundle; downstream middleware (e.g. `rmw_zzdds`) owns its own
  version mapping and absorbs zzdds churn behind its own boundary. `release.yml`'s release
  notes now carry a matching "Stability" section.
- **Fix — the installed `zzdds.pc` / `zzdds-config.cmake` version now tracks `build.zig.zon`.**
  `build.zig` carried a second, hand-maintained `zzdds_version` string (stuck at
  `0.1.1-zig.0.16.0-dev`) that stamped the `Version:` field of the generated pkg-config and
  CMake package files — so a consumer's `pkg-config --modversion zzdds` reported a version
  two minors behind the actual package. It now reads `@import("build.zig.zon").version`, the
  same field `release.yml` bumps at tag time.

## 2026-08-30

- **Stress tests — five new `lifecycle_churn` churn scenarios.** On top of
  `entities`/`reentrant`: `waitset` (threads attach/detach Read/QueryConditions on a
  shared WaitSet while a waiter is in `wait()` and a waker flips a GuardCondition;
  includes a deliberate delete-while-attached), `listener` (participant + publisher +
  subscriber listeners installed; per-iteration `set_listener` swaps incl. `null` racing
  entity teardown and event delivery), `cft` (a shared long-lived ContentFilteredTopic
  hammered with `set_expression_parameters` while its reader is drained, alongside
  unique-name CFT + reader lifecycle churn), `participants` (N threads each churning a
  whole participant on one shared domain, listeners at every level, writer/reader
  fan-in/fan-out — the participant level of the §2.2.4.1.5 fallback under teardown), and
  `instance` (per-thread writer; `register_instance` / `write` / `dispose` /
  `unregister_instance` / `get_key_value` / `lookup_instance` churn with a shared reader
  fan-in). All gating in the `stress` CI job; `listener` and `cft` also run under
  ThreadSanitizer. See `stress-tests/README.md`. The `instance` scenario surfaced two
  pre-existing bugs: the concurrent-`write()` race (next entry, fixed here) and
  `get_key_value` decoding the wrong key for a non-leading `@key` member — fixed in zidl
  (a *selective-parse family*: `deserialize_selected(KEY_FIELD_MASK)` decodes just the
  `@key` members and skips the rest, all four backends), landing here with the zidl
  v0.3.12 `build.zig.zon` bump; the scenario's `get_key_value` value assertion is staged
  for that PR (`zz-dev/zidl-v0.3.12-pin-bump-followups.md`).
- **Fix — concurrent `write()` on a single `DataWriter` was unsynchronised.**
  `DataWriterImpl.writeRaw` updated `last_sn` and the `get_key_value` key registry (a
  `HashMapUnmanaged`) with no lock, so two application threads calling `write()` /
  `dispose()` / `unregister_instance()` on the same writer — spec-legal — raced on the
  map's grow/insert and could abort on its `SafetyLock` (found by `instance` under
  ThreadSanitizer). The RTPS layer under `proto_writer` was already internally locked; now
  `last_sn` is a `std.atomic.Value` and the key registry is guarded by a dedicated
  `key_registry_mu`. `docs/design/thread-model.md` documents the guarantee. Regression:
  `test/dcps/writer_vtable_test.zig` — 6 threads × 40 keyed `write_raw` calls on one
  writer plus a concurrent `getKeyValueRaw` poller; also runs in the `test-tsan` lane.
- **Fix — unsynchronised `listener_mask` (data race).** `listener_mask` was a plain
  `u32` written unlocked by `set_listener` and read unlocked by the discovery/timer
  dispatch path (`listener_mu` only ever covered the `ListenerBox` swap beside it).
  Every *runtime* access in `src/dcps/{writer,reader,publisher,subscriber,participant,
  topic}.zig` is now `@atomicLoad`/`@atomicStore` `.monotonic`; struct-literal
  initialisers stay plain. Found by the `listener` scenario under TSan.
- **Fix — CFT `set_expression_parameters` use-after-free.** `ContentFilteredTopicImpl`
  had no synchronisation on `expr_params`: `set_expression_parameters` frees the old
  parameter strings + backing array and swaps in the new list while the receive thread's
  `matchSample` is mid-`filter_mod.eval` holding those strings by reference (SEGV in
  `parseFloat`). New `params_lock: Mutex` on the impl, held across `matchSample`'s eval
  and around the swap in `set_expression_parameters` / the read in
  `get_expression_parameters`. Found by the `cft` scenario (~40% repro at 12 threads).

## 2026-08-29

- **CI flake fix — unique DDS domain per test binary.** `zig build test` runs the ~29
  participant-creating test binaries as parallel Run steps; they all stood up participants
  on domain 0 and contended for the same fixed RTPS ports (SPDP multicast 7400, metatraffic
  unicast), so on slow runners (ARM64, DebugAllocator/TSan lanes) the loser hit
  `error.BindFailed`, discovery stalled, and a loopback test timed out. `build.zig` now
  gives each test binary's Run step a distinct `ZZDDS_TEST_DOMAIN_BASE` (per-lane counter,
  see `addTestRun`); the new `test/support/domain.zig` reads it, and every DCPS/C-ABI test's
  `create_participant` (plus `loopback_test` / `wlp_loopback_test`'s hand-wired
  `UdpTransport.init` / `SpdpSedpDiscovery.init`) uses `test_domain.get()`. Distinct domains
  map to disjoint port sets (250-port stride). `mock_loopback_test` is unchanged (it never
  binds a real socket).
- **CI flake fix — `tcp_transport_test` reconnect race.** "connectionGeneration increments
  on reconnect" replaced a fixed `sleepMs(100)` (a guess at how long the local TCP stack
  takes to process a peer FIN) with a poll-until-observed loop: drive the reconnecting
  `send()` until a new `TcpConnection` is seen, or a 5 s deadline. Same invariant asserted,
  no magic constant.
- **`ReleaseSmall` CI lane.** New `zig build test-release-small` runs the unit suite at
  `-OReleaseSmall`, wired into `run_deterministic_matrix.py` and `release.yml` (Linux
  x86_64). It forces the LLVM backend to work around a Zig 0.16 self-hosted-x86_64 codegen
  bug — read-only globals emitted without alignment at `-OReleaseSmall` — that is fixed on
  Zig 0.17 master; switch back to the plain self-hosted backend at the 0.17 bump. See
  `docs/design/ci-platform-coverage-expansion.md`.

## 2026-08-26

- **`zzdds-examples` folded into `examples/`.** The standalone `zz-iot/zzdds-examples` repo
  was merged into this repo at `examples/`, preserving history, so a core fix and the
  example that exercises it can land in one commit. `examples/` is absent from
  `build.zig.zon`'s `.paths` allowlist, so it stays out of the fetched tarball. CI's
  `examples`/`examples-tsan` jobs collapsed to one checkout; `ZZDDS_EXAMPLES_REF` removed.
  The standalone GitHub repo is not yet archived.

## 2026-08-22

- **Raw / loaned DataReader & DataWriter API redesigned.** The hand-written, C/C++-only
  `zzdds_*_raw` family is replaced by real `dcps.idl` operations generated across all four
  bindings (`take_raw`/`read_raw`/`take_next_instance_raw`/`read_next_instance_raw`/
  `return_loan_raw` on `DataReader`; `write_raw`/`loan_raw`/`publish_loan_raw`/
  `return_loan_raw` on `DataWriter`). `max_len == 0` signals loan-vs-copy, inferred from
  parameter shape. Loan-outstanding tracking added (CAS refcount pin table in `reader.zig`;
  single-owner counter in `writer.zig`) with `PRECONDITION_NOT_MET` fast-fail teardown.
  `take_loaned_raw` remains a raw-*byte* buffer loan (a copy out of reader history), not
  zero serialization — see `docs/design/raw-loan-api.md`.
- **`delete_contained_entities` now propagates preconditions.** Previously every level
  (`participant.zig`/`subscriber.zig`/`reader.zig`) hardcoded `RETCODE_OK` regardless of
  precondition state — a DDS 1.4 spec gap. Now a synchronous check-then-teardown pass fails
  all-or-nothing with `PRECONDITION_NOT_MET` before any child is torn down.
- Fixed the C/C++/Java typed reader family carrying a 3-field `zzdds_sample_info`/`Sample`
  instead of the 12-field spec `SampleInfo` (missing `source_timestamp` and every
  generation/rank field). Only Zig was correct before.

## 2026-08-20

- **Fixed a C-ABI struct-layout bug in `create_participant_ex` /
  `set_default_participant_config` / `get_default_participant_config`.** The exported
  wrappers declared their `config` parameter as the non-`extern` Zig type
  `zzdds.DomainParticipantConfig`, which carries a hidden `_toml_applied: bool` field, while
  the public header declared it without that field — so every C/C++/Java caller built a
  smaller struct that the wrapper then read/wrote through as the larger layout, and
  `factoryGetDefaultParticipantConfig`'s `config.deinit()` freed through garbage offsets
  (confirmed via a real JVM crash). Introduced by "Config File Improvements" (#54); never
  caught because no cross-language caller had exercised these three ops. Fixed via zidl's
  C-ABI mirror mechanism (`zidl v0.3.7`).
- **Fixed a zidl Java JNI `@optional` scalar marshaling crash** — `StructMarshalGenerator`'s
  `.scalar` case never checked `is_optional`, so it emitted `GetMethodID(cls, "get_x",
  "()I")` for a boxed `Integer` getter, got NULL, and the next call dereferenced it. Only
  reachable via `UdpConfig`'s five `@optional` port fields. Also fixed a live leak in the
  same generator (`javaFieldDescriptor` return value never freed at four sites). `zidl v0.3.7`.
- **Hardened `zzdds_java_runtime.c`'s JNI boundary** against `null`/invalid handle inputs.
  Audited all 21 `zzdds_java_unbox` and 4 `GetStringUTFChars` sites; added
  `zzdds_java_require_non_null` / `_require_utf_chars` helpers that throw a catchable
  `NullPointerException` (previously: a full JVM crash) naming the parameter. Three sites
  left unguarded where `null` has documented meaning (idempotent destroy; `cft == NULL` =
  "no filter").
- **`-Z` / `--datafrag-size` added to every `shape` port** (dds-rtps port + zzdds-examples
  `zig`/`c`/`cpp`/`java`). Found in the process that **`--periodic-announcement` had been a
  silent no-op in all five ports** — they set it via `setenv(...)` but `src/config/resolve.zig`
  stopped honouring env vars in "Config File Improvements" (#54). Rewired through the real
  config mechanism.

## 2026-08-19

- **Writer Liveliness Protocol implemented** (RTPS 2.5 §8.4.13).
  `DomainParticipant`/`DataWriter.assert_liveliness()` previously only updated local
  timestamps and never emitted wire traffic. New `src/discovery/builtin_endpoint.zig`
  (`BuiltinPair`, a shared abstraction for RTPS well-known-EntityId endpoint pairs; SEDP
  refactored onto it first) and `src/discovery/wlp.zig` (`WlpEndpoints`, the
  `BuiltinParticipantMessageWriter/Reader` pair, sharing SEDP's metatraffic listener,
  driven by `checkTimers()`). AUTOMATIC and MANUAL_BY_PARTICIPANT via `ParticipantMessageData`;
  MANUAL_BY_TOPIC via an on-demand Heartbeat with the RTPS LIVELINESS flag
  (`StatefulWriter.sendLivelinessHeartbeat`). Deliberate simplifications:
  `BuiltinParticipantMessageReader` is RELIABLE-only; AUTOMATIC send period is `lease/3`
  floored at 100ms. Real-wire regression test (`test/dcps/wlp_loopback_test.zig`, two real
  `UdpTransport` participants).

## 2026-08-16

- **CI extended to non-Linux platforms** (#65): DebugAllocator, C/C++/Java bindings, TSan,
  and ReleaseFast across the Linux ARM64 / macOS / Windows matrix, where feasible. Java/JNI
  on Windows and TSan on macOS were attempted and deferred — see the roadmap's "CI /
  Release Platform Coverage" section and the two investigation notes in `zz-dev`.

## 2026-08-13

- **Listener "nearest enclosing non-null listener" fallback (DDS 1.4 §2.2.4.1.5)
  implemented** — `src/util/listener_fallback.zig`, wired into `reader.zig`/`writer.zig`/
  `subscriber.zig` dispatch. When an entity's own listener callback is null, dispatch now
  walks up (reader → subscriber → participant) to the closest installed non-null listener,
  passing the originating entity as the callback argument.
- **C-ABI `WaitSet`-attached-condition release hook wired into the C++ and Java wrapper
  layers** — the memory-safety half was already internal; the wrappers now use the hook so
  a wrapper's own keep-alive can be released at the right time.
- **Five P1 races in `java_runtime/zzdds_java_runtime.c`** fixed (found across several
  Greptile review rounds on PR #62) — attach/detach interleavings and an OOM-but-proceed
  path in `WaitSetImpl.attach_condition`.
- **Closed a gap in `src/c_abi/extensions.zig`'s checked downcasts** (test coverage), and
  fixed a real gap the coverage pass's own `FailingAllocator` run surfaced. The OOM-path
  error branches in `factoryCreateParticipant` etc. remain untested — see roadmap.

## 2026-08-12

- **C-ABI entity/condition cross-view identity fixed at the root** (with zidl's
  `@shared_c_abi_box` / `CAbiViews` work). Phase 1: the Condition family. Phase 2: extended
  to every other entity impl. A `Condition` returned from `WaitSet.wait()` is now
  identity-comparable against a held condition's own upcast handle in C
  (`zzdds-examples/c/waitset` workaround removed) and C++ (via zidl's shared-family
  `_getOrCreate`; `cpp/waitset` workaround removed). Zig-native was never affected. See
  `zidl/docs/design/binding-c-abi-identity.md`.

## 2026-08-09 – 2026-08-10

- **`WaitSet` / condition example added** (`zzdds-examples/{zig,cpp,c,java}/waitset`),
  exercising `WaitSet` + all four condition types on one `WaitSet`. Surfaced and fixed a
  cluster of bugs unreachable before (nothing could construct a `WaitSet` through any
  binding):
  - `WaitSet` / `GuardCondition` C-ABI + Zig-native construction
    (`zzdds_create_waitset`/`_guardcondition` + `_with_allocator` + `_destroy` + `_is_nil`
    in `extensions.zig`; `zzdds.createWaitSet`/`createGuardCondition` in `raw_ops.zig`;
    `nil_waitset`/`nil_guardcondition` in `nil.zig`; `zzdds::create_waitset`/
    `create_guardcondition` in `zzdds_cpp.hpp`). Both interfaces have no factory op in
    `dcps.idl` per OMG spec.
  - Condition/entity lifecycle safety — a destroyed condition now drops cleanly from every
    attached `WaitSet`, no dangling pointer regardless of destruction order.
  - `QueryCondition` deleted via its spec-correct `ReadCondition` upcast corrupted memory
    (`deinit` reached the wrong object) — fixed with an `owner_qc` back-pointer.
  - `WaitSetImpl.vtWait`'s two-pass count-then-fill loop raced a concurrent
    attach/detach — fixed.
  - zidl C++ backend: `attach_condition`'s `dynamic_cast` cascade wrongly excluded
    `ReadCondition`; zidl Zig backend: a `sequence<EntityInterface>` out-param had
    corrupted binary layout (native fat-pointer passed where the C ABI expects one opaque
    pointer). Both fixed in zidl (`v0.3.5`).

## 2026-08-06

- **ContentFilteredTopic filtering now actually works in every binding.** No backend had
  ever emitted zzdds's `TypeSupport.get_field` hook, so CFT filtering silently never
  activated. `get_field` is now wired for every binding (needed a zidl `get_field_from_cdr`
  codegen change and a Java bare-`sequence<T>`-param JNI marshaling fix). New
  `zzdds_cft_match_sample` C-ABI export.
- **Fixed `data_representation` QoS re-matching reading a dangling pointer.**
- **Plain-struct CDR functions** (`_serialize`/`_deserialize`/`_skip`/`_default`) exposed
  across the C ABI (`zidl v0.3.4`).
- **C++ ABI: `create_datawriter` / `create_topic` can now return zzdds's own extended
  entity types** (not just the `DDS::` base) — via zidl's `--cpp-impl-override` /
  `--cpp-impl-include` (`zidl v0.3.4`).
- **`zzdds_register_type_support_c` / `_ctx_c`** renamed (dropping the `_c` suffix); added
  Zig-native `registerTypeSupport` / `setListenerEx` ergonomic wrappers in `raw_ops.zig`
  and fixed live string-cleanup leaks found while verifying them (`zidl v0.3.4`).
- **DEADLINE / LIVELINESS QoS now enforced automatically** — a per-participant timer thread
  (`DomainParticipantImpl.timer_thread` / `timerThreadFn`) periodically calls
  `checkTimers()`. Previously nothing drove it in production; callers had to pump it
  themselves. Scoped to one thread per participant.
- Fixed a standing Zig build-graph bug (unrelated to this work) found along the way.

## dds-rtps shape interop validation (Phase 33) — complete

The OMG **dds-rtps shape** interop suite (48 cases): self-interop CI job 48/48 (gates
release); zenzen↔zenzen 100%; FastDDS, OpenDDS, RTI Connext, Cyclone DDS all 48/48
bidirectional (Cyclone's two CFT cases are `SUB_UNSUPPORTED_FEATURE` in its own
`shape_main` — a test-infra gap, not a wire issue).

This does **not** cover GROUP_PRESENTATION coherent-set interop, which uses a separate,
larger suite — RTI Connext still has 5 open zzdds→Connext gaps there
(`CoherentSets_8/10/11/12`, `OrderedAccess_8`); see `docs/implementation_status.md` and the
roadmap's "DCPS / QoS" gaps.

## Earlier (through 2026-08-05)

Core RTPS 2.5 (SPDP/SEDP discovery, stateful reliable readers/writers, HEARTBEAT/ACKNACK,
fragmentation), the full DCPS entity model and all 22 QoS policies, ContentFilteredTopic /
QueryCondition SQL, pluggable UDP/TCP transport, the C / C++ / Java bindings (opaque-handle
C ABI, generated C++ impl classes, real JNI bridge), TypeSupport C-ABI shim, and the
configurable-allocation Tier 0/1 work (`zzdds_create_factory_with_allocator`, the
`get_c_abi_handle` cache). See git history for detail.
