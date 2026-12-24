# History Cache Design

## What the cache stores

**Both writer and reader caches store serialized bytes (CDR SerializedPayload), not typed Zig structs.** This is a firm architectural decision with several interlocking reasons:

1. **RTPS reliability requires retransmit without re-serialization.** On NACK, bytes are read from cache and wrapped in a DATA submessage. If the cache held typed structs, every retransmit would need to re-serialize.
2. **Serialize once, send to N readers.** One CDR payload serves all matched readers (on the no-security path).
3. **The loan/zero-copy read API** only makes sense with stored bytes.
4. **DATA_FRAG reassembly** accumulates byte fragments; there is no typed object until reassembly is complete.
5. **XTypes type evolution**: a reader may hold a different schema version; it stores the raw bytes and deserializes with its own schema.

## CacheChange structure

```zig
pub const CacheChange = struct {
    kind: ChangeKind,               // ALIVE | NOT_ALIVE_DISPOSED | NOT_ALIVE_UNREGISTERED
    writer_guid: Guid,
    sequence_number: SequenceNumber,
    source_timestamp: RtpsTimestamp,
    instance_handle: InstanceHandle,

    // Pre-computed MD5 key hash from key fields only (RTPS §9.6.3.3).
    // Enables per-instance tracking without deserializing the full payload.
    // All zeros for keyless types.
    key_hash: [16]u8,

    // Complete serialized payload: 4-byte encap header + CDR bytes.
    // For locally-produced samples: always CDR2_LE (0x0011 encap ID, bytes {0x00, 0x11}).
    // For remotely-received samples: whatever the remote writer sent.
    // Writer cache: always plaintext. Reader cache: always plaintext.
    // Encryption/decryption happens at send/receive time, not here.
    data: []const u8,  // owned by the history cache allocator
};
```

## Encoding

- **Writer cache**: little-endian, in the representation the DataWriter offers (DDS-XTypes 1.3 §7.6.3.1.1): the first entry of its `DATA_REPRESENTATION`, else of its Topic's, else XCDR1. It is decided when the writer is created, as the policy cannot change. Every type encodes in both versions; `@mutable` types use PL_CDR in XCDR1 (§7.4.1.2) and PL_CDR2 in XCDR2. A writer whose offer is neither XCDR1 nor XCDR2 is not created.
- **Reader cache**: whatever encoding the remote writer sent — may be CDR_BE, CDR_LE, CDR2_BE, CDR2_LE. **The reader cache is routinely a mix of encodings** from different matched writers. The 4-byte encap header is self-describing; CdrReader (zidl-rt) handles all variants.
- The `DATA_REPRESENTATION` QoS policy is used during SEDP matching: a reader's list must contain the writer's offer, or they are QoS-incompatible. A reader without the policy accepts XCDR2 and XCDR1, the spec's default being XCDR1 alone; an endpoint that announces none is taken as XCDR1.

## Allocator strategy

**Decided (Phase 5):** Per-change heap allocation — simple, correct, easy to audit. The cache owns each `CacheChange.data` slice via the passed-in allocator.

Future upgrade path if throughput under sustained load becomes a concern:
- Slab/pool per topic (better throughput, bounded fragmentation)
- Ring-buffer of fixed-size blocks (best for predictable KEEP_LAST memory on embedded targets)

Neither upgrade requires changes to the `CacheChange` interface — only the allocator strategy inside `HistoryCache` changes.

## Known limitations

- **Per-instance behavior depends on a resolved instance handle.** `KEEP_LAST` eviction is
  per-instance: the cache trims the oldest change with the same `instance_handle`. For
  keyed data, that handle comes from inline `PID_KEY_HASH` or registered
  `TypeSupport.compute_key_hash`. If neither is available, samples fall back to the NIL
  handle and are treated as one instance.
