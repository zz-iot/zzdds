# DynamicType and DynamicData, phase 1: reading fields from serialized samples

Status: accepted 2026-12-31 (decisions below). Phases 1 to 3 are implemented. Targets DDS-XTypes 1.3; section numbers below are 1.3's.

Phase 1 meets the requirements in the roadmap's
[serialized DynamicData for filtering](../roadmap.md#serialized-dynamicdata-for-filtering):
ContentFilteredTopic and QueryCondition read the fields an expression names straight from
the serialized sample, using the type's TypeObjects, with no generated code. Later phases
build 1.3's DynamicType and DynamicData API on the same type model.

## Where things stand

- **Filters.** `src/dcps/filter.zig` parses and evaluates expressions. It gets values
  through a `CdrFieldGetter`: `TypeSupport.get_field` for one name, `get_fields` for up to
  eight in one pass. Every binding's generated type support provides them.
  - Zig, C, C++ and Rust decode the selected members natively.
  - Python and Java copy the serialized sample across the bridge once per batch, then
    decode it in the binding.
  - Generated accessors reach top-level members only. A dotted path, or any field the
    getter can't answer, passes the sample through.
- **Type metadata.** The participant's registry (`src/xtypes/metadata.zig`) keeps each type
  name's TypeInformation and its minimal and complete TypeObjects. A name's first
  registration is permanent. Generated type supports register their metadata, and the
  built-in types are registered with theirs. A type zidl can't describe has none.
- **TypeObject decoding.** `src/xtypes/type_object.zig` decodes minimal TypeObjects only,
  for assignability. Member names appear there only as hashes.
- **CDR reading.** `zidl_cdr`'s `CdrReader` handles the encapsulation header, alignment,
  XCDR2's DHEADERs and EMHEADERs, XCDR1's parameter lists, skipping, and zero-copy strings,
  in both byte orders.
- Nothing in zzdds or zidl defines DynamicType or DynamicData.

## What 1.3 asks for

The Extensible and Dynamic Types programming-interface profile (§2.1) includes the
Dynamic Language Binding (§7.5.2, Annex C):

- DynamicTypeBuilderFactory (§7.5.2.2), which builds types from scratch or from a
  TypeObject (`create_type_w_type_object`, §7.5.2.2.8).
- DynamicType (§7.5.2.8) and its members (§7.5.2.6, §7.5.2.7).
- DynamicDataFactory (§7.5.2.10) and DynamicData (§7.5.2.11). DynamicData gets and sets
  values by MemberId (`get_member_id_by_name`, `get_int32_value` and the rest) and can lend
  nested values (`loan_value`).
- `TypeSupport::get_type` (§7.6.6.1.1.1), DynamicTypeSupport (§7.6.6.1.3), and
  DynamicDataWriter and DynamicDataReader (§7.6.6.2).

1.3's DynamicData is a mutable value. Reading fields from serialized bytes is a zzdds
use of the same type model, not something 1.3 specifies. Phase 1 adds no public API.

## Proposal

### 1. A type model from complete TypeObjects

`src/xtypes/dynamic_type.zig` decodes complete TypeObjects (Annex B) and resolves their
TypeIdentifiers against the registry's complete objects. The result is an immutable graph
holding, for each type:

- its kind, extensibility, and base type;
- each member's name, MemberId, flags (`@key`, `@optional`, `@must_understand`), type and
  bounds;
- union cases, and enumeration literals and their values.

One graph is built per type name, the first time a reader needs it, and kept until the
participant goes. A name's metadata never changes, so the graph never has to be
invalidated. Recursive types refer to graph nodes by index. Decoding refuses graphs deeper
than `type_object.zig` allows (32 levels).

This graph is internal in phase 1. It is shaped so a later phase can expose it as
DynamicType without a second decoder.

### 2. A serialized view

`src/xtypes/dynamic_view.zig` reads fields from a payload, encapsulation header included.

**Compiling a path.** The path, as the expression names it, is resolved against the type
graph once per expression. Each step names a member. Nested struct members (`a.b.c`) work
from the start. A name that doesn't resolve, or that ends at a kind a filter can't compare
(sequence, map, array, union, struct), compiles to "unavailable". That is what the
generated accessors answer today.

**Reading a sample.** The walk visits each enclosing struct's members in order, skips the
ones the path doesn't need, and reads the target.

- It handles XCDR1 (plain and PL_CDR for mutable types) and XCDR2, in both byte orders, as
  the generated decoders do.
- It decodes against the reader's own type, under the same 1.3 rules the generated
  decoders follow (§7.4.1, plan item B2):
  - an appendable member past the end of its DHEADER takes its default;
  - a mutable member the sample lacks takes its default;
  - unknown mutable members are skipped;
  - an absent `@optional` member is unavailable.
  This is why local metadata suffices even for samples from assignable writer types. The
  writer's TypeObject is never needed.
- **Defaults.** An absent member's default comes from what the TypeObject records:
  - an enumeration's literal flagged IS_DEFAULT (`@default_literal`), else its first
    literal;
  - zero, false, or an empty string or collection for everything else.

  zidl's generated decoders also honor a member's `@default(value)`. 1.3's TypeObjects have
  no place for that annotation: AppliedBuiltinMemberAnnotations holds only `unit`, `min`,
  `max` and `hash_id`. So zidl doesn't emit it, and the view can't know it. The view
  therefore reports a missing member as `defaulted`, not as a value. Phase 2's getter
  must not trust `defaulted` for a type with `@default` members; it falls back to the
  generated getter, which knows the value. Carrying the value itself is a later choice:
  zidl could emit it as an applied custom annotation, or the plugin could register a
  defaults table.
- Values map as the generated accessors map them:
  - signed integers, booleans and enumerations become `.int`;
  - unsigned integers become `.uint`;
  - floats become `.float32`, `.float` or `.float128`;
  - a string borrows the payload, which outlives the evaluation, so it needs no scratch
    copy;
  - wide strings and chars match the generated accessors' handling.
- A batch reads all of an expression's paths in one walk.
- Working memory is a fixed stack of frames, one per nesting level. It never depends on
  the size of what is skipped:
  - a sequence or array of primitives is skipped in one step from its count;
  - a string is skipped by its length;
  - an XCDR2 member with a DHEADER or EMHEADER length is skipped by that length;
  - only XCDR1 aggregates without lengths are walked, which costs time but no memory.

**Outcomes.** Each field read has one of five, kept separate so tests and the getter in
phase 2 can tell them apart:

- `value`;
- `defaulted`: the sample lacks the member, which isn't optional, and this is its
  default;
- `absent`: an `@optional` member, or one on the path to the field, isn't in the sample;
- `unavailable`: a value the result can't hold, such as a wide string longer than the
  scratch;
- `malformed`: the payload doesn't decode as far as the field.

A name the type doesn't have never compiles to a path. The filter sees everything but a
value as "no value", as today, and evaluation decides what that means.

A batch stops reading once it has every field it needs. So in a payload damaged after its
last needed field, the view can still answer where the generated getter, which decodes
every member, answers nothing.

### 3. Choosing a path

The participant builds each reader's `CdrFieldGetter` from the type support and, when it
has one, the type's graph. Dynamic access needs three things:

- the build includes it (section 5);
- the participant enables it at runtime (`[xtypes] dynamic_data_filtering`, section 5);
- the type has complete metadata.

A type support states a preference (`TypeSupport.field_access: generated | dynamic |
auto`). `auto` is the registering binding's choice (`TypeSupport.auto_field_access`,
section 5). The getter composes the two paths:

- With dynamic preferred, the view answers first. A name it doesn't compile, or a field it
  reads as `defaulted` or `unavailable`, goes to the generated getter, if there is one.
  `absent` and `malformed` are final.
- With generated preferred, the generated getter answers first, and the view answers what
  it has no value for, such as nested members. There, `defaulted` is no value: the
  generated getter, which knows a member's `@default`, already had its chance.
- A type support without `get_field` is read through the view alone.
- Without metadata, or with dynamic access off, the generated getter is used alone, as
  today.

A field with no value makes the expression fail to evaluate, and a filter that fails to
evaluate passes the sample, as it always has. The getter is in `src/dcps/dynamic_field.zig`.
Each type's graph is built once, as the first reader that needs it is created, and kept
until the participant is deleted. A graph that can't be built, such as one whose type uses
annotations, is logged and leaves the type's readers with the generated getter.

Nothing a reader's getter depends on can be replaced:

- a type support is immutable once a topic of its type exists (`installCheckedTypeSupport`,
  `installPinnedTypeSupport`);
- a name's metadata is permanent.

So compiled paths stay valid as long as their expression does. `set_filter_expression`,
`set_expression_parameters` and `set_query_parameters` keep the paths, because parameters
are not names. A new expression compiles its own paths.

Metadata registered after a reader exists is the one late change. `registerTypeMetadata`
already re-decides matching for the type's local topics (`rejudge`). It would also push a
new getter into the type's readers, through the existing hook
(`DataReaderImpl.refreshGetFieldFn`). That hook runs today only when the reader
subscribes.

### 4. Tests

Phase 1's are in `test/xtypes/dynamic_view_test.zig` (`zig build test-xtypes-dynamic`),
over the types in `test/xtypes/dynamic_view_types.idl`.

- **Parity.** The same expressions run through the generated getter and the view, and must
  give the same verdicts. The corpus is a set of generated test types:
  - final, appendable and mutable types, with optional, nested and key members;
  - sequences, maps, arrays and unions placed before the target member, so the walk has
    to skip them;
  - every comparable kind.

  Each type is written as XCDR1 and XCDR2, little- and big-endian. The expressions cover
  single and repeated fields, short-circuits (`a = 1 OR b > 2` with `b` malformed), and
  missing fields.
- **Malformed payloads.** Each corpus sample is truncated at every length and has bytes
  flipped. The view must neither crash nor read past the payload.
- **Damaged TypeObjects.** Each object a corpus type depends on is truncated at every
  length and has bytes flipped. Building the graph must fail, or succeed without leaking.
- **Assignable types.** Samples of a writer's type (fewer members, members reordered under
  mutable) are viewed through the reader's type. Absent members and defaults must equal
  the generated reader's decode of the same bytes.
- **Getter selection.** Each preference is checked with and without metadata, with
  metadata registered after the reader, with an expression changed by
  `set_filter_expression`, and with dynamic access off at build time and at runtime.

### 5. Build flag, runtime switch and defaults

- `-Ddynamic-types` includes the type model and the view. It requires `-Dxtypes` and
  defaults to its setting, as `-Dtype-lookup` does. `-Ddynamic-types=true` with
  `-Dxtypes=false` fails the build. This is the first of plan item D1's sub-flags.
- `[xtypes] dynamic_data_filtering` turns dynamic access on or off per participant. Unset,
  it follows `-Ddynamic-types`; `true` in a library without it fails participant creation.
  It is resolved once, like every config setting.
- `auto` is each binding's choice, from phase 3's benchmarks (section 6): the view for
  types registered from Python, Java and Rust, whose registrations set it
  (`zzdds_set_type_field_access_auto`); the generated getter otherwise. With the generated
  getter first, the view answers only what that getter can't: nested paths, or a type
  support with no `get_field`.

### 6. Benchmarks (phase 3)

Each binding compares the two paths on:

- samples with small and large members skipped before the target;
- matching samples, and samples an early comparison rejects.

Each run also checks two things:

- the view's working memory doesn't grow with the size of what it skips (a counting
  allocator);
- field extraction calls no binding callback (counters on the generated getter's
  context).

The results set `auto` for each binding.

`zig build bench-filter` runs them, one program per binding built, one at a time
(`bench/filter/`). Each registers the two types of `bench_filter.idl` twice, once with
each access, and times the filter `a = 1 AND target = 7` over XCDR2 samples: the median
of 15 rounds of 20,000 matches, after one untimed round. The bindings time
`zzdds_cdr_filter_match`, which evaluates a ContentFilteredTopic's filter through the
getter its reader would get; Zig times `DomainParticipantImpl.CdrFilter`. Timings want
`-Doptimize=ReleaseFast`. The view is shared by every binding, so the memory check runs
in Zig, whose participant allocates through a counting allocator; each program counts
its generated getters' calls.

Decisions (user, 2027-01-01):

- The benchmarks are a local step. CI runs them with `-Dbench-quick`, 3 rounds of 20,
  for their checks alone; their timings gate nothing.
- The view becomes a binding's `auto` only if it is faster in all four cases.

Results, ReleaseFast on one x86_64 Linux machine, nanoseconds per match (generated /
view):

| Binding | Small, match | Small, reject | Large, match | Large, reject | `auto` |
|---|---|---|---|---|---|
| Zig | 415 / 585 | 224 / 437 | 344 / 463 | 341 / 511 | generated |
| C | 558 / 625 | 379 / 537 | 517 / 645 | 387 / 561 | generated |
| C++ | 428 / 597 | 349 / 524 | 540 / 627 | 434 / 511 | generated |
| Python | 28,623 / 1,281 | 29,294 / 1,111 | 28,829 / 1,007 | 29,940 / 1,011 | view |
| Java | 3,994 / 717 | 3,893 / 680 | 4,801 / 678 | 5,297 / 722 | view |
| Rust | 718 / 538 | 596 / 369 | 869 / 630 | 1,014 / 549 | view |

Where the generated getter is native, it reads two members faster than the view walks
to them; a profile spreads the view's extra time over name lookups (`Path.compile` on
every match), the walk and the cursor, with no single cause. Skipping 4 KiB costs either
path little: the generated getters deserialize only the members asked for.

Python's and Java's generated getters run in their runtimes, with the interpreter's lock
or a JNI call each time and a copy of the sample, and the view is 5 to 30 times faster.
Rust's, though compiled, go through a trampoline that decodes a sample value and
converts each result; the view is about a third faster. Each program also checks that
its binding's `auto` is what the table says: Python, Java and Rust count their getters'
calls at `auto`.

## Phasing

1. **Type model and view.** Complete TypeObject decoding, the type graph, the serialized
   view, and the parity, malformed-payload and assignability tests, in Zig. Nothing is
   wired to readers yet.
2. **Wiring.**
   - 2a, in Zig: getter selection, `TypeSupport.field_access`, `-Ddynamic-types`, the
     runtime switch, refreshing when metadata arrives, and nested paths through filters
     (`test/dcps/dynamic_filter_test.zig`).
   - 2b: a nested-member ContentFilteredTopic in each binding's smoke test
     (`test/bindings/smoke/`), through the generated registration. `field_access` stays
     Zig-only, at `auto`, until phase 3.
3. **Benchmarks.**
   - 3a: `zzdds_set_type_field_access` and `zzdds_cdr_filter_*` in the C ABI, and the
     Zig, C and C++ benchmarks.
   - 3b: the Python, Java and Rust benchmarks, those bindings' access to both calls,
     and each binding's `auto` (`zzdds_set_type_field_access_auto`).

Later phases of plan item C:

- the public read-only API over the same model: `TypeSupport::get_type`, DynamicType,
  and DynamicData's getters;
- then mutable DynamicData, DynamicTypeBuilder, DynamicTypeSupport, and DynamicDataWriter
  and DynamicDataReader.

## Not in scope

- Array subscripts in expressions. This is the parser work on the roadmap's
  nested-field-paths item; the view's path steps leave room for an index step.
- Viewing samples through the writer's type. Reader-view decoding needs only local
  metadata.
- Big-endian TypeObjects. The registry holds XCDR2 little-endian, as zidl generates them.
- Types without complete metadata. They keep the generated path.

## Decisions

Made 2026-12-31:

1. DynamicType and DynamicData stay internal through phases 1–3. The public API comes in a
   later phase of C.
2. `-Ddynamic-types` defaults on, and requires `-Dxtypes`.
3. Until the benchmarks, `auto` prefers the generated getter, as section 5 says.
