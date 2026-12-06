# Reliability over reliable transports

Status: built (2026-12-06). The roadmap item "Reliability traffic on reliable
transports (SHMEM, TCP)". Measured below.

## Goal

Between zzdds participants over shared memory or TCP, a reliable writer stops
paying for reliability twice:

- no HEARTBEAT after every sample, and so no ACKNACK answering it;
- no HEARTBEAT to a reader that has acknowledged everything;
- a large sample goes out whole, or in the largest fragments the transport
  carries, all at once, instead of as 16 KiB fragments the reader asks for
  one NACK_FRAG at a time.

A writer still repairs every loss, within one heartbeat period (200 ms): the
longest a lost sample waits over UDP today.

### Non-goals

- **UDP.** Unchanged.
- **The reader.** Unchanged. It already answers every non-final HEARTBEAT and
  NACKs what it lacks; everything here is the writer's.
- **A shared-memory reader's consumption as its acknowledgment,** which the
  roadmap item suggested. An inbox is one per participant, shared by every
  writer that sends to it, so how far it has been read says nothing about one
  writer's sequence numbers. Nor is a message read a sample kept: a reader
  can still drop a sample under its own limits (`pending_limits`,
  `reassembly_limits`) and NACK it later. Once ACKNACKs are rare, they cost
  too little to replace.
- **Discovery.** SPDP and SEDP stay on UDP, with their reliability as now.

## Today

A reliable writer, streaming to one reliable reader over any transport:

- **After each sample,** a non-final HEARTBEAT, which the reader answers with
  an ACKNACK (`sendChangeToAllLocked`'s `send_trailing_hb`). Two of every
  three messages are reliability.
- **Every 200 ms** (`HB_INTERVAL_MS`), a non-final HEARTBEAT to every reliable
  reader, answered with an ACKNACK, whether or not the reader has anything to
  acknowledge. Only a reader in the writer's own participant that has
  acknowledged everything is skipped (`is_local`).
- **A sample larger than `rtps.fragment_size`** (16 KiB by default): the reader
  gets fragment 1 and a HEARTBEAT_FRAG, then NACK_FRAGs the rest. A 1 MiB
  sample is 64 fragments and a round trip. Sending them all at once would
  overflow a UDP receive buffer, which is why it waits.

Over UDP each of these earns its keep: a datagram can vanish without a trace,
and only a HEARTBEAT tells the reader what it lacks. TCP and shared memory
deliver in order what they accept, and seldom lose anything without the
writer hearing of it.

## Which readers

A reader proxy is on a **loss-reporting path** when every locator selected for
it belongs to a transport that reports its losses:

- **Shared memory.** A message is in the reader's lane, which it reads in
  order, unless the send returned `dropped`: a full lane, or a peer gone
  (`shmem-inbox-transport.md`, Sending).
- **TCP.** A frame written to a connection arrives in order unless the
  connection breaks. A send that fails returns an error. A broken connection
  is dialed again under a new connection generation, and the writer replays
  its history to the reader (`checkConnectionGenerations`). A send the socket
  can't take holds the reader until it can, as today (`would_block`).
- **UDP.** Not loss-reporting.

The transport says so: a new `Transport.reportsLoss(locator)`, false by
default. TCP and shared memory return true, and the composite asks the
transport that owns the locator's kind. The proxy records the answer when its
locators are selected. Its path doesn't change under it: a shared-memory
peer keeps its path while it lives (`shmem-inbox-transport.md`, Alongside
other transports), and a TCP peer's locators are its own.

Only zzdds reaches zzdds over these transports. Their locator kinds are
zzdds's own, and read as such only from zzdds participants (#260). With the
reader unchanged, no other implementation ever sees the leaner traffic, and
nothing has to be negotiated.

## The writer, to a reader on a loss-reporting path

### No HEARTBEAT after each sample

A live DATA, inline or by reference, isn't followed by a HEARTBEAT, provided
it carries the SN after the last one this reader was sent. If the writer
skipped SNs for this reader, the HEARTBEAT follows as today, so the reader
learns at once that the skipped SNs aren't coming, or NACKs them. Today every
live SN goes to every reader in order, held readers included, so this guards
against a path no code takes yet. The proxy gains the SN it was last sent
live.

Unchanged:

- a coherent set's one HEARTBEAT after the set;
- the HEARTBEAT that ends a replay to a late joiner (`suppress_live_data`
  waits for the reader's answer to it);
- repairs, which answer the reader's NACKs.

### The periodic HEARTBEAT only while one is owed

The 200 ms HEARTBEAT goes to such a reader only while it owes an
acknowledgment: its `highest_acked_sn` is below the last SN sent. This
extends today's `is_local` rule.

It is also the backstop for every loss, reported or not. Whatever kept a
sample from arriving, the reader still owes it, so the next tick's HEARTBEAT
makes it NACK, and the writer resends. That covers:

- a full lane;
- a send error;
- a TCP connection lost with data in its buffers;
- a reader that dropped the sample under its own limits.

Under steady streaming the reader always owes something: it gets 5
HEARTBEATs a second and answers 5 ACKNACKs, where today it gets one of each
per sample. Idle, it gets none.

Idle means once the writer has answered one of the reader's ACKNACKs with a
HEARTBEAT naming it, though, which it does for the first even with nothing to
announce. A reader becomes ready (`on_reliable_writer_ready`) on such a
HEARTBEAT, and the one sent at the match may come before the reader has
matched the writer, and be ignored. Any ACKNACK shows the reader has matched,
so the HEARTBEAT that answers it is not. Until then the periodic HEARTBEAT
keeps going, as it did for every reader before, in case that ACKNACK was
lost.

The timer keeps running while any reliable reader is matched, sending or not.
It also checks TCP connection generations and probe deadlines.

### A HEARTBEAT when the writer needs an acknowledgment

A writer that is waiting on acknowledgments shouldn't wait a heartbeat period
for them. It sends a HEARTBEAT at once to every loss-reporting reader that
owes one when:

- `wait_for_acknowledgments` begins (`beginAckWait`) and readers owe it;
- a write blocks on RESOURCE_LIMITS;
- a write loan fails for want of shared-memory segment space. With
  `drop_acked`, an acknowledgment lets the history free its chunks;
- its unacknowledged changes reach half of what RESOURCE_LIMITS let it hold
  (`max_samples`, or `max_samples_per_instance` if smaller), so a streaming
  writer is acknowledged before a write has to wait. A writer without limits
  never waits on acknowledgments, nor does KEEP_LAST's depth make one wait:
  asking at half the depth would ask after every sample at the default
  depth of 1.

A reader gets at most one such HEARTBEAT until it answers or the next tick
comes. The periodic HEARTBEAT asks too, and counts as that one.

### Fragments

The fragment size becomes the proxy's, set with its locators:

- **UDP:** `rtps.fragment_size`, as today.
- **TCP:** a sample of up to 1 MiB, less 1 KiB for the message's headers and
  inline QoS, goes as one DATA. A larger one goes as DATA_FRAGs of 64,512
  bytes (64 KiB less the same 1 KiB), so that a DATA_FRAG's 16-bit length
  always holds it. The cutoff stays well below what a reader
  accepts from one peer: it drops a stream message over `maxPeerBytes()`, 3
  MiB (three quarters of the 4 MiB ingress budget), on every retry. A
  compile-time check holds the cutoff, with message overhead, under that
  limit. Since the reader may be another release, raising the cutoff later
  waits until every release it could meet accepts the larger messages.
- **Shared memory:** a lent payload goes by reference, as one DATA, as today.
  An inline one (below `inline_below`, or past the reader's quota) goes as one
  DATA of up to 64,512 bytes, which with its headers fits a lane record (64
  KiB, `max_message`), and otherwise as DATA_FRAGs of `rtps.fragment_size`,
  fragment 1 and a HEARTBEAT_FRAG first, as over UDP.

A transport gives its limit as `Transport.maxMessage(locator)`, and the proxy
records the sizes with `reportsLoss`. A path whose limit leaves no more than
`rtps.fragment_size` keeps that size.

Over TCP a reliable reader gets every fragment live, rather than fragment 1
and a HEARTBEAT_FRAG. A send that would block holds the reader from that
fragment, as it does today for a best-effort reader. The transport says so
with `Transport.blocksWhenFull(locator)`: a full path makes a send block
rather than drop it.

A shared-memory lane drops what it has no room for, as a UDP receive buffer
does, so its readers keep fragment 1 and NACK_FRAG, at the writer's fragment
size. This was measured, not foreseen: a 1 MiB flood that outruns the
reader's quota falls back to inline fragments. Sent all at once, 64,512-byte
fragments overflowed the 256 KiB lane, each NACK_FRAG repaired only the three
or four a lane holds, and throughput fell by 30%. With the writer's 16 KiB
fragments it rose about 1.9× over the old behaviour (see Measured).

A send that its transport reports dropped wasn't sent: the next sample to
that reader doesn't follow it, and gets a HEARTBEAT, so the reader NACKs
what it lost at once rather than at the next tick. A dropped fragment also
ends that sample's fragments, since the rest would only meet the same full
lane. Without this, drops waited for the 200 ms tick, which before came
after every sample.

The 16-bit submessage length can't describe a DATA over 64 KiB. For one, the
builder writes 0, RTPS's "extends to the end of the message", which only the
last submessage may use (RTPS 2.5 §9.4.5.1.3). Each DATA goes in a message of
its own, with nothing after it, and the builder asserts that nothing follows.
The parser already reads the convention. A DATA_FRAG never needs it, since
its fragment leaves room for its header.

A reader reassembles each sample at the fragment size its first fragment
came at. The implementation checks that a fragment of another size is
dropped, not placed, in case a path changes mid-sample.

## Testing

- **Writer unit tests,** over a mock transport that reports loss:
  - HEARTBEATs and ACKNACKs per hundred samples, counted with the tracer;
  - no HEARTBEAT to a caught-up reader;
  - a `dropped` send repaired within one tick;
  - one HEARTBEAT for each acknowledgment trigger, and no more until answered;
  - the fragment size for each path, and every fragment sent live, stopping
    at a drop.
- **Loss.** The lossy transport wrapper over the mock, with drops both
  reported and silent (send errors). Every sample still arrives.
- **Codec.** A DATA over 64 KiB, with inline QoS, is built with length 0 and
  parsed back.
- **Limits.** A 1 MiB sample over TCP arrives as one DATA, and a 3.5 MiB one
  as fragments.
- **Integration.** The multi-process shared-memory and TCP runs. The interop
  suite, over UDP, is unchanged.
- **Measurement.** Messages per sample, latency and throughput over TCP and
  shared memory, before and after, with the multi-process runner. These are
  the first such numbers for either transport.

## Pull requests

One PR, one commit per concern:

1. `Transport.reportsLoss`, the proxy's path, and the HEARTBEAT changes: none
   after each sample, the periodic one only while owed, and one on demand.
2. Fragment sizes per path, every fragment live, and submessages over 64 KiB.

## Decisions

1. **Writer only.** The reader is unchanged, so no older zzdds release, and no
   other vendor, has to agree to anything. Its one change, dropping a
   fragment laid out otherwise than its sample's first, guards against any
   writer.
2. **The periodic HEARTBEAT, while a reader owes one, is the backstop for every
   loss.** A loss-reporting transport only has to deliver in order what it
   accepts and lose little without saying so. It doesn't have to report
   every loss.
3. **ACKNACK stays the acknowledgment,** not a shared-memory reader's
   consumption (see Non-goals).
4. **Fragment sizes come from the transport,** not from configuration.
5. **No switch to turn this off.** zzdds has no users to keep the old
   behaviour for. UDP keeps it, and before-and-after measurements compare
   commits.
