# Thread Model and Type Information

This document describes current behavior. Proposed future behavior is tracked in the
[listener execution contract](concurrency/listeners.md#listener-execution-contract) and
[concurrency design](concurrency/architecture.md#concurrency-model-state-ownership-and-progress); those drafts do not describe implemented guarantees.
Every participant runs on the shared runtime (docs/design/concurrency/runtime.md). The
runtime's [thread mapping](concurrency/runtime.md#thread-mapping) says where each thread
of the earlier threaded implementation went.

## Current Thread Ownership

zzdds starts no thread of its own: participants, transports, discovery and writers run as
turns and timers on the participant's runtime, whose hosted workers (or the application,
through `drive()`) make progress. A Zig application's `trace.AsyncRingSink` drains on the
runtime it is attached to, or wherever the application calls its `flush()`.

`DomainParticipantImpl.checkTimers()` walks active writers and readers and fires
deadline/liveliness status updates. It runs as a timer on the participant's runtime, armed
for the earliest time anything is due; a manual runtime runs it from `drive()`.

`UdpTransport` and `TcpTransport` start no thread: their sockets are sources on their
runtime's backend, which they must be attached to before they listen (or, for TCP, send).

Listener callbacks run as turns of their participant's listener group, on a runtime worker
(or inside the application's `drive()`), not on the stack of the call or receive that
raised their status. The exception is an explicit traversal: `Subscriber.notify_datareaders()`
invokes a reader's `on_data_available` on the calling thread when it can start at once. When
that reader's callback, or the listener object it shares, is already running elsewhere, the
status is queued for a later turn instead, so the call can return before the callback has
run. Either way one listener object runs one callback at a time
(docs/design/concurrency/listeners.md). Application listeners should still avoid blocking:
a blocked callback holds a worker.

`WaitSet.wait()` blocks only the calling thread.

Concurrent `DataWriter.write()` (and the `dispose`/`unregister_instance`/`write_raw`
family) from multiple application threads on a *single* writer is safe: the RTPS
`StatefulWriter`/`StatelessWriter` layer is internally locked, and `DataWriterImpl`'s own
per-write state (`last_sn`, the `get_key_value` key registry) is guarded
(`src/dcps/writer.zig` — atomic `last_sn`, `instances_mu`). Ordering between concurrent
writes is not defined — they interleave — but no write is lost or corrupted.

## Single-Threaded Use

A manual runtime runs everything a participant does from the application's
`drive(budget, max_wait)`, with no thread started by zzdds
(docs/design/concurrency/runtime.md#manual-runtime-driving-and-external-loop-integration).
Integrating with an external event loop is specified there but not implemented.

## Type Information Registration

XTypes support covers announcing and serving a type's metadata:

- `DomainParticipantImpl.registerTypeMetadata(type_name, type_information, type_objects)`
  copies zidl's generated TypeInformation and TypeObjects into the participant's
  `xtypes.Registry`, which is guarded by its own leaf lock. Entries are immutable once
  registered and live as long as the participant; registering a name again with the same
  bytes succeeds, and with different bytes is refused.
  Each generated `TypeSupport` register call makes it after its type support registers,
  ignoring the result, for every type zidl generates metadata for.
- SEDP writer and reader announcements include `PID_TYPE_INFORMATION` when `-Dxtypes=true`
  and the type's metadata is registered.
- The TypeLookup server's request reader runs under the builtin reader's lock, so it only
  queues each request; the reader's on_flush answers them, with no reader lock held,
  writing to the reply writer. A request whose instance name names another participant is
  ignored.
- Matching decides each pair's types under `participant.mu` (`typeVerdictLocked`). When
  the identifiers differ, it asks the TypeLookup client (`Discovery.typeJudgement`),
  which takes discovery's lock and then the client's own, and only queues a fetch. The
  client fetches and compares on the runtime, in its timer. With its lock released, it
  tells `on_types_judged` through the source gate's lock, and the participant decides
  that participant's endpoints again. It copies their records under `participant.mu`,
  then runs the discovery handlers on the copies, as for an announcement.

Zig-native `TypeSupport` registration is separate from TypeInformation advertisement:
`participant.registerTypeSupport()` can provide `compute_key_hash` for keyed-instance
handling and optional `get_field` access for ContentFilteredTopic/QueryCondition
expressions.
