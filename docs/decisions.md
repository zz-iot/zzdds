# Zenzen DDS — Design Decisions

Stable decisions with rationale. These are invariants that new code should not
inadvertently violate. For implementation status see `docs/implementation_status.md`;
for future work see `docs/roadmap.md`; for the change history see `CHANGELOG.md`.

---

## Architecture

**RTPS framing is not a plugin.**
The RTPS message format (headers, submessages, sequence numbers, GUIDs) is Zenzen DDS core.
Transport carries opaque RTPS byte buffers to/from locators. If a future zero-copy SHMEM
path needs to bypass RTPS framing entirely, that will be a separate "fast channel" plugin
added later — it won't change the existing plugin boundary.

**`DomainParticipantFactory` is not a singleton.**
It is an explicitly-constructed struct holding transport(s), discovery plugin, security
plugins, and config. Multiple factories can coexist in the same process (needed for tests
and for multi-domain applications).

**Allocator strategy: always explicit, no global allocator.**
Every call site that allocates accepts `std.mem.Allocator` explicitly. Users can bring an
arena allocator for sample-heavy paths. No global allocator is registered or assumed.

---

## Transport / Discovery

**NIC/multicast interface selection.**
`UdpConfig.interfaces` accepts interface names or IP addresses; empty = all interfaces.
One unicast socket per interface address (`bind_wildcard = false`, Cyclone style).
IPv4/IPv6 auto-detected per interface; hard override build flags available.

**SPDP lease expiry: immediate removal, no grace period.**
Matches Cyclone DDS and FastDDS behavior. RTPS §8.5.3.3 leaves this implementation-defined.
A grace period creates a window where dead participants trigger spurious retransmits.

**SPDP re-announcement semantics: edge-triggered.**
Re-announcements from known participants silently refresh `expires_ms` and locator data
only. No DCPS or SEDP callbacks fire unless the participant was previously expired
(`is_new = true` after lease expiry). This prevents history replay churn from
re-announcements during normal operation.

**RTPS ParameterList durations are RTPS durations, not DDS durations.**
DDS `Duration_t` is `sec + nanosec`, but RTPS 2.5 ParameterList duration values are
`seconds + fraction`, where `fraction` is in units of `1/2^32` seconds. SPDP/SEDP
decode wire durations as `RtpsDuration`, then convert to DDS `Duration` before lease
or QoS logic. Omitted `PID_DEADLINE` means DDS default infinite; explicit `{0,0}` means
RTPS `DURATION_ZERO` and is not normalized to infinite.

**SPDP and SEDP discovery codecs are both zidl-generated from `idl/rtps_discovery.idl`.**
The hand-rolled SPDP/SEDP PL_CDR encoders/parsers were replaced by the codec zidl emits for
`SPDPdiscoveredParticipantData` / `DiscoveredWriterData` / `DiscoveredReaderData` /
`EndpointDisposal` (`--zig-pl-cdr`, `@pl_retain_unknown` so every unrecognised PID
round-trips losslessly — the groundwork for a discovery broker relay). `discovery/qos_adapter.zig`
maps the typed `DDS.DataWriterQos` / `DataReaderQos` (+ Publisher/Subscriber
`PresentationQosPolicy`) to/from the SEDP wire structs; the old flat `disc.QosSnapshot`,
`writerQosSnapshot` / `readerQosSnapshot`, and `src/qos/policy.zig` + `checkWriterReader`
are gone. QoS matching (`qos_match.checkDiscovered`) runs directly on the RTPS structs.
SPDP has no QoS to adapt, so `spdp.zig` builds its `Disc.SPDPdiscoveredParticipantData`
directly; `discovery/wire_codec.zig` holds the small GUID / PL_CDR-framing / `Locator_t`
sequence helpers shared by both SPDP and SEDP. The native decode path uses `.lenient` mode
(skip/retain unknowns, tolerate a truncated tail); `.strict` is reserved for a broker's
ingress validation. `PID_TYPE_INFORMATION` (an opaque XTypes blob with no CDR length
prefix — zidl has no raw-bytes member type) is the one SEDP parameter with no declared
member: the SEDP writer wrapper injects it via `unknown_params` (replayed before the
sentinel) and the decode wrapper reads it back out.

**`SPDPdiscoveredParticipantData.participantGuid` / `.leaseDuration` are `@optional` in the
IDL purely for the decode side** (a peer may omit either PID; decode falls back to the RTPS
message header's `guid_prefix` and a 10s default respectively, matching the pre-codec
parser). zzdds's own encoder always fills both — the wire is unaffected. A participant
GUID's entity_id is always the well-known "participant" value (RTPS §9.3.1.5), regardless
of whatever `ParticipantAnnouncement.guid.entity_id` happens to hold — `encodeSpdpParticipant`
overrides it explicitly, same as the pre-codec encoder did.

**Wire deltas from the pre-codec hand encoders (all spec-legal; `test/discovery/wire_golden_test.zig`
is the contract, live interop is the gate):** (1) `PID_DATA_REPRESENTATION` follows
DDS-XTypes 1.3 §7.6.3.1.1: a writer announces its offer alone (`[0]` by default), and a
reader every representation it accepts (`[2, 0]` by default). (2)
`PID_TYPE_INFORMATION` is replayed after `PID_PARTITION` rather than before (PL_CDR
parameter order is not significant, RTPS §9.6.2.1).

**BEST_EFFORT late-join replay is a TRANSIENT_LOCAL courtesy, not reliability.**
For TRANSIENT_LOCAL writers, `StatefulWriter` replays the current writer cache to a newly
matched BEST_EFFORT reader. This covers late joiners and in-process discovery races, but it
is still BEST_EFFORT: there is no heartbeat/acknack recovery after packet loss.

---

## RTPS State Machines

**`StatefulReader` RELIABLE delivery order: hold until contiguous (Side B).**
`handleData` buffers out-of-order payloads and fires `on_data` only when the sequence
number is the next expected one, then again for each SN that becomes contiguous as gaps
fill. BEST_EFFORT keeps immediate delivery. RTPS §8.4.8 requires in-order delivery for
RELIABLE; WaitSet/QueryCondition semantics depend on it.

**DATA_FRAG fragmentation happens at send time, not write time.**
The history cache stores the complete payload. Each `DATA_FRAG` submessage is built at
send time from a slice into `CacheChange.data`. This keeps the writer cache simple and
allows retransmit of individual fragments without re-serialization.

**Listeners never run under a zzdds lock: collect under it, dispatch after it.**
Code that reaches application listeners records what to raise while holding its lock,
pins each target (`quiesceAcquire` on the protocol endpoint or the DCPS entity), releases
the lock, then dispatches and drops the pins. In the protocol reader, `on_data` and `on_eoc`
only hand changes over under the reader's lock (which keeps them in
order); the same operation then calls `on_flush` once the lock is released, and the DCPS
reader raises `on_data_available`/`on_sample_rejected` from there. The built-in SEDP and
WLP readers queue in `on_data` and process in `on_flush` through a `DrainQueue`: one
caller drains at a time, which keeps arrival order, and a drain that starts while
another runs (including re-entrantly, from a listener whose endpoint creation is
delivered straight back) leaves its items to the running one instead of waiting, so no
lock is held while processing. The participant pins the target readers or writer under
`participant.mu` before handing them DATA, DATA_FRAG, GAP, HEARTBEAT, HEARTBEAT_FRAG,
ACKNACK or NACK_FRAG. Collecting never drops a target for lack of memory: a fan-out whose
target list cannot be allocated goes in fixed-size batches in entity-key order, and
incompatible-QoS notifications are recorded on the endpoint's own participant entry. A
listener may call any DDS operation without deadlocking, which DDS expects. The alternative (documenting "don't call back from a
listener") would rule out ordinary patterns such as `get_matched_publications` from
`on_data_available`.

---

## DCPS

**History cache stores bytes, not typed structs.**
Both writer and reader caches hold serialized CDR payloads (`[]const u8`). Reasons:
1. NACK retransmit wraps cache bytes in DATA — no re-serialization needed.
2. One CDR payload serves all matched readers (no-security path).
3. The loan/zero-copy read API only makes sense with stored bytes.
4. DATA_FRAG reassembly accumulates byte fragments; no typed object until complete.
5. XTypes type evolution: a reader may hold a different schema version and deserialize
   with its own schema.

**Per-change heap allocation for history cache.**
Simple, correct, easy to audit. Future upgrade path: slab/pool per topic (bounded
fragmentation) or ring-buffer of fixed-size blocks (embedded targets). Neither upgrade
requires changes to the `CacheChange` interface.

**ContentFilteredTopic and QueryCondition: reader-side evaluator, not writer push-down.**
The SQL-subset parser/evaluator is local to the reader side and uses a `FieldAccessor`
provided by typed code. `ContentFilteredTopic` filtering runs before samples enter the
reader pending queue when the type has registered `TypeSupport.get_field`; `QueryCondition`
expressions run at `read()` / `take()` time using the same accessor. Without a field
accessor, expressions pass samples through. Writer-side or transport push-down remains a
future optimization if per-sample CPU cost becomes measurable.

**ContentFilteredTopic filter expression is changeable in place (extension, 2026-10-05).**
DDS fixes a CFT's filter expression at creation and only lets its parameters change, so
changing the expression means replacing every reader on it (re-matching, losing untaken
samples, repeating the reliable-readiness handshake). `zzdds::ContentFilteredTopic::
set_filter_expression(expression, parameters)` replaces both in place, as other
implementations' equivalent extensions do. The new expression is parsed and the
parameters copied first, so a malformed expression returns BAD_PARAMETER and out of
memory returns OUT_OF_RESOURCES with the filter unchanged; the swap then happens under the
CFT's existing lock, so each sample is evaluated against either the old or the new filter.
It applies to samples received afterwards; samples already in a reader are not
re-filtered. An empty expression passes every sample. `get_filter_expression` returns a
borrowed pointer, so replaced expression strings are kept until the CFT is deleted (one
per change). Filtering is reader-side only, so nothing is re-announced; writer-side
push-down would have to re-announce the reader's content-filter property.

**`DataReader.read()` semantics: copy first, loan upgrade path preserved.**
`readRaw()` is non-destructive: marks samples `READ_SAMPLE_STATE` in-place, returns
clones. The zero-copy loan upgrade path is preserved — no API changes needed when
`loan()`/`return_loan()` are added. **Confirmed true**: the raw/loan API redesign
(2026-08-22, `docs/design/raw-loan-api.md`) added real loan-mode read (`take_raw`/
`read_raw` with `cdr_payloads._maximum == 0`, `return_loan_raw`) and a new write-loan
(`loan_raw`/`publish_loan_raw`/`return_loan_raw`) as a genuinely separate pin/refcount
mechanism (`reader.zig`'s `pinSamplesForLoan`/`takeSamplesForLoan`, `EntityQuiesce`-modeled)
sitting alongside `readRaw`/`takeFiltered`'s existing copy semantics, exactly as predicted
— `readRaw`'s own copy-returning behavior was untouched.

**Loans are raw *bytes*, not zero serialization (2026-08-27).** `take_raw`/`read_raw`/
`loan_raw` let the application serialize directly into, or read directly out of, an internal
CDR buffer — that saves the marshaling-boundary copy, and the bytes are still CDR. A loan
that hands back a pointer to an unserialized, fixed-layout native struct (as ROS2 RMW's
POD-only loan contract wants) is **out of scope**: it is fundamentally at odds with IDL as a
platform-agnostic data representation, and with the QoS, security, and RTPS wire assumptions
the rest of the stack relies on. Applications needing that class of performance should use a
mechanism that doesn't carry representation-independence, QoS, or security. Using SHMEM for
History Cache *storage* (still CDR) and a SHMEM transport alongside UDP/TCP remain possible
future work; neither implies zero serialization. See `docs/design/raw-loan-api.md`.

**QoS incompatibility notification: listener callbacks and StatusCondition, both.**
Per DDS spec §2.2.4. `on_offered_incompatible_qos` / `on_requested_incompatible_qos`
listeners are called; the corresponding `StatusCondition` is also set.

**RELIABLE readiness (`on_reliable_reader_ready`): separate listener interface,
listener-only, no StatusCondition.**
`on_publication_matched` fires on bare SEDP discovery per spec; users actually want "I can
write now and expect delivery," which needs the AckNack/Heartbeat handshake. Rather than
changing `on_publication_matched`'s spec-implied semantics (a compliance regression), the
signal is a new, additive extended listener interface: `zzdds::DataWriterListenerEx :
DDS::DataWriterListener`, adding `on_reliable_reader_ready(reader_handle, is_ready)`, set via
a new `zzdds::DataWriter::set_listener_ex()` alongside the standard `set_listener()`. Both
setters populate the same unified storage (`DataWriterImpl.listener_ex`) so the two OMG
status callbacks and the extension callback are always dispatched from one place.

**Extended listeners installed at creation (2026-10-02).** `set_listener_ex()` only exists
on an already-created entity, but a remote endpoint discovered earlier matches the new one
inside `create_datawriter`/`create_datareader`, so a listener installed afterwards can miss
`on_publication_matched`/`on_subscription_matched` and the reliable-ready callbacks. DDS does
not replay earlier status changes to a later listener, so zzdds doesn't either. Instead
`zzdds::Publisher::create_datawriter_ex()` and `zzdds::Subscriber::create_datareader_ex()`
take the extended listener and mask, mirroring the standard `create_*` signatures; the C
binding reaches them through `DDS_Publisher_as_zzdds_Publisher` /
`DDS_Subscriber_as_zzdds_Subscriber`. (The spec alternative, `autoenable_created_entities =
FALSE` then `set_listener_ex()` then `enable()`, also works.) Topics, conditions and waitsets
need no counterpart: they have no extended listener.

Per-proxy correlation state: `ReaderProxy.first_sent_hb_first_sn` (recorded once, at match
time, from the firstSN the initial Heartbeat to that proxy will carry) and
`protocol_ready: bool` (sticky). A RELIABLE proxy becomes ready when an incoming AckNack's
`nack_set.base` (next-expected SN) reaches that floor — deliberately `base`, not
`highest_sn` (cumulative ack): for an empty-cache writer the floor is 1 (the empty-Heartbeat
convention), which `highest_sn` can never reach since nothing was ever written, but a
caught-up reader's AckNack still legitimately reports `base=1` ("I have nothing, next
expect SN 1"), which correctly satisfies the handshake. BEST_EFFORT proxies never AckNack,
so they become ready immediately at match instead. The callback fires from
`StatefulWriter`/`handleAckNack` and `addMatchedReader` only after `mu` is released, mirroring
the existing `probe_result_fn` liveness-probe pattern.

Deliberately **not** wired into `DDS.StatusMask`/`StatusCondition`/waitset: this is a vendor
extension signal, not an OMG-defined status kind, and inventing a vendor-reserved
`StatusMask` bit was judged out of scope for this feature. Listener-only, matching the
decision's own framing ("add a new listener interface/method", not "add a new status kind").

Implementing this required a zidl generator fix: cross-module `@callback interface`
inheritance (a `zzdds.idl` callback interface inheriting a `dcps.idl` one via `import`) had
never been exercised before and silently dropped the base's methods. See `zidl/CHANGELOG.md`
and `zidl/docs/decisions.md` for the generator-side fix; it also uncovered that entity interfaces share
the same flattening code, which would have required unrelated new work in
`c_abi/extensions.zig` and hit an existing C++ backend limitation
(`error.MultipleNativeHandleBases`) — the zidl fix is deliberately scoped to only fill
cross-module content for `@callback` interfaces, leaving entity interfaces' cross-module
bases exactly as before (unexercised, matching today's shipped behavior).

**Coherent sets: implement RTPS 2.5 §8.7.6 as written.**
- *Wire format.* Each sample of a set carries `PID_COHERENT_SET` (0x0056), the writer SN of
  the set's first sample. In GROUP scope each also carries `PID_GROUP_SEQ_NUM` (0x0064),
  `PID_GROUP_COHERENT_SET` (0x0063, the group sequence number of the group set's first
  sample, which identifies the set) and `PID_WRITER_GROUP_INFO` (0x0065). The parameter
  ids are pinned by a byte-level builder test: from 2026-06-20 to 2026-10-07 they were
  0x0039/0x0038 and nothing noticed, since a round trip through zzdds's own parser passes
  with any value. Every reader gets this form, whatever its vendor: §8.7.6 makes the
  three parameters mandatory, and a reader that stalls on them is not accommodated by
  leaving one out (see `implementation_status.md`).
- *End of a set.* A set ends only on what §9.6.4.2 defines: an end marker (a DATA without
  a payload), a sample of another set, or a sample without `PID_COHERENT_SET`. A HEARTBEAT
  does not end one: it says which samples the writer has, and writers that send samples as
  they are written send HEARTBEATs mid-set (committing on them split sets; it caused most
  `dds-rtps` `CoherentSets_10/11/12/19/20/21` failures with zzdds subscribing, see
  `implementation_status.md`). In GROUP scope every writer of the publisher sends an End
  Coherent Set marker, even one with nothing in the set.
- *End markers are history, not wire-only.* The writer keeps each marker, resends it on
  NACK and replays it, until its set's samples have left the cache (§8.7.6) and every
  reliable reader acknowledged it. A GAP for a marker would leave the reader unable to
  tell whether the set before it is complete. Markers waiting only on acknowledgements
  are capped at 1024 per writer; a marker whose set is still cached is never dropped.
- *Completeness by sequence number.* A writer's set is complete when every SN from its
  first sample to the change that ends it arrived. Samples the reader drops itself count
  as arrived (§8.7.6 removes content- and time-filtered samples from what must arrive), so
  the reader tracks each change before filtering it. Incomplete sets are discarded,
  including a late joiner's partial first set.
- *GROUP assembly by id.* The subscriber keys each part by (publisher, group set id) and
  exposes a group set once every writer of that publisher matched to it is done with the
  set, from match time on, so a part still in flight is not mistaken for none. A part
  already arriving holds its set back however long it takes (unmatching ends the wait);
  a writer with nothing in progress stops holding sets back after 5 s idle. Parts that
  arrived before their writer's match completed are re-keyed to its publisher at match,
  and every group set waits until then. Writers that send no group set id are paired by
  position, as before. Not implemented: group ordered access's HEARTBEAT and GAP group
  fields (§8.7.5) and checking `PID_WRITER_GROUP_INFO` against discovery.
`CoherentSets_8` passes.

**Listener hierarchy fallback (DDS 1.4 §2.2.4.1.5): reader/writer own listener first,
then Subscriber/Publisher, then DomainParticipant — every level's `listener_mask`
respected, not just field-nullability.** Closes a real conformance gap: previously each
entity's listener was fully independent, so a `DataReader`/`DataWriter` with no listener
installed never had its `Subscriber`/`Publisher`'s or `DomainParticipant`'s listener
consulted even if one was installed for the same status. A new `src/util/listener_fallback.zig`
(`tryDispatch`/`peek`, comptime over the callback field name) is shared by
`DataReaderImpl.dispatchListener` → `SubscriberImpl.dispatchReaderFallback` →
`DomainParticipantImpl.dispatchFallback`, and symmetrically
`DataWriterImpl.dispatchListener` → `PublisherImpl.dispatchWriterFallback` →
`DomainParticipantImpl.dispatchFallback` (one shared terminal function — participant has
one box/mask for every status kind, widened over `Topic`/`Publisher`/`SubscriberListener`).
Mask semantics: a level is skipped unless *both* its own `listener_mask` includes the bit
*and* the relevant callback field is non-null — mirrors the gating every dispatch site
already applied to the origin entity, just applied uniformly at every level in the chain,
rather than treating the parent levels as field-nullability-only.

`WaitSet`-style factory-less entities aside, the parent-lifetime safety assumption ("the
Subscriber/Publisher/DomainParticipant a reader/writer downcasts to is still alive") holds
not because zzdds enforces DDS's `PRECONDITION_NOT_MET`-on-live-children precondition (it
doesn't — `delete_subscriber`/`delete_publisher`/`delete_participant` silently cascade,
tearing down every contained child synchronously) but because that cascade never frees the
parent's own storage until every child's `deinit()` (which itself blocks on the child's own
`EntityQuiesce` until any in-flight dispatch, including a fallback walk touching the parent,
completes) has returned — confirmed by reading `participant.zig`/`subscriber.zig`/
`publisher.zig`'s `deinit()` directly, not assumed from spec text.

Two real bugs found only via a real crash/test-failure, not by inspection: (1) test
fixtures and other standalone-constructed entities set `.subscriber`/`.publisher`/
`.participant` to `nil.nil_subscriber`/etc. (a real, first-class sentinel — see
`nil.zig`'s `isNil`) rather than a live parent; the fallback downcast crashed on it until
guarded with `nil.isNil(...)` checks at every hop. (2) The six/four status-with-counters
dispatch sites (`on_sample_rejected`, `on_requested_incompatible_qos`,
`on_subscription_matched`, `on_sample_lost`, `on_liveliness_changed`,
`on_requested_deadline_missed` in `reader.zig`; `on_publication_matched`,
`on_offered_incompatible_qos`, `on_offered_deadline_missed`, `on_liveliness_lost` in
`writer.zig`) still had their pre-fallback `if (self.listener_mask & bit != 0)`/`if (fire)`
gate wrapping the whole block — including the new fallback call — so the fallback chain
was unreachable whenever the origin entity's own mask was clear, defeating the fix for
every status except the simpler `on_data_available` sites. Fixed by making the whole
dispatch chain (`tryDispatch`/`dispatchListener`/`dispatchReaderFallback`/
`dispatchWriterFallback`/`dispatchFallback`) return `bool` ("did anything in the chain
actually receive it"), always attempting dispatch, and gating each site's
change-counter reset (`_total_change`/`status_changes`) on that return value instead of
the origin's own mask — also fixing a latent staleness bug the old gate masked: those
sites hardcoded `total_count_change = 1`/`delta` instead of the accumulated
`self.*_total_change` field, which only ever matched by coincidence because the old gate
guaranteed the field was always freshly reset before the next event.

New regression coverage: `test/dcps/listener_fallback_test.zig` (reader→Subscriber,
reader+Subscriber→DomainParticipant, reader's-own-listener-wins, writer→Publisher), using
real two-participant `IntraProcessDelivery` trees (not stub vtables) so parent
back-pointers are genuine. Confirmed to actually catch the bug by deliberately reverting
`DataReaderImpl.dispatchListener` to its pre-fix (no-fallback) form once and observing two
of the four tests fail with the expected `.none` result, before restoring. Full
`zig build test`/`test-tsan`/`test-bindings -Dc-binding=true -Dcpp-binding=true
-Djava-binding=true` green throughout.

*Superseded in part (2026-10-14): a plain status is claimed before its callback, not reset
after it.* The ten status notifiers above no longer dispatch and then reset the change
fields when the dispatch returned `true`: an update that landed during the callback was
erased by that reset, and a getter called inside the callback saw the status not yet
reset, against DDS 1.4 §2.2.4.2.1 ("the status is reset prior to calling the listener").
Each notifier now resolves the callback first (`resolveListener`, walking the same chain
through `resolveReaderFallback`/`resolveWriterFallback`/`resolveFallback`, returning a
`listener_fallback.Resolved` that holds the winning level's listener box and, from a
Subscriber or Publisher, that entity's `quiesce` until released). Then, under the
entity's `mu`, it updates the status, snapshots it, and, if a callback was resolved and
the status is still changed, resets it (`claimStatusLocked`); it invokes the callback
after unlocking. That is the claim boundary of
`design/concurrency/listeners.md#status-ordering-requirements`. Where the update and the
claim are separate critical sections (`on_liveliness_changed`, whose callers update the
counts; `on_sample_rejected`, deferred to the reader's flush), the changed bit decides:
a getter in between has reset it, so nothing is claimed. Every liveliness update site
therefore sets the bit itself. `PublisherImpl.dispatchWriterFallback` and the writer's
`dispatchListener` were removed. `on_data_available` is claimed the same way since
2026-10-18 (`DataReaderImpl.dispatchDataAvailable`; see the CHANGELOG), and the reader's
`dispatchListener` is gone too. The listener resolved is the
one installed when the notifier started; a `set_listener` racing it is not yet withdrawn
(listeners.md's replacement rules are shared-runtime work). Tests:
`test/dcps/status_claim_test.zig`, one per status, each failing against the previous
code.

**SPDP liveness probe: EMA interval + 3× silence threshold, directed SEDP HBs.**
When `FinalInstanceState_2` requires detecting participant exit without a BYE (e.g.,
RTI Connext announces `lease_duration=100s` and exits silently), a poll-based lease
timeout is too slow. The probe design: SPDP tracks inter-announcement intervals via an
EMA (`observed_interval_ns`); silence ≥ `min(3 × observed_interval, 5s)` triggers a
directed non-final HEARTBEAT to the peer's SEDP reader proxies via the SEDP reliable
channel. An ACKNACK within the probe deadline (~1s) confirms liveness; no response
triggers eviction and `on_participant_lost`. The SEDP writer only reports the timeout:
SPDP evicts the participant if the probe is still outstanding, so a re-announcement that
answered it first keeps both the participant and its proxies. Losing a participant, by
probe, lease expiry or BYE, drops its SEDP and WLP built-in proxies too, so a rediscovery
matches them afresh and its endpoints are announced again. A peer that did not lose this
side keeps its record of the last ACKNACK count it acted on, so a reader's ACKNACK count is
one counter for the whole reader, as a writer's HEARTBEAT count is, and does not restart
when a writer is matched again. Lock ordering:
`spdp.lifecycle_mu` → `spdp.mu` → `writer.mu`; `lifecycle_mu` is held from a participant's
addition to or removal from the known set until the callbacks reporting it return, so
DCPS and SEDP see discoveries and losses in order. Probe callbacks are fired after
releasing `writer.mu`.

**Instance and entity handles are allocated, not hashed (2026-11-18).**
Folding a 16-byte key hash or GUID into a 31-bit handle (`keyHashToHandle`,
`guidToHandle`, `topicToHandle`) lets distinct instances or entities share a handle, and
per-instance QoS then treats two instances as one. Hashing was never a decision; it dates
from the initial commit. Handles come instead from registries: a key-to-slot hash map
(`std.AutoHashMap`, default hashing) plus a dense slot array, owning both directions. A
handle is `(generation << 22) | (slot + 1)`: positive, never `HANDLE_NIL`, at most
4,194,303 live entries, and a stale handle is detected until its slot has been reused 512
times (slots are reused first in, first out). Each DataReader and DataWriter has an
instance registry, as the spec scopes instance handles to the entity; each participant
has one registry for every entity it names, local or discovered, which built-in readers
use too, so the built-in topics, `get_matched_*`, `ignore_*` and
`SampleInfo.publication_handle` agree. A registry is guarded by the lock of the tables it
replaces and bounded by RESOURCE_LIMITS `max_instances` where that applies. `ArrayHashMap`
was rejected: its index cannot serve as a handle once entries are removed, and it was
slower from 100,000 entries. Study, measurements and order of work:
[`design/handle-registries.md`](design/handle-registries.md).

**An instance keeps its key for `get_key_value`, not its first sample.** DDS 1.4
§2.2.2.4.2.9 and §2.2.2.5.3.29 fill a key holder's key fields for any instance the writer
or reader knows, so zzdds keeps each instance's key once, the first it gets, and never
replaces it (`src/dcps/key_value.zig`). In order of arrival:
- the key-only CDR `register_instance` passes (`zzdds_register_instance_raw`);
- the key-only CDR of a dispose or unregister, written or received, which zzdds already
  treats as key-only (RTPS sends it as a serialized key; the reader hashes it with the
  key-only hash function);
- the first alive sample's, projected to key-only by the type's key projection
  (`TypeSupport.key_projection`; `zzdds_set_key_projection` from C), which zidl's generated
  typesupport provides;
- otherwise the first alive sample whole, flagged so, for a type without a projection (a
  hand-written typesupport such as rmw_zzdds's, or none).

`get_key_value` returns the key with that flag, and a binding decodes it with its key-only
decoder or its selective one. Keeping the key rather than the sample keeps an instance's
memory, and the copy `get_key_value` makes, to the key's size. A projection is installed
apart from the registration, with its own reference-counted context: the participant holds
one reference, and each writer and reader another from its creation until it is freed. A
registration can be replaced and its context freed, and a writer can still be projecting a
sample as its participant is deleted, while the projection's context lives on. The first
projection a type gets is kept. With XTypes type
information zzdds could project keys itself, leaving the whole-sample fallback for types it
has no description of. An instance keeps its key until it is forgotten (below).

**Writers and readers forget instances as DDS 1.4 lets them (2026-11-22).** A DataWriter
forgets an instance it unregisters (§2.2.2.4.2.7); its history keeps what it wrote. A
DataReader forgets one once it is not alive, no matched writer has it registered, and none of
its samples is cached, queued or in a coherent set (READER_DATA_LIFECYCLE, §2.2.3.22: a
reader may reclaim an instance with no writers whose samples are all taken). A disposed
instance whose writer still has it registered is kept, because that writer may write it
again and its `disposed_generation_count` must carry on. Telling these apart needs the
unregister on the wire, so an unregister under `autodispose_unregistered_instances` is sent
as dispose and unregister together (PID_STATUS_INFO 0x3) rather than as a dispose, and a
reader receiving 0x3 makes the instance NOT_ALIVE_DISPOSED and stops counting the writer.
The registries' generations keep a forgotten instance's handle from naming whatever later
takes its slot. RESOURCE_LIMITS `max_instances` bounds each registry, so on a reader it
counts the instances held, not those with samples queued. A reader checks its candidates
(instances that became not alive or lost a writer) as each read or take ends, after the
samples' ranks are set, rather than at every place a sample leaves its cache.
READER_DATA_LIFECYCLE's autopurge delays, which forget an instance whose samples are not
taken, are below (2026-11-23).

**`autodispose_unregistered_instances` defaults to TRUE (2026-11-23),** as DDS 1.4
§2.2.3.21 says, through `@default(TRUE)` in `idl/dcps.idl`, so every binding's
zero-initialized or default-constructed `DataWriterQos` has it, not only the Publisher's
default. An unregister then disposes the instance too, and readers see NOT_ALIVE_DISPOSED.
Examples that unregister to show NOT_ALIVE_NO_WRITERS turn it off, as the OMG
interoperability suite's `shape_main` does.

**A DataReader applies READER_DATA_LIFECYCLE's autopurge delays on its timer
(2026-11-23).** Once an instance has been NOT_ALIVE_NO_WRITERS for
`autopurge_nowriter_samples_delay`, or NOT_ALIVE_DISPOSED for
`autopurge_disposed_samples_delay`, the reader drops its queued samples, read or not, and
forgets it unless a writer still has it registered or a coherent set not yet given to the
application holds a sample of it (§2.2.3.22). The delay counts from when the instance
entered that state; becoming alive again stops it. Samples a coherent set held at the delay
go once `begin_access` gives them to the application; if the set is discarded instead, the
instance is purged then. The reader's timer check does this, as
it does DEADLINE and LIVELINESS, so an application that never reads still has the memory
back. A zero delay means never, as DURATION_INFINITE does, which DDS 1.4 makes the default:
the generated policy is zero-initialized, and zero meaning "at once" would drop every
not-alive sample of a reader made from a default-constructed QoS before the application
could see it. A reader's DEADLINE treats zero the same way.

**Deleting a DataWriter unregisters its instances, and a RELIABLE one waits up to
`max_blocking_time` for them to be acknowledged (2026-11-23).** DDS 1.4 §2.2.2.4.1.6 says
deleting a writer unregisters its instances, so under `autodispose_unregistered_instances`
its readers see them disposed. `delete_datawriter`, `delete_publisher` and both
`delete_contained_entities` write an unregister for each instance the writer has
registered, carrying its key-only CDR where the writer has it and its key hash alone
otherwise, before the protocol writer is
destroyed and discovery withdraws it. A reader may learn of the withdrawal first: discovery
traffic and user data arrive on different ports, and in-process discovery acts at once
while data is queued. It then drops the unregisters, and sees the writer lost and its
instances NOT_ALIVE_NO_WRITERS whatever the policy. So a RELIABLE writer waits for its
matched readers to acknowledge them before it goes, for up to RELIABILITY
`max_blocking_time`, the bound it already puts on a blocking write. That bound keeps an
unresponsive reader from holding delete up longer than the application allows a write; a
reader that has not acknowledged by then may see the writer lost instead. A BEST_EFFORT
writer sends them once and does not wait, and so does a writer deleted in a turn of a
hosted runtime, as from a listener: that worker may be the one to process the
acknowledgments, and it cannot help as a manual runtime's waiter does. A writer in its
Publisher's open coherent set writes none: they would be held in the set, which it can no
longer complete and its readers discard with it, so they see it lost. Any other writer
first sends what it holds, as `resume_publications` does: what a suspension held, perhaps
one resumed while a set it was created too late to join was open, which `resume_publications`
leaves held. Writers torn down with their participant by the factory's teardown write none
either, as its discovery and reception have stopped by then; `delete_participant` itself
refuses a participant that has entities.

**What a disabled entity takes follows DDS 1.4 §2.2.2.1.1.7, the same for every entity.**
That section lets a disabled entity take: setting and getting its QoS, default QoS and
listener; `get_statuscondition`; factory operations; `get_status_changes` and the other
get-status operations; and lookups. It adds that deleting a disabled entity through its
factory is legal. Every other operation returns NOT_ENABLED. Each class's own section
(§2.2.2.2 to §2.2.2.5) restates this more narrowly and unevenly: the Publisher's exempts
`create_datawriter` and `delete_datawriter`, the Subscriber's only `create_datareader`,
and none mentions status getters, lookups, conditions or `delete_contained_entities`.
Those lists say other operations "may" return NOT_ENABLED, so following the general rule
satisfies both. zzdds reads them as incomplete restatements of it, and the Subscriber's
missing `delete_datareader` as an omission. So, on every entity:
- factory operations are taken: every `create_*` and `delete_*`, conditions included,
  and `delete_contained_entities`;
- lookups are taken: `lookup_topicdescription`, `find_topic` (which finds local topics
  while discovery is not running), `lookup_datawriter`, `lookup_datareader`,
  `lookup_instance`, and the `contains_entity` extension;
- get-status operations are taken, and return the initial status, which does not change
  while the entity is disabled;
- anything else returns NOT_ENABLED. An operation with no return code says so the way
  it reports any failure: `register_instance` returns HANDLE_NIL. Getters of a name, an
  owner or a related entity (`get_participant`, `get_topic`, `get_name`, ...) are not
  gated: they cannot fail.

---

## Logging and Tracing

**Two independent observability systems.**
1. `std.log.scoped` — diagnostic text. Compile-time scope/level filtering via
   `scope_levels`; runtime override via `logFn`. Scopes: `zzdds_rtps`, `zzdds_spdp`,
   `zzdds_sedp`, `zzdds_transport`, `zzdds_dcps`.
2. `src/trace.zig` — structured RTPS wire events. Comptime-gated by `-Dwire-trace`;
   `Tracer` is zero-size and all calls are dead-code eliminated when disabled. In a
   `-Dwire-trace` build, each participant's `[trace]` config picks the sink (stderr,
   stdout or a file), scope (discovery, user endpoints or both), format and participant
   filter. The build flag decides cost; configuration decides behavior, and works from
   every binding. A Zig application may supply its own `Sink` instead
   (`setTraceSink`). NDJSON or text output.

These are independent because diagnostic logging and wire tracing have different
audiences (developers vs. protocol analyzers) and different verbosity profiles.

---

## Configuration

**No env vars; no merge precedence — `create_participant`/factory calls always use exactly
the config object they're handed.** `resolveParticipantConfig()`/`resolveParticipantConfigFrom(alloc,
path)` and `resolveProcessConfig(alloc)`/`resolveProcessConfigFrom(alloc, path)`
(`src/config/resolve.zig`) each just return a concrete struct — defaults, or defaults with a
named TOML file applied over them. There is no further merging once you have that struct:
customizing it from there is plain field mutation, not a separate "programmatic overrides"
layer. Two things ruled this out on purpose:
- **No programmatic-overrides input type.** The only case where a separate overrides-as-input
  earns its keep over direct field mutation is "re-resolve repeatedly with sticky pins" (e.g.
  config-file hot-reload) — not planned, so it would be pure complexity with no payoff.
- **No environment variables at all.** Env vars are one value per process; `DomainParticipantConfig`
  is inherently per-participant/per-factory, and this codebase explicitly supports many of each
  per process — a flat env var has no way to say which one it's talking about. An app that wants
  env-driven tweaks reads them itself and mutates the resolved struct, same as any other override.

`resolveParticipantConfigFrom`/`resolveProcessConfigFrom` propagate every failure (missing file,
malformed TOML, a value that doesn't fit its field) — nothing is silently swallowed for an
explicitly-named path. The zero-arg `resolveProcessConfig` is the one exception: it tries
`./zzdds.toml`, and only `FileNotFound`/`AccessDenied` fall back to defaults; a file that
*exists* but fails to parse is still a real, propagated error, since that's far more likely a
real mistake than an intentional absence.

Process-wide config (`src/config/process.zig`) is a deliberate, singular exception to this
codebase's "not a singleton" stance (`factory.zig`'s own doc comment) — a process genuinely has
exactly one ambient environment/filesystem, unlike a `DomainParticipantConfig`. Creating a factory
lazily resolves and installs it at most once per process if the app never called
`zzdds_process_configure()` itself, then seeds the new factory's default participant config from it.

TOML itself has no null literal, by design (it's a config format, not a general data-interchange
one — that's also why there's no OMG-style "IDL-to-TOML" spec the way there is for XML/JSON).
A field you want left at its default is simply omitted from the file; there is no `= null`
override syntax.

The TOML (de)serialization code itself isn't hand-written: `zidl`'s `--zig-generate-toml-config`
backend flag generates `applyToml(alloc, table: anytype) !void` per IDL struct directly from
`idl/zzdds.idl`, so config coverage can never lag the schema the way a hand-maintained parser
could. `table` is duck-typed (`anytype`) — `zidl` has no compile-time dependency on any concrete
TOML parser; `zzdds`'s own `src/config/toml.zig` (a generic value-tree tokenizer, replacing the
old schema-specific `file.zig`) is what actually implements the expected accessor contract
(`getString`/`getBool`/`getInt`/`getFloat`/`getTable`/`getStringArray`).

**GUID prefix strategy: `.random` default, `.host_based` optional.**
`.random`: 12 OS-entropy bytes on supported platforms, with a clock/counter fallback on
unsupported targets. `.host_based`: process start timestamp + PID + counter — useful for
Wireshark correlation and deterministic tests. Both paths embed `ZZDDS_VENDOR_ID` into
`guidPrefix[0..2]` (RTPS §9.3.1.5); see `src/util/guid_gen.zig`.

---

## Build System

**Conditional compilation via build options, not runtime flags.**
`-Dipv4`, `-Dipv6`, `-Dinterface-monitor`, `-Dwire-trace`,
`-Dxtypes` (with `-Dtype-lookup` under it), `-Dbuiltin-types`, `-Dcontent-subscription-profile`. A flag decides only whether code is
compiled in; once it is, what it does at runtime is configuration (the wire trace's
filter, for one, is a config setting, not the former `-Dguid-filter` flag). Dead-code elimination removes unused
paths at compile time — no runtime overhead, no `#ifdef`-style branching at call sites.

---

## Versioning / Releases

**Pre-1.0: no source- or ABI-compatibility guarantee across releases.**
Any release may change the Zig API, the C ABI (`zzdds_c.h` + the zidl-generated C/C++
surface), the QoS/config schema, or the prebuilt-bundle layout — without a deprecation
cycle. The C ABI in particular is expected to stay in flux until both zzdds and Zig itself
mature toward a 1.0, which is a long way off. `--runtime-version <N>` (see
`language-bindings.md`) is deliberately unimplemented until there is a stable tier to pin;
there isn't one yet, and declaring one is not a near-term goal.

**Consumers pin an exact release.** A tag is `vX.Y.Z-zig.A.B.C` (package version + the
exact Zig toolchain it was built with — enforced in `release.yml`). Pin the exact tag for
`zig fetch`, or the exact per-platform bundle tarball for C/C++ / CMake consumers. Do not
track a branch or a version range.

**Downstream middleware owns its own compatibility mapping.** A consumer that re-exports
zzdds through its own stable-ish surface (e.g. an `rmw_zzdds`) is responsible for pinning a
specific zzdds release, carrying its own version/build metadata, and absorbing zzdds ABI
churn behind its own boundary — not for expecting zzdds to hold an interface for it.
