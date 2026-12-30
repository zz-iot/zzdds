# Checked admission

Every TypeSupport registration is checked (XTypes 1.3 §7.2.2.7, §7.2.4: a
sample the reader can't construct is discarded).
`zzdds_register_type_support_checked` and its `_ctx` and `_batch` variants
install a C registration on the checked sample-processing path; the unchecked
`zzdds_register_type_support` family and native hash-only registration were
removed. The callback receives encapsulated DDS bytes and an explicit key-only
flag, and returns status plus a hash. Nonzero status discards the sample before
protocol history and DCPS history: its sequence number is acknowledged, so it
is not repaired, and it counts in SAMPLE_LOST. The same hook handles DATA,
reassembled DATA_FRAG and prematch replay. An inline key hash does not bypass
processing; the processor's hash replaces it. Protocol end markers retain their
existing handling.

Generated C/C++ values supply `<Type>_process_sample_from_cdr`. Generated Zig
registration uses the native equivalent, `DomainParticipantImpl.registerTypeSupport`
with a required `process`; Java, Rust and Python register through the `_ctx_batch`
and `_batch` variants with their generated `processSampleFromCdr`/
`process_sample_from_cdr`. That callback uses ordinary decoding/evolution defaults, not an
all-required-field validation policy. Checked endpoint kinds use explicit keyedness metadata. Keyless ALIVE samples must still decode;
a successful all-zero hash is valid and never used as an error sentinel.

```c
int rc = zzdds_register_type_support_checked(
    participant, "Module::Topic", Module_Topic_process_sample_from_cdr,
    Module_Topic_has_key, NULL);
```

Register before creating topics. A checked entry is immutable: equivalent
callbacks and context are idempotent; conflicts and late installations reject. This avoids modifying
callbacks on published endpoints. The native equivalent is
`DomainParticipantImpl.installCheckedTypeSupport`, which transfers ownership
only on a new successful install and supports a pure equivalence callback.

The adapter holds a base reference owned by the participant, plus independent
processor references for protocol readers and getter references for DCPS readers.
The getter pin covers query/filter operations through reader retirement, even
when the protocol reader has already retired. Context cleanup waits for the last
reference, including deferred endpoint retirement. The ctx API takes ownership
only on a new successful install. Equivalent registration with the same ctx does
not take or release it again; failure leaves ownership with the caller. Processing
callbacks must be reentrant: different readers can invoke one registration
concurrently. They run synchronously under a protocol reader lock and must not call DDS
APIs, retain payloads or block.

Lifecycle notifications with no encoded key value preserve a supplied hash for
keyed types and use zero for keyless types. Nonempty lifecycle data is checked
with key_only=1. Keyless callbacks must still check nonempty ALIVE data.

Tests:

- `test-c-abi-typesupport`: context/bare registration, valid zero hashes,
  rejection (acknowledged, counted lost, never delivered), DATA_FRAG/prematch, immutable
  registration and cleanup pins; checks automatic installation on an actual
  legacy DataReader too.
- `test-checked-admission-generated`: compiles
  actual generated C callbacks and exercises keyed/keyless rejection on real
  readers, genuine key-only shapes, MU checks and ordinary evolution defaults.
- Existing experimental `test-typesupport-library` remains separate and uses its
  restricted wire-validator ABI. Its registration path is unchanged.

The generated fixture runs as part of `zig build test` using the published zidl
dependency.
