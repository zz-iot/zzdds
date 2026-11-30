# Shared-memory inbox transport

Status: proposed. Phase 4 of `shmem-zero-copy.md` (part A): RTPS over
shared-memory inboxes, with payloads still inline. Phase 5 adds payload
segments and references on top of it.

## Goal

Two participants on one host exchange user-data RTPS messages through shared
memory instead of UDP loopback:

- no syscall in the data path, unless the receiving participant is asleep;
- the kernel's send and receive copies (copies 2 and 3 in
  `shmem-zero-copy.md`) become one copy into shared memory;
- everything else stays as it is: discovery, reliability, QoS, fragmentation,
  security and remote peers.

Phase 4 also builds what phase 5 needs: per-user shared objects, liveness
locks and sweeps, and the claim-a-table-entry pattern that phase 5's reader
table reuses.

### Non-goals

- **Payloads by reference.** That is phase 5. Large samples still travel as
  DATA_FRAGs of `rtps.fragment_size`.
- **Shared-memory discovery.** SPDP and SEDP stay on UDP, metatraffic
  included.
- **Eliding HEARTBEAT and ACKNACK.** That's the roadmap item "Reliability
  traffic on reliable transports". It has to survive the drops of a full lane
  anyway.
- **Interoperating with other vendors' shared-memory transports.** Their
  formats are their own. They talk to zzdds over UDP, as today.

## The seams it plugs into

What the code gives a transport today, and what that decides:

- **`Transport` vtable** (`transport/interface.zig`): `can_reach`,
  `send_gather`, `listen`, `unicast_locators`, `attach_backend` and
  `attach_runtime`. A transport with I/O must start no thread. Its handles are
  `Source`s on the participant's progress backend.
- **The progress backend waits with `poll`, and on Windows with `WSAPoll`,
  which waits only on sockets.** Its own wake is an eventfd on Linux, a pipe
  elsewhere, and on Windows a loopback UDP socket connected to itself, for
  exactly that reason. The external-loop adapter (`zzdds_ExternalLoop`) also
  hands the application socket handles to watch. So whatever wakes an inbox
  has to be a socket, on every platform (see Doorbell).
- **Ingress copies.** `ingressOnReceive` duplicates every received message
  onto the heap before a turn parses it. The inbox can therefore hand
  `on_receive` the message where it lies in shared memory, and free its
  space once the call returns.
- **Locator selection** (`locator_selector.zig`) keeps the best tier among a
  peer's reachable locators. Shared memory is already tier `loopback`, ranked
  first. Once `can_reach` accepts a peer's shared-memory locator, its writers
  and readers use it, and nothing else, with no change to the RTPS layer.
  `can_reach` must therefore say yes only when sends will work (see Sending).
- **A participant has one user-data transport** (`DomainParticipantImpl.transport`).
  TCP replaces UDP there. Shared memory can't replace it, since remote peers
  still need UDP or TCP, so the participant gets a composite (see Participant
  integration).
- **A dropped message already has a meaning.** A UDP datagram that the
  reader's full socket buffer drops is lost without the writer knowing, and a
  reliable writer repairs it. A full lane is the same case and is treated the
  same way. It is not `would_block`, which means the writer's own send buffer
  is full (see Sending).

## Design

### Naming: the per-user directory, host token and participant key

- **Directory.** Each user has one directory for lock files and the host token,
  created mode 0700 and checked to be owned by the user and not a symlink.
  - Linux: `/dev/shm/zzdds-<uid>`. It's tmpfs, and it's where shared objects
    live too, so a container that shares one shares the other.
  - macOS: `$TMPDIR/zzdds`. `$TMPDIR` is already per user.
  - Windows: `%LOCALAPPDATA%\zzdds`.

  `transport.shmem.directory` overrides it.
- **Host token.** A random 64-bit value in `<dir>/host`. The first participant
  creates it atomically: it writes a temporary file and links it into place,
  and whoever loses that race reads the winner's token. Two processes see the
  same token exactly when they share the directory. That means the same host,
  the same user, and on Linux the same `/dev/shm`. A token from another host
  or user never matches, so a participant never tries to reach it. Containers
  that share the directory share the token too, so the inbox also records its
  network namespace (see Sending).
- **Participant key.** A random nonzero 64-bit value per participant. It names
  everything the participant owns: `<key>.lock`, and its inbox (and in phase 5
  its segment). It is also the value a producer writes when it claims a lane
  (below), so one compare-and-swap both claims the lane and says who holds it.

### Locator

The `shmem` locator kind, with its layout redefined (nothing uses it yet):

| Field | Holds |
|---|---|
| `address[0..8]` | host token |
| `address[8..16]` | participant key |
| `port` | inbox layout version |

`shmem_zc` goes away. Phase 5's payload references travel in inline QoS, not
locators.

A participant with the transport enabled advertises its shared-memory locator
first among its default unicast locators, followed by its UDP (or TCP) ones.
Peers on other hosts can't reach it. `filterReachableLocators` must drop it
silently, like an unclaimed custom locator, rather than warn once per peer.

### The inbox

One per participant: a shared object it creates and owns, named from its key
(`/dev/shm/zzdds-<uid>/<key>.inbox`, macOS `/zz<key>i`, Windows
`Local\zzdds-<key>-inbox`). Its layout:

- **Header:** magic, layout version, lane count, lane size, the doorbell port,
  the owner's network-namespace id (see Sending), and the `sleeping` flag (see
  Receiving).
- **Lane table:** one entry per lane. Each entry holds a `holder` (0 when the
  lane is free, otherwise the producer's participant key) and a `departing` flag.
- **Lanes:** each one a single-producer, single-consumer byte ring, with its
  own `head` (the consumer's) and `tail` (the producer's) on separate cache
  lines.

Records in a lane are a `u32` length, then the RTPS message, padded to 8
bytes. A record that wouldn't fit before the end of the ring is preceded by a
wrap marker. The largest message is `Transport.max_flattened_send` (64 KiB),
and a lane holds at least four of them.

**Why one lane per producer.** `shmem-zero-copy.md` sketched one shared ring
that producers reserve slots in atomically. That has a failure mode the lanes
don't: a producer that dies between reserving a slot and publishing it blocks
everything behind that slot, and nobody can tell whose slot it was. With a
lane per producer participant:

- a dead or stalled producer stops only its own lane;
- a flooding producer fills only its own lane, so producers get fair shares
  without the consumer doing anything;
- the rings need no compare-and-swap, only a release store of `tail` and an
  acquire load of `head`;
- claiming a lane is the same compare-and-swap of a participant key into a
  table entry that phase 5's reader table uses.

It is still one inbox per participant, multi-producer and single-consumer, as
the decisions there record.

The cost is fan-in: a participant takes at most `lanes` same-host producer
participants. Past that, `can_reach` says no and those peers use UDP.

### Sending

- **`can_reach`** of a `shmem` locator:
  1. The host token must match.
  2. The inbox must open and map, with the right magic and version.
  3. The inbox's network-namespace id must equal the producer's. On Linux it
     is the device and inode of `/proc/self/ns/net`. Two containers can share
     `/dev/shm` without sharing a network namespace, and then the doorbell,
     sent to `127.0.0.1`, would reach the producer's own loopback and wake
     nobody. Elsewhere the id is 0: macOS has no network namespaces, and a
     Windows container's kernel objects are apart from the host's, so the
     open in step 2 already fails.
  4. A lane must be claimed: compare-and-swap the producer's key into a free
     `holder`, or find one it already holds.

  The mapping and lane are cached by participant key. Any failure means no,
  and selection picks the peer's UDP locator instead. The check is made when
  discovery filters a peer's locators, so it happens once per peer, not per
  send.
- **`send_gather`** copies the gather list into the lane as one record and
  publishes it by storing `tail`. Threads in one process that send to the
  same inbox serialize on an in-process mutex per lane. That lock is never in
  shared memory, so a crash can't leave it held.
- **A full lane** drops the message: `send_gather` returns `completed` and
  counts the drop. The lane is the reader's receive buffer, so this is a UDP
  datagram dropped by a full socket buffer at the reader, not a full send
  buffer at the writer. BEST_EFFORT loses it, and RELIABLE repairs it with a
  HEARTBEAT, ACKNACK and resend, still over the lane. A writer never waits on
  a reader.

  It is deliberately not `would_block`. `notify_writable` names no locator,
  so a composite with UDP or TCP couldn't route it to the shared-memory side.
  The writer would hold the reader, the network transport would find no
  socket blocked and fire at once, and the writer would retry the same full
  lane in a loop. (A reverse doorbell, with waiters keyed by locator, could
  later let the writer hold a reader on a full lane. It isn't needed now.)
- **After publishing,** a producer rings the doorbell if the consumer is
  asleep (below).

### Receiving

The inbox is one `Source` on the participant's progress backend. Its handle is
the doorbell socket.

- **`service`** reads lanes round-robin, one record per call. It hands each
  record to the handler where it lies, then advances that lane's `head`.
- **Ingress backpressure.** The handler is the participant's `try_receive`.
  When ingress has no room, the inbox holds the record and pauses its source
  (`pause_input`), and `notify_room` resumes it, as the TCP transport does for
  a stream. Records then wait in shared memory rather than being read and
  dropped. A producer that keeps sending fills its lane, and its sends are
  lost there, which is the inbox-full rule.
- **Coalesced wake-ups.** A producer rings the doorbell only when the consumer
  has said it is about to sleep:
  - The consumer, finding every lane empty, drains the doorbell. It then sets
    `sleeping` and checks the lanes again. If one has a record, it clears
    `sleeping` and carries on.
  - A producer publishes `tail`, then loads `sleeping`. If it is 1, the
    producer rings.
  - Only the consumer clears `sleeping`, when it wakes and starts reading.

  Both pairs of operations are sequentially consistent. So either the
  consumer's recheck sees the new record, or the producer sees `sleeping` and
  rings: a record is never stranded. Under load the consumer rarely sleeps,
  and producers rarely make a syscall. While a wake-up is in flight, several
  producers may ring; the drain absorbs the extra datagrams.

  Producers don't clear the flag themselves (by swapping it to 0) because a
  producer can die, or its `sendto` can fail, between clearing it and ringing.
  Every later producer would then see 0 and skip the doorbell, and one crash
  would stall every lane. With the flag left set, the next send from any
  producer rings.
- **A missed ring is bounded.** If the record whose ring was missed is the last
  one sent, nobody rings again. So on each liveness-timer tick the owner checks
  the lanes, and kicks the source if any holds a record. A crashed producer's
  last records, or a ring lost to a failed `sendto`, wait at most one tick.
- **While records remain,** the source stays kicked: it calls `resume_input`
  on itself when its budget runs out. Otherwise a consumer that stopped early
  with no doorbell datagram pending would not be serviced again.

### Doorbell

A **loopback UDP socket** on every platform. The consumer binds
`127.0.0.1:0` and writes the port into the inbox header. Producers send a
1-byte datagram to it from one unconnected socket per process.

- It is the only wake primitive that `WSAPoll` waits on and that the external
  loop can watch. An eventfd can't be opened by another process by name, and a
  Windows named event isn't a socket.
- It is the same mechanism as the Windows wake already in `PollBackend`,
  proven there on CI.
- It costs one `sendto` per wake-up, and only when the consumer is asleep.
- Any local process can send to the port. That causes a spurious wake-up and
  nothing else: the consumer only ever trusts the lanes. That is no more
  exposure than today's UDP data ports.

An AF_UNIX datagram socket in the per-user directory would keep other users
out on Linux and macOS. It fits behind the same small interface if wanted
later. Windows has no AF_UNIX datagram sockets, so it can't be the only
mechanism.

### Shared objects per platform

| | Inbox (phase 5: segment extents) | Removed by |
|---|---|---|
| Linux | file in the per-user directory on `/dev/shm`, `mmap`ed | the reaper `unlink`s it |
| macOS | `shm_open` (names ≤ 31 bytes: `/zz<16 hex><suffix>`), mode 0600 | the reaper `shm_unlink`s it |
| Windows | named pagefile-backed mapping, `Local\` namespace | the kernel, when the last handle closes |

macOS POSIX shared memory can be sized only once. The inbox's size is fixed,
and phase 5's segment grows by adding extents, so that's enough.

### Liveness

The three rules of `shmem-zero-copy.md` (owners clean their own structures;
the OS decides who is dead; taking a dead participant's lock elects its one
reaper), made concrete:

- **Lock files.** Each participant holds `<dir>/<key>.lock` for its whole life.
  - **POSIX:** `flock(LOCK_EX)`, close-on-exec. The file is created and locked
    under a temporary name, then renamed into place, so a sweep never finds an
    unlocked lock file belonging to a participant that is still starting.
  - **Windows:** `CreateFile` with no sharing and `FILE_FLAG_DELETE_ON_CLOSE`,
    not inheritable. Another process's open fails with a sharing violation
    while the owner lives. When the owner's process exits, crash included, the
    kernel closes the handle and the file disappears. This is simpler than
    `LockFileEx`: no separate lock step, and no file is left behind.
- **Probing.** A participant is dead if its lock file is gone, or (POSIX) its
  lock can be taken. A lock file is in place before a participant creates its
  inbox or announces its locator, so a participant that anyone has met has
  one. A missing file therefore means a sweep or the kernel already removed it.
  Any other failure, such as a permission error, counts as alive, possibly
  stalled.
- **A dead producer.** The inbox owner, on a timer (`attach_runtime`), probes
  the holder of each claimed lane. It frees a dead one's lane, discarding what
  it holds.
- **A producer leaving cleanly** sets `departing` on its lanes. The owner
  frees a departing lane once it is empty. Only the owner frees lanes.
- **A dead consumer.** On the same timer, a producer probes the owner of each
  inbox it has mapped, and unmaps and forgets a dead one. Sends to it had
  already stopped mattering: discovery removes the peer when its lease
  expires.
- **Sweeps.** At start, and on the timer, a participant tries to lock every
  `*.lock` in the directory. A lock it takes is a dead participant's. It
  removes that participant's inbox (POSIX) and lock file, then releases the
  lock. On Windows the kernel has already done this, and a sweep has nothing
  to do.

### Configuration

```toml
[transport.shmem]
enabled = false          # opt-in at first
lanes = 32               # most same-host producer participants per inbox
lane_bytes = 262144      # per lane; at least 4 × 64 KiB
directory = ""           # "" = the platform default above
```

That's 8 MiB of inbox per participant by default. Linux and macOS commit pages
as they are touched. Windows commits the whole mapping against the pagefile.

### Participant integration

- With `transport.shmem.enabled`, the participant creates a `ShmemTransport`
  it owns, as it does a TCP transport. It wraps it with its data transport
  (UDP, or TCP when enabled) in a **composite**. Every vtable field is
  accounted for, so that nothing the network transport does today is lost
  behind it:

  | Field | Composite |
  |---|---|
  | `capabilities` | the network transport's |
  | `attach_backend`, `attach_runtime`, `close` | both, shared memory first |
  | `can_reach`, `send`, `send_gather` | by locator kind |
  | `send_on_channel` | the network transport (shared memory has no channels) |
  | `connection_generation` | by locator kind: TCP's for TCP locators, so a reconnect still replays to its readers; 0 for `shmem` |
  | `notify_writable`, `cancel_writable` | the network transport, the only side that returns `would_block` |
  | `listen`, `unlisten` | both |
  | `join_multicast`, `leave_multicast` | the network transport |
  | `unicast_locators` | shared memory's locator, then the network transport's (each fills its own list, since the callee clears `out`) |
  | `set_locator_change_handler` | the network transport. The handler is only a signal, and the caller re-reads `unicast_locators`. The shared-memory locator never changes. |
- Two places in `participant.zig` take the data transport's path only when
  TCP is enabled, and must take it with shared memory too:
  - **`appendDataLocators`** advertises the shared-memory locator first. With
    TCP it then adds TCP's own locators, as now. With UDP it adds the data
    locators derived from the metatraffic ones, as now. Without this the
    composite's shared-memory locator would never be announced.
  - **`data_reachable`** is given to discovery when TCP or shared memory is
    enabled, so discovery filters a peer's locators through the composite's
    `can_reach`. Without it, discovery filters through UDP and discards every
    `shmem` locator.
- `attach_backend` registers the inbox source; `attach_runtime` arms the
  liveness timer.
- Metatraffic stays on the discovery transport (UDP).
- RTPS message protection (security) works unchanged, since a message is a
  message. Payload protection only matters once payloads go by reference, in
  phase 5.

## What changes for a sample

For a large sample between two processes on one host, phase 4 changes the
copy table of `shmem-zero-copy.md` like this:

| # | Before | After phase 4 |
|---|---|---|
| 2-3 | kernel send and receive, two syscalls per datagram | one copy into the lane, no syscall unless the reader sleeps |
| 4 | datagram into ingress | record into ingress, unchanged |

DATA_FRAG still splits large samples. Phase 5 removes the inline payload, and
with it copies 4 to 6.

## Testing

- **Unit tests,** single-process. Two mappings of one object behave as two
  processes would.
  - The lane ring: wrap-around, full, and exactly full.
  - Lane claiming, departing and freeing.
  - The sleeping-flag handshake, raced from threads with the runtime's
    deterministic test seams.
  - A producer that publishes but never rings (standing in for a crash or a
    failed `sendto`): another producer's send still wakes the consumer, and
    with no other sender the timer tick does.
- **Platform tests** on Linux, macOS and Windows CI:
  - creating, opening and removing the shared objects;
  - the lock-file life cycle, including the create-then-rename on POSIX, and
    probing a participant whose lock file a sweep has removed;
  - `can_reach` refusing an inbox from another network namespace (Linux, a
    peer under `unshare --net`);
  - the host token race;
  - the directory checks.
- **Multi-process tests** (`integration-tests`): a writer and reader process
  over the inbox, reliable and best-effort.
  - A large sample fragmented over the lane.
  - A full lane counted as a drop and repaired, with no retry loop.
  - A producer killed mid-stream (its lane freed), and a consumer killed (its
    inbox swept by the next run).
  - More producers than lanes falling back to UDP.
- **Interop:** the dds-rtps suite with the transport enabled. Other vendors on
  the same host must ignore the `shmem` locator and keep talking UDP.

## Pull requests

1. **Platform layer:**
   - the per-user directory and host token;
   - shared-object create, open, map and remove;
   - lock files and probing.

   Tested on all three CI platforms.
2. **The inbox:**
   - the layout, lane rings, claiming, `departing` and freeing;
   - the sleeping-flag handshake.

   Pure shared-memory code, with unit tests.
3. **`ShmemTransport`:**
   - the locator layout and silent filtering;
   - `can_reach`, `send_gather`, the doorbell, and the inbox `Source` with
     ingress backpressure;
   - the liveness timer and sweeps.
4. **Participant integration:**
   - the composite transport and `transport.shmem` configuration;
   - advertising the shared-memory locator and giving discovery
     `data_reachable` whether the network side is UDP or TCP;
   - multi-process tests;
   - a CI leg running the integration and interop suites with the transport
     enabled.

## Decisions to confirm

1. **Lanes** (one SPSC ring per producer participant) instead of a single
   MPSC ring, for the reasons above.
2. **A loopback UDP doorbell** on every platform, with AF_UNIX possible later
   on POSIX.
3. **Opt-in** (`enabled = false`) until it has run in CI and the interop suite
   for a while.

## Open questions

- **The `shmem` kind's value.** `0x01000000` was chosen without checking RTPS's
  rules for vendor-specific locator kinds, or which values other vendors use
  and whether their parsers ignore kinds they don't know. The host token means
  zzdds itself never mistakes another vendor's locator for its own. The risk is
  the reverse, and the interop suite on one host is where it would show.
- **A related finding to verify:** `LocatorKind.tcp_v4` is `0x10`. As far as
  I know that is also Fast DDS's shared-memory locator kind. With TCP enabled,
  zzdds may take a same-host Fast DDS participant's shared-memory locator for
  a TCP one.
