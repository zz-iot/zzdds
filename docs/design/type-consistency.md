# Type consistency: TypeLookup client and matching on type identity

Status: accepted 2026-12-20; phase 1 done (assignability), phase 2 in progress. Targets DDS-XTypes 1.3; section
numbers below are 1.3's.

## Where things stand

- Generated type supports register their type's metadata (TypeInformation plus the
  TypeObjects it lists) in the participant's registry (`src/xtypes/metadata.zig`).
- SEDP announces it as `PID_TYPE_INFORMATION` on writers and readers, and keeps a remote
  endpoint's blob (`type_info_cdr`).
- The TypeLookup server (`src/discovery/type_lookup.zig`, `src/xtypes/type_lookup.zig`)
  answers getTypes and getTypeDependencies from the registry.
- The assignability engine (`src/xtypes/assignability.zig`) is in, unused by matching.
- Matching is by topic name and type name. `noteRemoteTypeIdentity` logs a remote
  endpoint whose minimal identifier differs from the local one, and, from phase 2, has
  its type fetched and compared, logging the result.
- `INCONSISTENT_TOPIC` counts every discovered endpoint that has a local Topic's name and
  another type name (`recordInconsistentLocked`).
- zzdds neither sends nor reads `PID_TYPE_CONSISTENCY` (0x0074). DataReaderQos has no
  TypeConsistencyEnforcementQosPolicy.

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

- **Requests.** When a remote endpoint's minimal identifier differs from the local type
  of its name, the client asks that endpoint's participant with getTypes:
  - first for the type and the dependencies its TypeInformation lists;
  - then for whatever the TypeObjects received name that neither the registry nor the
    cache has, a component as a whole;
  - and so on, at most `max_rounds` times.

  getTypes alone reaches the whole type, so getTypeDependencies isn't used: the walk
  needs no continuation points, and a short dependency list costs only another round.
  `instanceName` names the participant, and the `SampleIdentity` is the client's own.
  An identifier already asked of a peer isn't asked again while that request waits.
  The participant keeps each discovered endpoint's TypeInformation, so endpoints
  discovered before the local type of their name was registered are compared once it
  is.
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
- **Retries.** A request without a reply is resent with doubling backoff, `max_attempts`
  times in all; then what waited on it from that peer is given up. A resend is the same
  request, with the same `SampleIdentity`, so a late reply to an earlier attempt still
  answers it.
- **Peers without a server.** A peer whose BuiltinEndpointSet lacks the server bits is
  never asked.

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

- **Readers announce `PID_TYPE_CONSISTENCY`**, at the 1.3 defaults: ALLOW_TYPE_COERCION,
  `ignore_sequence_bounds` and `ignore_string_bounds` true, everything else false. Remote
  readers' values are parsed, absent meaning DISALLOW_TYPE_COERCION.
- **The type step** runs before the QoS check, wherever discovery matches a writer with a
  reader today: on remote writer and reader discovery, and when a local endpoint is
  enabled.
  - Step 1 applies when both sides have metadata (a local type with none falls to step 2).
  - Equal identifiers match at once.
  - Otherwise the pair waits for the remote TypeObjects, and is decided when they arrive.
  - Type names are not compared when step 1 applies, so differently named types that are
    assignable match, as 1.3 says.
- **A waiting pair is not matched.** A writer's data is held as `settleWriterLocked`
  holds it while its matches are made. If the types never resolve, the pair never
  matches.
- **INCONSISTENT_TOPIC** is counted per writer and reader pair that fails step 1 or 2,
  replacing the type-name comparison in `recordInconsistentLocked`.
- **`-Dxtypes=false`** keeps today's type-name matching.
- **Interop risk.** Phase 2 checked one implementation's ROS 2 participant. Its
  identifiers for a type with nested sequences equal zidl's, so such pairs match at
  once. But its readers leave out `PID_TYPE_CONSISTENCY` at their default,
  ALLOW_TYPE_COERCION, and 1.3 reads that as DISALLOW_TYPE_COERCION: a zzdds writer
  whose type's identifier differs from such a reader's would then need equivalent
  types, which differing identifiers aren't. Phase 3 decides how to handle this.

### Phasing

This is one active PR per repo, in order:

1. **Assignability engine.** Unit tests only; no behaviour change.
2. **TypeLookup client and cache.** Remote types are fetched and logged, and matching is
   unchanged. It's tested zzdds against zzdds, with differing types, and against another
   implementation's ROS 2 participant.
3. **Matching.** `PID_TYPE_CONSISTENCY`, the waiting state, per-pair INCONSISTENT_TOPIC,
   and docs. Interop checked against implementations that send type information.

### Not in scope

- **TypeConsistencyEnforcementQosPolicy in the DCPS API** (DataReaderQos in `dcps.idl`
  and every binding). Defaults are used until then.
- **Several Topics of one name with different types in a participant** (§7.6.4).
- **Using fetched TypeObjects to compute key hashes** for the keyed-instance NIL gap.
