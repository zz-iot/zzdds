# Shared-memory payload segments

Status: proposed. Phase 5 of `shmem-zero-copy.md` (part A): a same-host
reader gets a large sample as a reference into its writer's shared memory,
instead of a copy in its inbox. Builds on the inbox transport of phase 4
(`shmem-inbox-transport.md`), as revised there: 32-bit participant keys, and
no shared atomic wider than 32 bits.

## Goal

Two participants on one host, both using the shared-memory transport,
exchange a large sample with no copy of its payload between the writer's
serialization and the reader's use of it:

- the writer serializes into a chunk of its participant's **segment**, and
  its history keeps that chunk;
- the DATA to a same-host reader carries a **reference** to the chunk instead
  of the payload, so it is never fragmented, however large the sample;
- the reader's DCPS store and its loans use the chunk where it lies, mapped
  read-only.

Everything else stays as it is: RTPS messages, reliability, QoS, discovery,
and remote readers, which get the payload inline from the same chunk.

### Non-goals

- **Eliding HEARTBEAT and ACKNACK** over shared memory. That's still the
  roadmap item "Reliability traffic on reliable transports". References make
  it cheaper to leave: a repair resends a reference, not the payload.
- **References for discovery data.** SPDP and SEDP stay on UDP.
- **Security-protected payloads.** A writer whose payloads are transformed
  sends them inline, as on any transport.
- **Sharing between users.** The per-user directory stays the trust boundary.

## What phase 5 needs that phases 1–4 don't give it

Traced from the code:

- **Each layer owns a private copy of the payload.**
  - Writer: `HistoryCache` owns each change's bytes (`CacheChange.data`, freed
    with `rawFree` at `data_alignment`). Sending a change copies it again:
    `sendChangeToAllLocked` dupes the payload before it unlocks, and
    `replayBatchUnlocked` dupes each change of a batch, since a change may be
    evicted once the writer's lock is released.
  - Reader: `HistoryCache.addReaderChange` copies the received bytes (copy 5
    of `shmem-zero-copy.md`). An out-of-order change is copied again into
    `WriterProxy.pending_changes`, and a change held before its writer matched
    into the `UnmatchedCache`. Then `DataReaderImpl.onDataCb` copies it into
    a `PendingChange` (copy 6).
- **The reader's RTPS cache keeps payloads nobody reads.** Apart from tests,
  `StatefulReader.cache` is read only to pass the change it just added to
  `on_data`. It is never trimmed except by `KEEP_LAST`, and every received
  change has the NIL instance handle. So a `KEEP_LAST` N reader keeps N
  payloads more than it needs, and a `KEEP_ALL` reader keeps every payload it
  has ever received, until it is deleted, scanning all of them for a duplicate
  on each arrival. That is a leak today, whatever the transport, and it would
  pin every chunk a reader was ever lent.

  A reference has to be held by whatever holds the sample, and released when
  the last holder lets it go. So the payload has to become a shared handle
  first, and the RTPS cache has to stop holding it (see Payload handles).
- **A full lane is reported as `completed`.** `ShmemTransport.vtSendGather`
  drops the message and counts it, and the writer never learns of it. That is
  right for an inline payload, which the writer's history still holds. A
  reference also took a count in the writer's segment, which the dropped
  message will never give back (see Sending a reference).
- **The writer decides how to send a change once, for every reader.**
  `sendChangeToAllLocked` fragments when `ch.data.len > frag_size`, for all
  proxies alike. With references, a same-host reader gets one unfragmented
  DATA while a remote reader gets DATA_FRAGs, so the decision moves to each
  proxy.
- **The writer can tell a same-host reader from its proxy.** Locator selection
  keeps only the best tier, and a reachable `shmem` locator is tier
  `loopback`, so a proxy whose `effectiveLocators()` is a `shmem` locator is a
  same-host reader. Its `key` names the reader's participant.

## Design

### Payload handles

A change's payload becomes a **`PayloadRef`**: its bytes and an owner that
counts its holders.

- **Owners:**
  - *heap*: an allocation, freed with the last holder;
  - *chunk*: a chunk of this participant's segment, retired with the last
    holder (see The segment);
  - *remote*: a hold on a chunk of another participant's segment, given back
    with the last holder (see Holding and giving back).
- **The reader's RTPS cache stops keeping payloads.** `deliverLocked` hands
  the change straight to `on_data`; the DCPS store is the reader's cache.
  Duplicates are already caught by `WriterProxy.received` before delivery.
  This alone removes copy 5 and the leak above, on every transport.
- **Retain and release, never copy.** The writer's history, its send
  snapshots and replay batches, `pending_changes`, the `UnmatchedCache` and
  the DCPS store each retain the handle where they copy today, and release it
  where they free. A read loan already pins its `PendingChange`, which holds
  the handle.
- **Counts are local.** A handle's count is an ordinary atomic in this
  process, whatever its owner. Only a chunk's owner, when its last local
  holder releases it, touches shared memory.
- **What leaves through the API still leaves as now.** A copy-mode take
  (`TakenSample`, `OwnedRawSample`) hands the caller memory it frees with the
  reader's allocator. Today `takeOutLocked` moves the sample's allocation out,
  and copies it only when a read loan pins it (`copyPinnedLocked`). With
  handles it still moves a heap allocation whose handle has no other holder,
  and copies otherwise: a pinned sample, or a remote chunk, which only its
  owner may free. Only loans and views point into a chunk.

This is useful without shared memory. On every transport it removes copy 5 and
the leak, copy 6 for a sample that arrives out of order or before its writer
matched, and the writer's copies to send. It lands first, on its own (see
Pull requests).

### The segment

Each participant with payloads enabled owns one segment: a **control area**,
created at start, and **extents** of payload memory, created as needed up to a
cap. They are shared objects in the per-user directory, named from the
participant key like its inbox:

| Object | Linux (`<dir>/`) | macOS (`shm_open`) | Windows (`Local\`) |
|---|---|---|---|
| control area | `<key>.ctl` | `/zz<token><key>c` | `zzdds-<token>-<key>-ctl` |
| extent `n` | `<key>.x<n>` | `/zz<token><key>x<n>` | `zzdds-<token>-<key>-x<n>` |

`n` is the extent's index, in hex. Names outside the directory carry the host
token, as the inbox's do, since keys are unique only within a directory.
macOS names stay within 31 bytes: `/zz`, 24 hex digits, `x` and at most 3
more, as there are fewer than 4096 extents (see Configuration).

Linux allocates each object in full when it creates it (`fallocate`), as it
does the inbox, so a full `/dev/shm` fails a creation rather than a later
write. The owner keeps a handle to every object
on Windows, where a mapping keeps its name only while one is open.

**Who maps what:**

- the owner maps everything read-write;
- a reader participant maps the control area read-write, and extents
  read-only, lazily, when a reference first names one.

So a reader can change only the control area, and only its own fields there
(see The reader table), never a payload.

**The segment never shrinks while its participant lives.** Extents are added
up to `segment_max_bytes` and kept. A reader therefore never sees an extent
disappear under a reference, and keeps its mappings until the writer
participant leaves.

#### Chunks and size classes

- **Size classes** are powers of two from 4 KiB to 1 MiB.
- **Regular extents** are `segment_extent_bytes` (8 MiB by default), cut into
  1 MiB **slabs**. A slab serves one size class at a time and goes back to the
  extent's free slabs once all its chunks are free.
- **A payload larger than 1 MiB** gets a **dedicated extent**: one chunk,
  rounded up to the page size. Once that chunk is free, the dedicated extent
  serves the next payload larger than 1 MiB that fits in it.
- **Payloads below `inline_below`** (4 KiB by default) are never chunks. They
  stay on the heap and always travel inline: below that size, a copy costs
  less than a chunk's accounting.

#### The control area

No shared field is wider than 32 bits, and each is touched only with atomics
of its own width, as in the inbox. The header, the extent table and each
reader-table entry start on a 128-byte line of their own, as the inbox's
parts do. Chunk headers are packed instead (below). Its parts:

- **Header:** magic, layout version, the number of reader-table entries, and
  the number of extents **begun**, which only grows. Each extent's size and
  kind (regular or dedicated) follow in an extent table sized for the cap:
  `segment_max_bytes / 1 MiB` entries, since no extent is smaller, so fewer
  than 4096.
  - **Creating an extent:** the owner first adds one to the begun count, then
    creates and allocates the object, and its chunk headers, and only then
    stores the extent's size in its table entry, with release. An entry whose
    size is 0 is unfinished, and nothing maps it. A reference names only a
    finished extent.
  - **A creation that fails** (a full `/dev/shm`, say) removes whatever it
    made of the object, and leaves its entry unfinished. The owner creates
    one extent at a time, so only the last begun entry can be unfinished,
    and the next creation retries that entry instead of adding to the count.
    Failures therefore never use up the table.
  - **The begun count stays within the table.** A creation that would take
    it past the table's size fails as one past the cap does: the loan fails
    with `OUT_OF_RESOURCES`. Since failures reuse their entry and every
    extent is at least 1 MiB, the cap is reached first, but the owner checks
    the count anyway before indexing the table.
  - **A crash between the two** leaves an object the table doesn't describe,
    but its index is below the begun count, so the reaper still finds its
    name (see Platform).
- **The reader table** (below).
- **Chunk headers:** a regular extent gets one header per 4 KiB of its bytes,
  and the chunk at offset `o` uses the header at `o / 4096`. A dedicated
  extent gets one. The headers of an extent are allocated in the control area
  when the extent is created, so the control area is sized for the cap.

A chunk header holds:

- its **length**, the payload's bytes (`u32`);
- its **generation**, bumped each time the chunk is reused (`u32`);
- one **count** (`u16`) per reader-table entry: the references to this chunk
  sent to that reader and not yet given back.

With 64 entries, that's 136 bytes per 4 KiB of regular extent, about 3%. The
control area of a 256 MiB cap is about 8.5 MiB, most of it never touched.

Chunk headers are packed, not one party to a line. The owner alone writes
length and generation. Each count is written by the owner and one reader, but
64 counts take a whole 128-byte line, so the readers of one chunk share it.
Each count is its own atomic, so sharing a line costs only contention when
several readers give back the same chunk at once, never correctness. A line
per count would make a 4 KiB chunk's header 8 KiB, twice the payload.

A 16-bit atomic is no wider than 32 bits, so every target has it lock-free.
Checked with Zig 0.17.1: a 16-bit compare-and-swap and subtract compile inline,
with no library call, for i686, ARMv7-A, 32-bit PowerPC, MIPS32 and RV32. Where
the CPU has no 16-bit form, the compiler works on the 32-bit word around the
count with load-linked and store-conditional.

#### Allocation and retirement

- **Loans.** A writer's `loan_payload(size)` takes a chunk when payloads are
  enabled and `size` is at least `inline_below`, and a heap loan otherwise, as
  now. When no chunk fits under the cap, even after the retired list is
  scanned, the loan fails with `OUT_OF_RESOURCES`, as `shmem-zero-copy.md`
  decided (its decision 7). It never quietly falls back to the heap. Since
  every generated write serializes into a loan, a full segment fails a write
  of a large sample, whichever readers it goes to. The cap has to be sized for
  the participant's writers' histories, their outstanding loans, and what
  readers' quotas let them pin.
- **Adopting.** `addLoanedWriterChange` adopts the chunk as the change's
  `PayloadRef`. It records the payload's length in the chunk header. A loan
  whose payload came out smaller keeps its chunk, rather than shrinking or
  copying it as `fitLoan` does for the heap.
- **`write_raw`** copies the caller's bytes into a chunk when they are large
  enough, instead of onto the heap.
- **Retiring.** When the last local holder of a chunk releases it, the chunk
  goes on the segment's **retired list**. A retired chunk whose counts are all
  zero is freed: its generation is bumped, and it goes back to its size class.
  The list is scanned when a loan finds no free chunk, and on the transport's
  sweep timer.
- **Only the owner frees.** No other participant ever frees or reuses a chunk.

### The reader table

One table per segment, in its control area, with `readers` entries (64 by
default). An entry holds three 32-bit words:

- `holder`: 0 when free, else the reader participant's key;
- `state`: *active*, *departing*, or *copies-only*;
- `outstanding`: the bytes of chunks lent to that reader and not yet given
  back.

An entry's index names its count in every chunk header.

- **Claiming.** A reader participant claims an entry in a writer
  participant's segment when it first matches one of that participant's
  writers through a `shmem` locator. It maps the control area, then
  compare-and-swaps its own key into a free `holder`, or finds one it already
  holds. A full table, or a control area it can't map, means no entry, and
  that writer sends to it inline. As with a lane, one 32-bit
  compare-and-swap both claims the entry and says who holds it.

  The claim comes from the reader because it proves the reader has the
  control area mapped. A reader with an entry can therefore always give back
  what it was lent, even when it can't map an extent. It also proves the
  reader understands references: a participant of an earlier release, whose
  inbox has the same layout and so is reached by shared memory, never claims
  an entry, and gets everything inline.
- **Keyed by participant key**, not GUID prefix as `shmem-zero-copy.md` had
  it: the writer finds the reader's key in its proxy's `shmem` locator, the
  lane table already keys by it, and a 12-byte prefix can't be claimed with
  one 32-bit compare-and-swap.
- **Copies-only.** A reader that can't map an extent named by a reference (out
  of address space, say, which a 32-bit process runs out of sooner) can't read
  that sample: it gives the count back and counts the sample lost. A RELIABLE
  reader then asks for it again, and the repair would be another reference
  into the same extent, failing the same way, forever. So the reader also
  sets its own entry to *copies-only*, and the writer sends it every payload
  inline from then on, as to a remote reader. It loses zero-copy, not
  samples.
- **Departing.** A reader participant that no longer matches any of a writer
  participant's writers marks its entry *departing*, once it holds nothing of
  that segment. The writer sends inline to a departing entry, and frees it at
  the next sweep where its counts and `outstanding` are all zero.

### Sending a reference

For each DATA a writer sends to a proxy (live, replayed, repaired, or resumed
after a send that would block), it decides how the payload goes:

- **By reference** when all of these hold:
  - the proxy's locator is a `shmem` locator;
  - the payload is a chunk of this participant's segment;
  - the reader's key holds an *active* entry in this segment's table;
  - `outstanding` plus the chunk's size stays within `reader_quota_bytes`;
  - the entry's count for this chunk is below the `u16` maximum.
- **Inline** otherwise: DATA, or DATA_FRAGs past `frag_size`, from the chunk's
  bytes, exactly as to a remote reader.

**To send a reference**, the writer:

1. adds one to the entry's count in the chunk header, and the chunk's size
   (its size class, or a dedicated extent's size, not the payload's length)
   to `outstanding`;
2. builds a DATA with no serialized payload, whose inline QoS carries
   **`PID_ZZDDS_PAYLOAD_REF`** next to the change's usual inline QoS (key
   hash, status info, coherent sets, lifespan);
3. sends it through the transport;
4. if the transport says **`dropped`**, takes back step 1: that count and
   those bytes, and nothing else.

Every reference therefore carries exactly one count, and a retransmission is a
new reference with a count of its own. A chunk stays held while any reference
to it is in flight, even if `KEEP_LAST` evicts its change meanwhile.

**`PID_ZZDDS_PAYLOAD_REF` = `0xC003`**: vendor-specific (`0x8000`) and
must-understand (`0x4000`), so a receiver that doesn't know it ignores the
whole DATA rather than taking it for an End Coherent Set marker, which a DATA
without a payload otherwise is. Its value, in the submessage's byte order:

| Field | Type | Holds |
|---|---|---|
| `segment` | u32 | the writer participant's key |
| `extent` | u32 | the extent's index |
| `offset` | u32 | the chunk's offset in the extent |
| `length` | u32 | the payload's bytes |
| `generation` | u32 | the chunk's generation |
| `charge` | u32 | the bytes step 1 added to `outstanding` |

A reader gives back exactly `charge`. It can't work the chunk's size out from
`length`: a loan that came out smaller keeps its larger chunk (see Adopting),
and size classes are the owner's private state. So the reference says what it
cost, and the reader keeps that with its hold.

The unused scaffolding PIDs `ZZDDS_SHMEM_UNICAST_LOCATOR` (`0x8001`) and
`ZZDDS_SHMEM_ZC_LOCATOR` (`0x8002`) go away, as the `shmem_zc` locator kind
did in phase 4.

**A new `SendOutcome`, `dropped`:** the message was lost at the receiver, as
a datagram a full socket buffer drops. Every caller treats it as `completed`,
except a send of a reference, which takes back its count. Only the
shared-memory transport returns it, for a full lane or a peer that has hung
up. The composite passes it through.

The writer never waits on a reader: a reader at its quota gets inline copies,
and a full lane drops, as in phase 4.

### Receiving a reference

**Only the shared-memory transport delivers references.** A writer counts a
reference only into its own segment, and sends it only through a lane. The
transport gives each message the producer's `shmem` locator as its source,
so a reference is honored only when the source is a `shmem` locator whose
key is `segment`. Any other is dropped with nothing given back, since no
writer counted it, and its DATA with it. A forged reference over UDP
therefore can't give back someone else's count.

**From the lane on, the receiving participant owns every reference it reads.**
Once the consumer has read a record out of its lane, no writer can take the
count back, so every path that loses the message must give its references
back:

- **The ingress queue** can drop a message after the inbox has consumed it.
  `ingressTryReceive` returns true, which tells the transport the record is
  taken, also when the message is too large for the budget, when `queueIngress`
  can't allocate its copy, and when the runtime refuses it at close. A queued
  message can also be discarded at close without being processed.
- **The adapter** can discard a message before its DATA is dispatched: one
  from an ignored participant, or one malformed partway.

Each of these gives back the references in a message from a `shmem` source,
by walking it as the adapter does. The walk reads submessage headers and
inline QoS in place, and allocates nothing, so it works when memory has run
out. Leaving the record in its lane instead, until it fits, would stall that
lane behind a message that might never fit. A message malformed before a
reference keeps that reference's count until the reader's entry is reset,
which only a broken writer can cause.

The adapter resolves every reference in a message before dispatching any of
its submessages, so a later submessage that fails can't strand one. For each:

1. **Find the segment:** the reader's own claimed entry in the segment that
   `segment` names. A reference to a segment where this participant holds no
   entry is dropped. There is nothing to give back, since no writer could have
   counted it. One that arrives after the entry became *copies-only* was sent
   before the writer saw that: it is dropped and its count given back, and the
   repair comes inline.
2. **Check the reference** against the control area: the extent is finished,
   the chunk lies inside it at a valid header, and the header's generation and
   length match. A reference that fails is dropped, and its count given back
   at once (the sample is lost, and a RELIABLE reader repairs it).
3. **Map the extent** read-only, if it isn't mapped yet. A failure marks the
   entry *copies-only* and gives the count back.
4. **Take a hold** (see Holding and giving back), and make a *remote*
   `PayloadRef` whose bytes are the chunk's.

Dispatch then proceeds as for an inline payload: `pending_changes`, the
`UnmatchedCache` and the DCPS store retain the handle.
The adapter releases its own reference once the message is dispatched, so a
reference that no reader kept (a duplicate, an unmatched reader, a filter) is
given back then.

A sample this reader was partly reassembling from DATA_FRAGs, and then gets
by reference (a repair after a reader's entry became active), is delivered
from the reference, and its reassembly dropped.

Reading the chunk is safe while the hold lasts: the writer reuses a chunk only
once every count is zero, and this reader's count isn't. The lane orders the
payload's bytes before the message: the producer writes the chunk, then
publishes the record with a release store of `tail`, and the consumer loads
`tail` with acquire.

### Holding and giving back

The reader participant keeps, per writer segment, a table of the chunks it
holds: `(extent, offset, generation)` to a local hold count and the kept
reference's `charge`.

- **The first reference** to a chunk is kept: it becomes the hold.
- **A duplicate** (a second reader endpoint, or a retransmission) gives its
  count back at once, with its own `charge`, and adds a local holder to the kept
  hold.
- **When the last local holder releases it** (the DCPS store, a loan,
  `pending_changes`), the hold gives back the kept reference: it subtracts
  one from its entry's count in the chunk header, and the kept reference's
  `charge` from `outstanding`.

Each give-back is one atomic operation on the reader's own count, then one on
its own `outstanding`, so a crash leaves each either done or not, never
half-done. A count is given back exactly once, wherever the reference ends up:
kept, a duplicate, refused, or dropped with the message.

### Liveness

The three rules of `shmem-zero-copy.md` hold, with the signals phase 4 built:

- **A reader participant that leaves or dies** hangs up its doorbell
  connections. A writer whose transport reached that reader sees the hang-up
  (`peerHungUp`) and probes the reader's lock file. If the reader is dead, the
  writer resets that reader's accounting in its own segment: its count in
  every chunk header and its `outstanding` go to zero, and its entry is freed.
  That reader's references may still sit in a lane of its inbox, but nobody
  will read them.
- **A hang-up from a reader that lives** is not a departure. A reader hangs
  up on a producer whose lane it condemns (phase 4: a lane holding something
  other than messages), and goes on running, holding that writer's chunks.
  A reader that is closing also hangs up before it releases its lock file.
  So when the probe finds the lock held, the writer only stops sending to that
  reader by reference, and leaves its entry to the sweeps below, which free it
  once the reader is dead. Counts for references lost in a condemned lane stay
  until then; only a broken writer causes them.
- **A reader with an entry that the writer never reached** (refused, so
  everything to it went over the network) holds no counts. Each sweep probes
  the holders of entries the writer has no connection to (never reached, or
  hung up while alive), as phase 4 does for lane
  holders, and frees dead ones. Keys come from a counter, so a dead reader's
  key isn't handed to a new participant while its entry still waits for that
  sweep.
- **A writer participant that leaves or dies** removes its segment like its
  inbox: on a clean close itself, after a crash its reaper (on Windows, the
  kernel). Readers keep their mappings, and the samples they hold stay
  readable until released. A give-back then writes into a control area nobody
  reads, which is harmless. A reader unmaps a writer's segment when it holds
  nothing there and the writer has left: unmatched, and its lock file gone or
  lockable.
- **A stalled reader** (lease expired, lock held, connection open) keeps its
  entry and its pinned chunks, bounded by its quota, since it may resume.

**Holds outlive their participant.** `delete_datareader` refuses a reader with
a loan out, but a cascade deletes it, and the loan keeps the reader's storage
alive until it is returned (`DataReaderImpl.retireHandles`). If that
participant's transport closed meanwhile, its lock file would go, a writer
would reset its accounting, and the writer could reuse a chunk the
application is still reading. So a participant's remote holds, and the
mappings and claimed entries they use, belong to an object of their own,
which keeps the shared-memory transport open, its lock file with it, until
the last hold is released. A free lock file therefore means the reader holds
nothing more, or its process is gone.

### Configuration

```toml
[transport.shmem]
enabled = false                  # as in phase 4
payloads = true                  # payloads by reference, when shmem is enabled
inline_below = 4096              # smaller payloads always go inline
segment_extent_bytes = 8388608   # each regular extent, a multiple of 1 MiB
segment_max_bytes = 268435456    # the cap on all extents, below 4 GiB
reader_quota_bytes = 67108864    # most bytes lent to one reader at once, below 4 GiB
readers = 64                     # reader-table entries, 1 to 1024
```

The quota stays below 4 GiB so that `outstanding` fits its 32-bit word, and
an extent below 4 GiB so that an offset in it fits a `u32`. The cap stays
below 4 GiB too, and every extent is at least 1 MiB, so there are fewer
than 4096 of them, and an index fits 3 hex digits of a macOS name.

A participant whose segment can't be created runs with payloads inline, and
says so in a warning, as one whose inbox can't be created runs without the
transport.

### Platform

The phase 4 layer (`transport/shmem/platform.zig`) gains:

- the `control` and `extent` objects, named as above, beside `inbox`;
- opening an object read-only (`O_RDONLY` and `PROT_READ`; on Windows
  `FILE_MAP_READ`);
- sweeps that remove a dead participant's control area and extents with its
  inbox. On POSIX the reaper unlinks every `<key>.x<n>` below the begun count
  in the control area's header, finished or not, ignoring names already
  gone, and then the control area. A participant that dies before its control
  area exists has created no extent.

## What changes for a sample

For a large sample between two processes on one host, by reference:

| # | After phase 4 | After phase 5 |
|---|---|---|
| 0 | struct to CDR, into a heap loan | into a chunk |
| 1 | none (the history adopts the loan) | none |
| 2-3 | one copy into the lane, as DATA_FRAGs | a reference in the lane |
| 4 | record into ingress | the reference's record only |
| 5 | into the RTPS reader's cache | none (gone for every transport) |
| 6 | into the DCPS store | none: a hold |
| 7 | CDR into the struct, or a view of a loan | unchanged |

The payload is written once, by serialization, and read in place.

## Changes to `shmem-zero-copy.md`

- **Payload handles**, and a reader RTPS cache that keeps no payloads, come
  first, for every transport (not in its phasing).
- **The reader table is keyed by the 32-bit participant key**, not GUID
  prefix, so one 32-bit compare-and-swap claims an entry and names its
  holder. Nothing in shared memory is wider than 32 bits.
- **The segment never shrinks**, and a dedicated extent is reused, rather than
  added and removed per sample.
- **A reader can mark its entry copies-only**, so a reader that can't map an
  extent still gets its samples.
- **A writer resets a reader on its doorbell hang-up** once a probe finds it
  dead, not only when a sweep finds the reader's lock file free.

## Testing

- **Payload handles** (no shared memory): the whole suite, with
  DebugAllocator and TSan, plus tests that a `KEEP_ALL` reader holds no
  payload once it has been taken, that loans and copy-mode takes behave as
  before, and that coherent sets, `KEEP_LAST` eviction and reader deletion
  release every handle.
- **Segment, unit tests,** single-process, two mappings standing in for two
  processes:
  - size classes, slabs, dedicated extents and their reuse, growth to the cap;
  - retirement: a chunk freed only once its counts are zero, with its
    generation bumped;
  - claiming, departing, copies-only and freeing entries;
  - the reset of a dead reader, and no reset for a live reader that hung up;
  - an extent begun but never finished, swept by the reaper, and a failed
    creation retried at the same index;
  - give-backs racing the writer's reuse, with the runtime's deterministic
    test seams.
- **Writer and reader, in-process** over two transports in one test:
  - by reference, then inline once the quota is reached, then by reference
    again;
  - a full lane: `dropped`, the count taken back, the sample repaired;
  - duplicates, refused references (bad generation, bad offset) and an
    extent that won't map;
  - references given back when ingress drops their message (too large, no
    memory, closing) and when the adapter discards it;
  - a reference arriving over UDP, or naming a segment other than its
    sender's, ignored with no count given back;
  - mixed readers: one by reference, one remote over UDP, from the same chunk.
- **Multi-process tests** (`integration-tests`): large samples by reference,
  reliable and best-effort; a reader killed while holding chunks, and its
  accounting reset; a writer killed while readers hold its chunks.
- **Interop:** the dds-rtps suite with shared memory and payloads enabled.
  `PID_ZZDDS_PAYLOAD_REF` only travels in lanes, so other vendors never see it.

## Pull requests

1. **Payload handles,** in two commits:
   - the reader's RTPS cache stops keeping payloads, which fixes the
     `KEEP_ALL` leak and removes copy 5;
   - `PayloadRef` with heap owners, through the writer's history and send
     paths, `pending_changes`, the `UnmatchedCache` and the DCPS store.
2. **The segment:** the platform objects and read-only mapping, the control
   area and extents, size classes and slabs, chunk headers, retirement, the
   reader table and its states, and sweeps. Pure shared-memory code, with unit
   tests. It needs phase 4's revision (its pull request 5) first: 32-bit
   keys from the counter.
3. **References:** the chunk owner and segment-backed loans, the per-proxy
   decision in every send path, `PID_ZZDDS_PAYLOAD_REF`, `SendOutcome.dropped`,
   resolving and holding on the reader side, liveness, configuration, the
   multi-process tests, and the CI leg running with payloads enabled.

## Open questions

- **Must-understand on a vendor PID.** `0xC003` relies on RTPS's rule that a
  receiver ignores a submessage with a must-understand parameter it doesn't
  know; check how the rule reads for a vendor-specific PID. Nothing depends on
  it: only readers that claimed an entry get references.
- **The defaults** (`inline_below`, extent size, cap, quota) are guesses until
  measured. The zzest performance work should size them.
- **A dedicated extent stays at its size** once created, so one burst of very
  large samples keeps its memory, within the cap, for the participant's life.
  Coalescing or releasing idle dedicated extents would need readers to learn
  that an extent went away.
- **Typed takes** still copy into the application's struct (copy 7). Part B's
  view types read in place; a plain typed take could also decode straight from
  the handle instead of from a `TakenSample` copy, which would save one more
  copy on every transport.
