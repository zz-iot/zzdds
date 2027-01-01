# Language Binding Distribution Model

## Three distinct artifacts

Any language binding for zzdds involves three separate things; keeping them
distinct is what makes "common parts really common":

The registry coordinates below describe intended distribution, not a list of
published packages.

**1. DDS API package** — generated from `dcps.idl` at publish time using
`zidl --generate-interfaces`, then distributed through the language's package
registry. Users install this; they never run `--generate-interfaces` themselves.

| Language | Registry | Package |
|---|---|---|
| Python | PyPI | `zzdds` |
| Rust | crates.io | `zzdds` |
| Java | Maven Central | `io.zzdds:zzdds` |
| C# / .NET | NuGet | `ZzDds` |
| C / C++ | shipped with libzzdds | `zzdds.h` / `zzdds.hpp` |

Generated source is **not** checked in to the repository. It is produced as
part of the release/publish pipeline. The packages live in the zzdds repository
(or a dedicated bindings repo); the zidl repository owns only the CDR companion
libraries (`zidl-bindings`, `zidl-cdr`, `zidl-cdr-java`, `zidl-cdr-python`, `zidl-cdr-rust`).

**2. CDR companion library** — provides the serialization primitives that
user-generated TypeSupport code calls into. Which library (if any) depends on
the language; see `zidl/docs/runtime_libraries.md` §"CDR Runtime Strategy":

- C / C++: link `zidl-cdr` (stable C ABI archive; part of the zidl package)
- Zig: import `zidl_cdr` for codecs and `zidl_bindings` for generated binding support
- Java: `zidl-cdr-java` pure Java JAR for shared-runtime generators; older
  generators inline CDR. The Java SDK installs the matching JAR under `share/java`.
- Python: `zidl-cdr-python` pure-Python runtime package (`zidl_cdr`)
  for generated topic traversal, paired with a generated `Py_LIMITED_API` (`abi3`)
  C extension (`zzdds._zzdds_py`) installed under `python/zzdds/` (no C/Zig compiler
  needed for user IDL). See the [Python bindings plan](design/python-bindings-plan.md).
- C#: none — CDR is inlined into the generated file (proposal)
- Rust: `zidl-cdr-rust` pure-Rust zero-dependency crate (`zidl_cdr`)
  for generated topic traversal and zero-copy loan views/writes, paired with
  generated C-ABI FFI + safe wrappers over `libzzdds` (`-Drust-binding=true`,
  installed under `rust/zzdds/` and `rust/zidl-cdr/`).
  See the [Rust bindings plan](design/rust-bindings-plan.md).

**3. User TypeSupport** is generated from the application's IDL. The SDK
installs `zidl` and `zidl-gen-zzdds` together in `bin/`. The Python wheel
also includes both tools and exposes `zidl` as a console script. Run the
bundled compiler with `--plugin zzdds` to generate the core types and their
topic wrappers in one invocation.

```sh
zidl -b python --plugin zzdds -o generated readings.idl
```

For a topic named `Reading`, import the data class from `readings` and the
wrappers from `readings_zzdds`. Register with `ReadingTypeSupport.register`
so the runtime receives the plugin's content-filter callback.

With zidl 0.6.1 or later, Python and Rust wrappers decode only the requested
filter fields. When `get_key_value` receives a full sample, it
decodes the key fields and leaves the holder's other fields untouched.
Both optimizations require a 64-bit field mask. Older plugin requests and
unsupported layouts use full decoding. Checked registration still validates
the entire sample on admission.

Generated C, C++, Java, Python, Rust and Zig wrappers use one masked read for a
ContentFilteredTopic or QueryCondition that references several fields or
repeats a field. The parser collects distinct names, including both comparison
operands and BETWEEN bounds.
Changing parameters reuses that list. Replacing an expression replaces the
list with it. The active type support maps names to its own mask on each call,
so replacing the registration cannot leave stale field indices.

Zig applications can provide the optional `TypeSupport.get_fields` alongside
`get_field`. It shares the same context and runs synchronously under the same
locks. It can receive names from a branch the evaluator will short-circuit,
so it must be safe to read them eagerly. Each result has its own 256-byte
string buffer. Set an unavailable result to null and return true. Return
false on a projection failure to retry through the single-field callback.
Only a field the evaluator actually uses affects the outcome.

Java type supports can provide a static
`Object[] getFieldsFromCdr(byte[] payload, String[] names)` alongside
`getFieldFromCdr`. JNI copies the payload once per batch. Return the values
in name order, using `null` for each unavailable field. An exception, a
null array or a length mismatch triggers individual lookups. Older classes
with only the scalar method continue to work.

Python type supports can provide `get_fields_from_cdr(payload, names)` alongside
`get_field_from_cdr`. The bridge copies the payload into one `bytes` object
per batch. Return a tuple of values in the order of the distinct names in
`names`, using `None` for unavailable fields. An exception, a non-tuple
result or a length mismatch triggers individual lookups. A subclass that
overrides only the scalar lookup keeps its custom behavior.

Rust applications can opt in through `TopicType::GET_FIELDS_FROM_CDR`.
The callback borrows the payload and receives one `FilterField` per distinct
name. Leave unavailable values as `None`. Returning `Err` retries individual
lookups. Existing manual implementations default to individual lookups.
Link the updated Rust runtime with a zzdds library providing the `_batch`
registration functions.

The C ABI adds a `_batch` variant of each type support registration function
in `zzdds_c.h`. The original entry points keep their signatures and use
single-field evaluation. For example, `zzdds_register_type_support_checked_batch`
accepts both `zzdds_get_field_from_cdr_fn` and `zzdds_get_fields_from_cdr_fn`.
The batch callback receives an array of `zzdds_filter_field` entries and
the registration context, or NULL for a registration without a context.
Each entry starts with `ZZDDS_FILTER_KIND_MISSING`. Copy string bytes into
that entry's scratch buffer and set the value's pointer to the start of
the buffer. Return false to discard all batch results and retry individual
fields. Checked registration still validates the complete sample separately.

When a type's XTypes metadata is registered, as generated registrations do, a filter
can read its fields through the type's TypeObjects instead, without a callback. For
types registered from Python, Java and Rust that is the default, being faster than
their generated getters; Zig, C and C++ keep the generated getter first. Set either
per type before its first topic: `set_type_field_access` in the Python runtime,
`ZzddsRuntime.setTypeFieldAccess` in Java, `runtime::set_type_field_access` in Rust, and
`zzdds_set_type_field_access` in C. `CdrFilter` (`cdrFilterCreate` in Java,
`zzdds_cdr_filter_create` in C) evaluates a ContentFilteredTopic's filter over a
serialized sample as its reader would ([design](design/dynamic-data.md), section 6).

The runtime reserves at most eight result slots per evaluation, with 2 KiB
of string storage in total. Expressions with more distinct fields, a single
field reference, or no batch callback keep the single-field path. A batch
can cost more when the first comparison usually decides the outcome.

| Backend | Companion output for `readings.idl` |
| --- | --- |
| C | Include `readings_zzdds.h` and compile `readings_zzdds.c` with `readings_cdr.c`. |
| C++ | Include `readings_zzdds.hpp` and compile `readings_zzdds.cpp` with `readings_cdr.cpp`. |
| Java | Compile the generated TypeSupport, DataWriter and DataReader classes with the core sources. |
| Python | Put `readings_zzdds.py` next to the generated Python module. |
| Rust | Declare `mod readings;` and `mod readings_zzdds;` as siblings in the same crate. |
| Zig | Use `readings_zzdds.zig` as the module root. It imports `readings.zig`. |

`find_package(ZZDDS)` exposes `ZZDDS_ZIDL_EXECUTABLE` and
`ZZDDS_ZIDL_PLUGIN_EXECUTABLE`. The bundled compiler discovers its sibling
automatically. When using another plugin-compatible compiler, pass
`--plugin zzdds --plugin-path "zzdds=${ZZDDS_ZIDL_PLUGIN_EXECUTABLE}"`
in your CMake command and list both executables in `DEPENDS`.

`zzdds_c.h` is a support ABI for generated wrappers, not the preferred
application-facing API. User code should normally use generated DDS bindings and
the zzdds extension IDL surface from `idl/zzdds.idl`; generated topic wrappers
call the small byte-oriented support functions when they need raw writes, raw
takes, loan return, or C callback-backed TypeSupport registration.

---

## C binding API design

The public C API for zzdds follows the OMG C PSM binding convention:
**opaque handles and free functions**, matching the idiom of major C DDS
implementations (Cyclone DDS, RTI Connext C API).

```c
/* What a C user sees */
DDS_DomainParticipant dp = DDS_DomainParticipantFactory_create_participant(0, NULL, NULL, 0);
DDS_Topic t = DDS_DomainParticipant_create_topic(dp, "Square", "ShapeType", NULL, NULL, 0);
DDS_DataWriter w = DDS_Publisher_create_datawriter(pub, t, NULL, NULL, 0);
```

`DDS_DomainParticipant` is an opaque typedef; `DDS_DomainParticipant_create_topic`
is a plain exported C function.  No vtable structs appear in the public header.

Listener interfaces become plain C callback structs:
```c
DDS_DataReaderListener listener = {
    .listener_data  = my_context,
    .on_data_available = my_on_data_available,
};
DDS_DataReader r = DDS_Subscriber_create_datareader(sub, t, NULL, &listener, 0);
```

**Architecture: uniform heap-boxing at the C-ABI boundary**

Every non-listener entity interface crosses the C-ABI as a single opaque
pointer — `DDS_Topic`, `DDS_Entity`, `DDS_DataReader`, and so on are all
`typedef struct Foo_s *Foo;`, uniformly, regardless of how many real
implementations exist behind the interface.  The native Zig vtable methods
never see that opaque form at all — internally they keep operating on the
real `{ptr, vtable}` fat-pointer value; boxing/unboxing happens only inside
the generated `pub export fn` wrapper, which unboxes `self` (and any
entity-typed parameters) before dispatching, and boxes any entity-typed
return value via a synthetic `get_c_abi_handle` vtable slot before handing it
back to the C caller:

```zig
pub export fn DDS_Topic_get_name(self: *anyopaque) callconv(.c) [*:0]const u8 {
    const _self: DDS.Topic = zidl_bindings.unboxAsView(DDS.Topic, self);
    return _self.vtable.get_name(_self.ptr);
}
```

(`unboxAsView`, not the older `unboxAs`, because `Topic` is `@shared_c_abi_box`-annotated
— see below. An unannotated interface's wrapper still uses plain `unboxAs`.)

Each concrete implementation's `get_c_abi_handle` is expected to cache and
reuse its own boxed handle (freed in that object's own `deinit`) — this is
what makes repeated accessor calls return an identity-stable (`==`-comparable)
handle and keeps widened-view accessors like `get_entity()` from leaking a
fresh box on every call.  See zidl's `docs/ecosystem.md` ("`--zig-generate-c-api`
C-ABI export layer") for the full design and rationale.

**Deletion and deferred cleanup:** zzdds enables zidl's retirement notification
and query for generated C++ and Java bindings. Successful deletion retires the
wrappers even when an admitted native callback keeps storage alive. A late
callback cannot create a fresh wrapper for that deleted entity; a callback
already running in application code may finish. Physical box cleanup follows
once native references drain. Raw C and Zig callers must still synchronize
entity deletion with their own use of the entity.

**Cross-view identity:** for `@shared_c_abi_box`-annotated interfaces (every real DDS
entity/condition type as of 2026-08-12 — see `zidl/docs/design/binding-c-abi-identity.md`), a concrete impl caches *one* box shared across every interface view it
presents, not one box per view — so a `GuardCondition` handle and the `Condition` handle
`WaitSet.wait()` later returns for that same object are the identical, `==`-comparable
C-ABI address, not just each internally self-consistent. The box's payload for these
interfaces is a nested `CAbiViews` value (not a bare `Vtable` pointer), unboxed via
`zidl_bindings.unboxAsView` rather than `unboxAs` — pick the right one based on whether the
interface being unboxed carries the annotation, not on which interface's operation you're
implementing a wrapper for (a parameter's type and the enclosing operation's interface can
differ, e.g. `WaitSet.attach_condition`'s `Condition` parameter needs `unboxAsView` even
though `WaitSet` itself isn't annotated).

Listener interfaces (annotated `@callback` in `dcps.idl`) are still plain C
callback structs — no heap allocation, no adapter struct — but any
entity-typed callback parameter is boxed the same way, since the same struct
type is shared between C-ABI registration and pure Zig-native code:

```zig
pub const noop_TopicListener: DDS.TopicListener = .{};  // null function ptrs

// Invocation in zzdds (e.g. on inconsistent topic):
if (self.listener.on_inconsistent_topic) |cb|
    cb(vtable.get_c_abi_handle(self), &status, self.listener.listener_data);
```

**Generation:** two zidl steps:
1. `zidl -b c --generate-interfaces dcps.idl` → `dcps.h` (opaque typedefs + free
   function declarations + QoS/status types; listener structs match Zig layout)
2. `zidl -b zig --generate-c-api dcps.idl` → Zig `pub export fn callconv(.c)`
   wrappers (unbox `self`/entity params, box entity returns via
   `get_c_abi_handle`); no `CXxxListenerAdapter` structs needed

**Idiomatic Zig binding:** A future generated `dcps_zig.zig` will provide ergonomic
helpers (closure-based listeners, slice-friendly QoS builders).  For now, Zig
callers use the native fat-pointer vtable directly (not the boxed C-ABI form —
those are two different representations of the same value, see above); use
`std.mem.span()` to convert strings and dereference struct pointer params.

**Performance:** the hot-path typed operations (`write`, `read`, `take`) are
generated per-type from the user's own IDL and use only C-compatible types
(pointer to data + `InstanceHandle_t` integer).  Conversion overhead is zero on
the data path; cold-path setup operations (topic name strings, QoS) are called
at most once per entity.

**FFI pitfall: `bool` (1 byte) vs. `int`-width (4 byte) mismatches.** Zig's
`bool` is a 1-byte C ABI type (matching C's own `_Bool`/`<stdbool.h> bool`),
but many FFI layers default a bound function's boolean-looking return to a
4-byte `int`-width type unless told otherwise — a real, reproducible bug, not
a hypothetical one: Haskell's binding of `zzdds_factory_is_nil` (since removed)
declared the return as `CInt` where zzdds's actual C signature returned
`bool`/`_Bool`, reading 3 bytes of adjacent stack/register garbage along with
the real byte and getting a wrong answer intermittently rather than a clean
crash — exactly the kind of bug that's hard to pin down after the fact. This
is not specific to Haskell or to that function: it's a general risk for *any*
hand-written, header-independent FFI binding (i.e. one that redeclares
zzdds's C signatures itself — via Haskell's FFI import, Python's `ctypes`,
Go's `cgo` with a hand-copied signature, etc. — rather than generating or
parsing them mechanically from `zzdds_c.h`). Every zzdds C function that
returns `bool` (`*_get_trigger_value`, `*_contains_entity`, and others)
is exposed to this risk. When binding by hand, double-check the declared
width matches the real C type exactly rather than assuming a "boolean-ish"
default; when generating a binding, prefer deriving signatures directly from
`zzdds_c.h`/the IDL rather than a hand-maintained shadow copy.

## Built-in types

Every participant has the DDS-XTypes built-in types (§7.6.5) registered:
`DDS::String`, `DDS::KeyedString`, `DDS::Bytes` and `DDS::KeyedBytes`, as Annex E
defines them in [`idl/builtin_types.idl`](../idl/builtin_types.idl). Create a topic
of one by name without registering anything. zzdds generates their typed writers
and readers with `zidl-gen-zzdds` like any application type's, and the plugin adds
the writer operations Annex E gives them, such as `write_string_w_key(key, str,
handle)` and `write_w_bytes(bytes, offset, length, handle)`.

- Zig: `zzdds.builtin_types.DDS.KeyedStringDataWriter` and the rest.
- C: `#include "builtin_types_zzdds.h"`; the code is in libzzdds.
  `DDS_KeyedStringDataWriter_get_key_value_w_key(&w, &key, handle)` replaces
  `*key`, NULL or a string it returned before, with one `zidl_cdr_free_str`
  frees.
- C++: `#include "builtin_types_zzdds.hpp"`, and compile the installed
  `src/builtin_types_cdr.cpp` and `src/builtin_types_zzdds.cpp` with your code
  (CMake: `ZZDDS_BUILTIN_TYPES_CPP`). `get_key_value_w_key(key, handle)` takes a
  `std::string&`; a handle that isn't NIL or the key's instance is
  `RETCODE_BAD_PARAMETER`.
- Java: `io.zzdds.builtin`, in `zzdds.jar`: `DDS_KeyedStringDataWriter` and the
  rest, with the samples in `Builtin_types.DDS`. `get_key_value_w_key(key,
  handle)` sets `key[0]`.
- Python: `zzdds.builtin_types` and `zzdds.builtin_types_zzdds`.
  `get_key_value_w_key(handle)` returns `(retcode, key)`.
- Rust: `zzdds::builtin_types::DDS`; Annex E's operations are the
  `KeyedStringDataWriterOps` traits and the rest, which `use
  zzdds::builtin_types::DDS::*` brings into scope.

Registering one of these names again, keyed as the built-in type is, succeeds and
changes nothing, so code that registers its own copy of the Annex E IDL keeps
working. `-Dbuiltin-types=false` leaves them out.

## Build flags

The zzdds `build.zig` controls which binding artifacts are generated and
installed via per-language flags:

```
zig build -Dc-binding=true      # dcps.h + zidl_cdr.h → zig-out/include/
                                # libzzdds.so         → zig-out/lib/
zig build -Dcpp-binding=true    # implies -Dc-binding; also dcps.hpp
zig build -Djava-binding=true   # Java sources + dcps_jni.c → zig-out/java/
                                # zzdds.jar + zidl-cdr-java.jar → zig-out/share/java/
                                # libzzdds_jni.so           → zig-out/lib/
zig build -Dpython-binding=true # Python package + _zzdds_py abi3 ext → zig-out/python/
                                # py.typed + _zzdds_py.pyi + zidl_cdr → zig-out/python/
zig build -Drust-binding=true   # zzdds + zidl-cdr Rust crates        → zig-out/rust/
zig build test-bindings -Dc-binding=true -Dcpp-binding=true -Djava-binding=true -Dpython-binding=true -Drust-binding=true
                                # compile/run Zig, C, C++, Java, Python, and Rust generated wrapper smoke tests
```

`-Djava-binding=true` implies the C-ABI prerequisite (needed for the JNI
bridge to link against `libzzdds`). It requires a JDK (`JAVA_HOME` pointing at
one, for `jni.h`) and generates entity Java classes (`*Impl.java`), a prebuilt
Java 8+ SDK JAR (`zig-out/share/java/zzdds.jar`), the JNI bridge (`dcps_jni.c`,
compiled into `libzzdds_jni.so`/`.dylib`/`zzdds_jni.dll` with `$ORIGIN`/
`@loader_path` RPATH), and the hand-written `io.zzdds.runtime.ZzddsRuntime`
native runtime shim used by `--plugin zzdds` typed DataWriter/
DataReader classes.

`-Dpython-binding=true` likewise implies the C-ABI prerequisite. It requires
Python 3.11+ development headers (`Python.h`, plus `python3.lib` on Windows)
and installs the `zzdds` package (`dcps.py`, `zzdds.py`, `runtime.py`,
`_zzdds_py.abi3.so`/`.pyd`, `py.typed`, `_zzdds_py.pyi`) alongside `zidl_cdr`
under `zig-out/python/`. Self-contained `cp311-abi3` wheels (bundling `zzdds`,
`zidl_cdr`, `libzzdds`, typing stubs, `zidl`, and `zidl-gen-zzdds`) are built with
`scripts/build_python_wheel.py` and attached to GitHub releases alongside the
per-platform bundles and `zzdds-<version>.jar`.

`-Drust-binding=true` also implies the C-ABI prerequisite. It requires a Rust
toolchain (`rustc`, plus `cargo` for Cargo path consumers) and installs the
relocatable `zzdds` (`Cargo.toml`, `build.rs`, `src/{lib,runtime,dcps,ext_gen}.rs`)
and `zidl-cdr` crates under `zig-out/rust/` following the pure-Rust `zidl-cdr` +
C-ABI `libzzdds` split described in
[`design/rust-bindings-plan.md`](design/rust-bindings-plan.md). On Windows MSVC,
link Rust binaries with `-C link-arg=/STACK:8388608` (matching C/C++ `/STACK:8388608`
and Java `-Xss8m`) so native config parsing has an 8 MiB main-thread stack.

Zig is always built (it is the runtime, not a binding). The `.NET` flag is not
yet implemented; it will also set the C-ABI prerequisite when it arrives.

---

## Version coupling

User TypeSupport is generated targeting a specific zzdds API surface. If that
surface changes across a major version boundary, users must regenerate their
TypeSupport files. The practical mitigation is a `--runtime-version <N>` flag
on `zidl` that pins the generated import paths and interface shapes to a named
API tier. zzdds maintains that tier throughout a major version — the same
pattern protobuf/gRPC use for generated stub compatibility. This flag is not
yet implemented; it becomes relevant when the first stable API tier is declared.

## Planned read/take failure contract

The concurrency specification proposes the following behavior; it is not a claim that
current generated helpers already implement it. Bindings using foreign conversion
(for example Java, or conversion with application hooks) may fail after sample selection.
Such a failure leaves selected samples READ and their instances NOT_NEW. A later read/take
using NOT_READ or NEW masks, including equivalent ReadCondition/QueryCondition masks, may
skip samples the application never received.

After that failure, retry with ANY sample and view state masks if recovery is needed,
subject to normal retention/expiry/deletion. Applications unable to tolerate this should
avoid those state filters on such bindings. Failed takes restore still-eligible retained
samples, but can temporarily hide them from concurrent callers. The certified native path
is unaffected only when conversion and final transfer are non-reentrant and infallible
after selection; C/C++/Zig language choice alone does not establish that capability.

See [the access contract](design/concurrency/operations.md#prepared-readtake-selection-claims-and-failure) and
[binding result mappings](design/concurrency/operations.md#binding-visible-prepared-access-failures) for effect phases and the
separate case of an output container failing after successful consumption.

## Native CDR development builds

With the shared-native zidl migration, `-Dzidl-source=/absolute/path/to/zidl`
selects the new generator, native runtime and shared C ABI archive together.
The SDK and binding smoke tests link that archive; building it requires Zig,
while installed C/C++ applications keep their normal compiler and link names.
The dependency is pinned to zidl release `v0.3.29-zig.0.17.0`, which includes
the shared-native runtime migration. Zig consumers obtain `zidl_cdr` and
`zidl_bindings` through the zzdds dependency so generated and handwritten code
share module identity.
