# Type consistency: TypeLookup client and matching on type identity

Status: accepted 2026-12-20; phase 1 in progress. Targets DDS-XTypes 1.3; section
numbers below are 1.3's.

## Where things stand

- Generated type supports register their type's metadata (TypeInformation plus the
  TypeObjects it lists) in the participant's registry (`src/xtypes/metadata.zig`).
- SEDP announces it as `PID_TYPE_INFORMATION` on writers and readers, and keeps a remote
  endpoint's blob (`type_info_cdr`).
- The TypeLookup server (`src/discovery/type_lookup.zig`, `src/xtypes/type_lookup.zig`)
  answers getTypes and getTypeDependencies from the registry.
- Matching is by topic name and type name. `noteRemoteTypeIdentity` logs a remote
  endpoint whose minimal identifier differs from the local one, and nothing else.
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
remote ones are fetched with TypeLookup (§7.6.3.3.4): getTypes for the topic type's
identifier, and getTypeDependencies (following `continuation_point`) for what it
depends on.

## Proposal

### 1. TypeLookup client

A participant adds the request writer and the reply reader. They are advertised in its
BuiltinEndpointSet and matched against peers' server endpoints as the server pair is.

- **Requests.** When a remote endpoint's minimal identifier is neither a local type's
  nor already cached, the client asks that endpoint's participant. `instanceName` names
  the participant, and the `SampleIdentity` is the client's own.
- **Replies.** The client keeps replies whose `related_request_id` is its own, checks
  each TypeObject against its identifier's hash, and caches it. This hash check is new:
  the registry checks only a table's shape and identifiers. Requests for the same identifier are coalesced across endpoints.
- **Cache.** Remote TypeObjects are kept per identifier, with the participants that
  supplied them. An entry is dropped when its last such participant is lost. Total size
  is capped, as the reply writer's depth is.
- **Retries.** A request without a reply is resent with backoff while the peer is alive.
- **Peers without a server.** A peer whose BuiltinEndpointSet lacks the server bits is
  never asked.
- **Checks before use.** Fetched TypeObjects are checked against their identifiers'
  hashes before assignability sees them. Big-endian replies are converted first: the
  decoder reads little-endian only.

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
the other side's. Each decision is bounded in nesting depth and in work, failing as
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
- **Interop risk.** One implementation's TypeObjects for types with collections differ
  from zidl's in sequence `element_flags`, so their identifiers differ and pairs with it
  depend on the lookup and on assignability. If its readers send no
  `PID_TYPE_CONSISTENCY`, they count as DISALLOW_TYPE_COERCION and stop matching zzdds
  writers of such types. Phase 2 checks what it sends before phase 3 lands.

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
