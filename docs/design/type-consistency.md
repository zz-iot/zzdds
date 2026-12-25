# Type consistency: TypeLookup client and matching on type identity

Status: accepted 2026-12-20; phases 1 (assignability) and 2 (TypeLookup client) done, phase 3
(matching) in progress. Targets DDS-XTypes 1.3; section numbers below are 1.3's.

## Where things stand

- Generated type supports register their type's metadata (TypeInformation plus the
  TypeObjects it lists) in the participant's registry (`src/xtypes/metadata.zig`).
- SEDP announces it as `PID_TYPE_INFORMATION` on writers and readers, and keeps a remote
  endpoint's blob (`type_info_cdr`).
- The TypeLookup server and client (`src/discovery/type_lookup.zig`,
  `src/xtypes/type_lookup.zig`) answer peers' getTypes and getTypeDependencies from the
  registry, and fetch peers' types.
- Matching decides each writer and reader pair on their types (section 3), and counts
  INCONSISTENT_TOPIC from that.
- DataReaderQos's `type_consistency` (TypeConsistencyEnforcementQosPolicy) is each local
  reader's policy, at 1.3's defaults unless set.

## What 1.3 asks for

§7.6.3.4.2 decides whether a DataWriter and DataReader on topics of one name may
communicate, in two steps:

1. If both specify a type, the reader's type must be assignable from the writer's
   (§7.2.4.4) when the reader allows type coercion, or equivalent to it (§7.3.4.7)
   when it doesn't. `prevent_type_widening`, `ignore_sequence_bounds`,
   `ignore_string_bounds` and `ignore_member_names` adjust the assignability rules.
2. If either lacks one, the type names must be equal. This step fails when
   `force_type_validation` is set.

If either step fails, the endpoints don't communicate, and both Topics get
`INCONSISTENT_TOPIC`. Both sides run the algorithm themselves and must reach the same
answer.

§7.6.3.4.1 sets the default kind to ALLOW_TYPE_COERCION. A remote endpoint that announces
no policy is taken as DISALLOW_TYPE_COERCION, so that a conformant participant and one
without XTypes reach the same answer.

With TypeInformation, equal hash identifiers prove the types equivalent, with no
lookup. Assignability between different identifiers needs both TypeObjects, so the
remote ones are fetched with TypeLookup (§7.6.3.3.4).

## Proposal

### 1. TypeLookup client

A participant adds the request writer and the reply reader. They are advertised in its
BuiltinEndpointSet and matched against peers' server endpoints as the server pair is.

- **Requests.** When matching asks about a remote endpoint whose minimal identifier
  differs from the local endpoint's (section 3), the client asks the remote endpoint's
  participant with getTypes:
  - first for the type and the dependencies its TypeInformation lists;
  - then for whatever the TypeObjects received name that neither the registry nor the
    cache has, a component as a whole;
  - and so on, at most `max_rounds` times.

  getTypes alone reaches the whole type, so getTypeDependencies isn't used: the walk
  needs no continuation points, and a short dependency list costs only another round.
  `instanceName` names the participant, and the `SampleIdentity` is the client's own.
  An identifier already asked of a peer isn't asked again while that request waits.
  The participant keeps each discovered endpoint's TypeInformation, so endpoints
  discovered before their Topic's local type was registered are compared once it is.
- **Replies.** The client keeps replies whose related `SampleIdentity` is its own and
  that come from the participant asked. Large replies arrive fragmented: the reply
  reader reassembles them, up to the cache's size.
- **Checks before use.** Each TypeObject must match its identifier: the first 14 bytes
  of its MD5 (§7.3.4.9.2). A component's members are checked together, rebuilt with
  the component's hash zeroed and hashed as one TypeObjectSeq. What doesn't match is
  dropped. The registry doesn't check this; the client does.
- **Complete replies.** A server asked for minimal identifiers may send complete
  TypeObjects instead, with `complete_to_minimal` saying which minimal identifier each is
  of (§7.6.3.3.4.2); at least one implementation does by default. The client keeps them,
  checked against their complete identifiers, and derives the minimal TypeObjects
  (`src/xtypes/minimize.zig`): names become name hashes, details and annotations are
  left out, and identifiers inside become those of the minimal TypeObjects derived
  for the types they name. Those come from the complete TypeObjects those types have,
  asked for by complete identifier when neither the registry nor the cache has them.
  A component is derived whole, built with a zero hash and hashed as for checking.
  Derived TypeObjects hash to their own identifiers by construction. One that isn't of
  the identifier the server said is an invalid comparison. A pair for an identifier
  not asked of that server is ignored.
- **Big-endian replies** are dropped and logged: their TypeObjects are big-endian too,
  while their identifiers hash the little-endian encoding. No implementation tested
  sends them.
- **Cache.** Remote TypeObjects are kept per identifier, with the participants that
  supplied them. An entry is dropped when its last such participant is lost. Total size
  is capped, as the reply writer's depth is.
- **Retries.** A request without a reply is resent with doubling backoff, up to 16 s
  between attempts, while its peer remains: matching waits on it (section 3). A resend
  is the same request, with the same `SampleIdentity`, so a late reply to an earlier
  attempt still answers it.
- **Room.** At most `max_wants` remote types wait to be fetched, and at most
  `max_wants_per_peer` of one participant's, so a peer that never answers can't hold up
  the others. A participant with a type refused for want of room is told, as if its types
  were judged, once a waiting type leaves, so its pairs ask again.
- **Peers without a server.** A peer whose BuiltinEndpointSet lacks the server bits is
  never asked: its types are unresolved.

### 2. Assignability

A new `src/xtypes/assignability.zig` judges is-assignable-from over minimal TypeObjects,
local or cached. It's pure, with no participant state, and is tested directly. It covers:

- primitives
- strings, with bounds by policy
- enums and bitmasks
- aliases, resolved
- arrays and sequences: strongly assignable element types, bounds by policy
- maps
- structures, including inheritance, KeyErased member types, optional and
  must_understand members, keys, and member names compared through their minimal name
  hashes
- unions

SCCs are handled by assuming a pair being checked is assignable while it's on the stack.

Equivalence for DISALLOW_TYPE_COERCION is identifier equality.

Minimal TypeObjects can't express everything the rules consult, so the engine does not
judge `@ignore_literal_names` or `@non_serialized`. It is stricter than §7.2.4.4 in three
places: enumerations must share a bit bound (their serialized size follows it), bitsets
must be equivalent, and the key member rules apply to a member that is a key on either
side. 1.3 leaves EnumTypeFlag unused, so an enumeration that gives no extensibility takes
the other side's. 1.4 gives EnumTypeFlag IS_FINAL or IS_APPENDABLE, no flags meaning
appendable, but a 1.3 peer writes no flags for final enumerations too, and the wire
doesn't say which a peer follows; extensibility doesn't change an enumeration's
encoding. Each decision is bounded in nesting depth and in work, failing as
invalid past either, so a peer's types can't exhaust the stack or the CPU.

### 3. Matching

- **Readers announce `PID_TYPE_CONSISTENCY`** (0x0074) with XTypes: their QoS's
  `type_consistency`, by default 1.3's ALLOW_TYPE_COERCION, with `ignore_sequence_bounds`
  and `ignore_string_bounds` true and everything else false. A local reader judges the
  remote writers it pairs with by the same policy. It can't change once the reader is
  enabled (§7.6.3.4: not changeable). A Topic counts INCONSISTENT_TOPIC by the defaults,
  as it has no reader's policy to use. Its value is a short kind and the five booleans, 8 bytes with
  padding. Remote readers' values are parsed: a value with only the kind takes that
  kind's defaults, and an unknown kind is taken as DISALLOW_TYPE_COERCION, the stricter.
  DISALLOW_TYPE_COERCION sets the four assignability options (§7.6.3.4.1), but keeps the
  `force_type_validation` the reader sent, which step 2 applies under either kind.
- **Each pair is compared in its encoding version.** Appendable types are delimited only
  in encoding version 2 (§7.2.4.2), so a pair in XCDR1 is compared with that in mind:
  a reader of `sequence<P2>` can't read `sequence<P3>` there, where nothing marks where
  each element ends. The writer's offer decides: a remote writer's own, and for a remote
  reader, which may accept both, the local writer's. A Topic counts a remote reader as
  against a writer of its own `DATA_REPRESENTATION`. A remote reader's verdict can so
  differ between local writers of different representations.
- **A remote reader without `PID_TYPE_CONSISTENCY`** is taken as DISALLOW_TYPE_COERCION
  when it announces no TypeInformation, and at the 1.3 defaults when it does. This departs
  from §7.6.3.4.1, which says DISALLOW_TYPE_COERCION for any endpoint that announces no
  policy, so that a conformant participant and one without XTypes agree. A reader that
  announces no TypeInformation is matched by type name (step 2), so for it the two
  readings agree. A reader that announces TypeInformation supports XTypes, and some
  implementations that send it leave the policy out at their default, ALLOW_TYPE_COERCION,
  as most PL_CDR parameters are left out at their defaults. Others read a missing policy
  as ALLOW_TYPE_COERCION. Following §7.6.3.4.1 to the letter, zzdds would
  refuse a pair of assignable types that its peer matches, so the peer's reader would wait
  for data the zzdds writer never sends.
- **The type step** runs before the QoS check, wherever discovery matches a writer with a
  reader: on remote writer and reader discovery, when a local endpoint is announced, and
  when a QoS change is checked against discovered endpoints. A local endpoint's type is
  its Topic's.
  - Step 1 applies when both sides have type information: the local type's registered
    metadata and the remote endpoint's `PID_TYPE_INFORMATION`. Equal minimal identifiers
    match at once. Otherwise, a reader that disallows coercion doesn't match, as
    equivalent minimal types share an identifier. Otherwise the TypeLookup client is
    asked (`Discovery.typeJudgement`). An answer it has decides. Without one, the pair
    waits while the remote type is fetched and compared.
  - Type names are not compared when step 1 applies, so differently named types that are
    assignable match, as 1.3 says.
  - Otherwise (step 2), the type names must be equal, unless the reader forces type
    validation.
- **A waiting pair is not matched.** A pair matched by type name until the local type was
  registered is unmatched while it waits. Its QoS and partitions are still checked, so
  incompatible QoS is reported while it waits, and only once. Data from a remote writer
  whose pair waits is held, as `settleWriterLocked` holds it while a writer's matches are
  made, until the pair is decided or the data expires. That holds for a reader created
  after the writer was discovered too. When the client has judged types of a participant it tells
  discovery's `on_types_judged`. The participant then decides that participant's
  endpoints again, as their discovery did, from copies of their records (`rejudge`). It
  does the same for the endpoints on a Topic's name when the Topic's type is registered
  later.
- **Answers are kept** per remote type, local type, direction, reader policy and encoding
  version, while the remote participant remains, at most `max_decided` of them. Each
  remote endpoint's record keeps its own pairs' answer too (`TypeAnswer`), one per
  encoding version, as a remote reader may pair with local writers in both. An answer
  the client dropped isn't fetched again, and deciding a pair again doesn't unmatch it.
  Whether a remote reader's QoS was checked is kept per encoding version too. A
  request without a reply is sent again while the participant remains, with backoff up
  to 16 s. A remote type that can't be had is unresolved: its participant serves none, or
  it doesn't fit the cache, or it is still incomplete after `max_rounds` requests. Its
  pairs wait and never match. Malformed TypeObjects, or types beyond the engine's limits,
  make the comparison invalid, which fails step 1.
- **INCONSISTENT_TOPIC** counts each remote endpoint once on the local Topic of its name,
  when the type step finds it inconsistent with the Topic's type. This replaces the
  type-name comparison in `recordInconsistentLocked`. A remote writer is judged as a
  local reader of the Topic would judge it, and a remote reader with its own policy
  against a local writer of the Topic. The local endpoints of a Topic share its type, and
  its readers share one policy, so every pair a remote endpoint forms on the Topic gets
  the same verdict. Counting each endpoint once, not each pair, follows DDS 1.4 §2.2.4.1,
  which counts the inconsistent Topics discovered. zzdds discovers endpoints, not Topics,
  as before. A Topic created later counts the endpoints discovered already, whatever a
  deleted Topic of its name counted. Pairs that wait aren't counted.
- **In-process discovery** has no TypeLookup client, so pairs of differing identifiers
  wait there.
- **Without the TypeLookup service**, a participant can't compare types, so a pair whose
  identifiers differ is decided by type names, as if neither side had type information.
  Equal identifiers still match, and a reader that disallows coercion still refuses
  differing identifiers, since neither needs a fetch. The service is left out with
  `-Dtype-lookup=false`, or turned off for a participant with `xtypes.type_lookup_enabled
  = false`; turning it on in a library without it fails participant creation. A
  participant without the service doesn't advertise one in SPDP, so its peers find it
  serves no types, and their own pairs with it wait. This covers peers that announce
  TypeInformation whose identifiers differ from other implementations' and don't answer
  TypeLookup requests: the interop lanes run with the service off, where they check RTPS
  behaviour, not type evolution.
- **`-Dxtypes=false`** is the group flag: no type metadata, no TypeLookup service, and
  type-name matching.

### Phasing

This is one active PR per repo, in order:

1. **Assignability engine.** Unit tests only; no behaviour change.
2. **TypeLookup client and cache.** Remote types are fetched and logged, and matching is
   unchanged. It's tested zzdds against zzdds, with differing types, and against another
   implementation's ROS 2 participant.
3. **Matching.** `PID_TYPE_CONSISTENCY`, the waiting state, per-pair INCONSISTENT_TOPIC,
   and docs. Interop checked against implementations that send type information.

### Not in scope

- **TypeConsistencyEnforcementQosPolicy in QoS profiles.** It's set in code only, until
  XML profiles.
- **Several Topics of one name with different types in a participant** (§7.6.4).
- **Using fetched TypeObjects to compute key hashes** for the keyed-instance NIL gap.
