# Shared-memory inbox transport

Status: built. Phase 4 of `shmem-zero-copy.md` (part A): RTPS over
shared-memory inboxes, with payloads still inline. Phase 5 adds payload
segments and references on top of it.

Revised before phase 5 (decision 4): shared memory is touched only with
32-bit atomics, so the participant key is 32 bits, handed out by a counter
rather than drawn at random, and the rings count in 32 bits.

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
  created mode 0700. On POSIX it is checked to be the user's own, not a
  symlink, and closed to other users (no group or other permission bits).
  - Linux: `/dev/shm/zzdds-<uid>`. It's tmpfs, and it's where shared objects
    live too, so a container that shares one shares the other.
  - macOS: `$TMPDIR/zzdds`. `$TMPDIR` is already per user. Without one,
    `/tmp/zzdds-<uid>`.
  - Windows: `%LOCALAPPDATA%\zzdds`. It is created with an access control
    list, not inherited, that admits only the user, SYSTEM and
    Administrators. It is checked to be a plain directory, not a link, owned
    by one of them, with no access control entry for anyone else.

  `transport.shmem.directory` overrides it, with an absolute path.

  The directory is checked once, then used by its path, so no other user may
  be able to replace it. On POSIX its path is resolved through any links
  before anything is checked, and only the resolved path is used. Each
  directory above it must belong to root or the user and be writable only by
  them, unless it is sticky as `/dev/shm` and `/tmp` are. On Windows each
  directory above it must not be a link, must have a trusted owner, and must
  give no one else the right to delete, rename or replace what it holds, or
  to change its access control.
- **Host token.** A random 64-bit value in `<dir>/host`. The first participant
  creates it atomically: it writes a temporary file and links it into place,
  and whoever loses that race reads the winner's token. Two processes see the
  same token exactly when they share the directory. That means the same host,
  the same user, and on Linux the same `/dev/shm`. A token from another host
  or user never matches, so a participant never tries to reach it. Containers
  that share the directory share the token too, and can reach each other:
  everything the transport uses, the doorbell included, lives in the
  directory, whatever their network namespaces. A token file that another
  user owns, or can change, is refused, in case it was written while the
  directory was open to them.
- **Participant key.** A nonzero 32-bit value per participant, as 8 hex
  digits. It names everything the participant owns: `<key>.lock`, its
  doorbell socket `<key>.sock`, and its inbox (and in phase 5 its segment).
  A key is unique only within its directory, which is enough for files there.
  macOS and Windows shared objects live outside it, in a namespace shared by
  the whole machine on macOS and the whole logon session on Windows. Two
  directories (two users' on macOS, or one moved by
  `transport.shmem.directory`) hand out the same keys, so names there carry
  the host token too, as `<token>`, 16 hex digits.
  It is also the value a producer writes when it claims a lane (below), so
  one 32-bit compare-and-swap both claims the lane and says who holds it.
  - **Why not the GUID prefix.** It is 12 bytes, which no 32-bit
    compare-and-swap can write. Claiming a lane and then writing the prefix
    would leave a moment when the lane is taken but its holder isn't named
    yet. A claimer that died then would leave a lane nobody could tie to a
    lock file, and one merely stalled could finish writing its name over the
    lane's next holder's if the lane were freed meanwhile.
  - **Handed out by a counter.** `<dir>/keys` holds one 32-bit word, the next
    key, and every participant maps it and takes its key with one atomic
    fetch-and-add (skipping 0). The file is created as the host token is,
    written under a temporary name and linked into place, and refused on the
    same terms. A random 32-bit key could repeat a recently
    dead participant's while another inbox still holds a lane under it, and
    the owner would then take the newcomer for the dead one. A counter
    repeats a key only after 2^32 participants of this user on this host.
    Even then, a key whose `<key>.lock` is in place is skipped (see
    Liveness), so no two live participants share one.

### Locator

The `shmem` locator kind, `0x011B0001`, with its layout redefined (nothing
uses it yet):

| Field | Holds |
|---|---|
| `address[0..8]` | host token |
| `address[8..12]` | participant key |
| `address[12..16]` | zero |
| `port` | inbox layout version (2) |

Layout version 2 is the revision's. A participant of an earlier release
announces version 1, and the two talk UDP.

The kind is in the range RTPS 2.5 reserves for vendors (0x00000003 to
0x01ffffff, §9.3.2.4), with zzdds's vendor ID, 0x011B, in its upper half. Every
vendor picks its own kinds from that range (Connext's shared memory is
0x01000000, Fast DDS's 0x10), so a `shmem` locator is zzdds's only when a zzdds
participant announced it: SPDP and SEDP read one from any other vendor as that
vendor's own (`LocatorWire.toLocatorFrom`). zzdds's TCP kinds, 0x011B0002 and
0x011B0003, are vendor-specific the same way, since no OMG specification
defines RTPS over TCP.

`shmem_zc` goes away. Phase 5's payload references travel in inline QoS, not
locators.

A participant with the transport enabled advertises its shared-memory locator
first among its default unicast locators, followed by its UDP (or TCP) ones.
Peers on other hosts can't reach it. `filterReachableLocators` must drop it
silently, like an unclaimed custom locator, rather than warn once per peer.

### The inbox

One per participant: a shared object it creates and owns, named from its key
(`<dir>/<key>.inbox` on Linux, macOS `/zz<token><key>i`, Windows
`Local\zzdds-<token>-<key>-inbox`). Its layout:

- **Header:** magic, layout version, lane count and lane size, then the
  `sleeping` flag (see Receiving) on a line of its own.
- **Lane table:** one 32-bit entry per lane, holding a `holder`: 0 when the
  lane is free, otherwise the producer's participant key.
- **Lanes:** each one a single-producer, single-consumer byte ring, with its
  own `head` (the consumer's) and `tail` (the producer's) on separate lines.
  They are 32-bit counts of the bytes ever taken and published, modulo 2^32,
  so `tail - head` (wrapping) is what the ring holds. A lane's size is a
  power of two, so a position in the ring is the count modulo that size,
  even across the counts' wrap.

Fields that different parties write are on separate 128-byte lines, the
larger of the common cache line sizes, so the layout is the same on every
target.

**Shared memory is touched only with atomics of 32 bits or less.** zzdds may
run on 32-bit targets that have shared memory: VxWorks, INTEGRITY, PikeOS,
QNX before SDP 8.0 and embedded Linux all still support 32-bit CPUs. Some of
those CPUs have no 64-bit compare-and-swap (32-bit PowerPC, MIPS32, RV32), and
Zig compiles no 64-bit atomic at all for a 32-bit target, even where the CPU
has one. An atomic that a target emulated with a lock in the process would be
no use anyway in memory other processes share: they don't take that lock.

Records in a lane are a `u32` length padded to 8 bytes, then the RTPS
message, padded to 8 bytes too. A record that wouldn't fit before the end of
the ring is preceded by a wrap marker. The largest message is
`Transport.max_flattened_send` (64 KiB), and a lane is at least four times
that.

The consumer checks each record against its lane's bounds before reading it.
A lane whose `tail` or record lengths make no sense is discarded, and its
producer hung up on, so a broken producer spoils only its own lane. That lane
stays held rather than freed: freed, it could go to another producer while
the broken one still writes into it.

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
  3. The producer connects to the owner's `<key>.sock` and sends a hello: its
     own participant key, 4 bytes (see Doorbell).
  4. A lane must be claimed: compare-and-swap the producer's key into a free
     `holder`, or find one it already holds.

  The hello comes before the claim, so the owner knows a connection's key
  before that key can hold a lane. When the connection closes, the owner
  frees whatever lane that key holds (see Liveness).

  The mapping, connection and lane are cached by participant key. Any failure
  means no, and selection picks the peer's UDP locator instead. A no is
  remembered by key too, so a peer's answer never changes while it lives (see
  Alongside other transports). Each sweep also probes the keys remembered
  with a no, and forgets those that are dead: their lock file is gone, or on
  POSIX its lock can be taken. Another participant's sweep may already have
  removed a dead peer's files, so this check can't rely on finding them. The
  check is made when discovery filters a peer's locators, so it does real
  work once per peer, not per send. A participant doesn't reach its own
  inbox: whatever it sends to itself goes the way it does today.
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
  lane in a loop. (The doorbell connection runs both ways, so the owner could
  later tell a producer when its full lane drains. With waiters keyed by
  locator, that would let the writer hold a reader on a full lane. It isn't
  needed now.)
- **After publishing,** a producer rings the doorbell if the consumer is
  asleep (below).

### Receiving

The inbox is a `Source` on the participant's progress backend. Its handle is
the doorbell's listening socket. Each producer's connection is a `Source` of
its own.

- **Connections.** The inbox source accepts new connections and reads each
  one's hello. A connection's source drains the ring bytes that arrive and
  kicks the inbox source (`resume_input`). On hang-up it does the same, then
  frees the producer's lane (see Liveness).
- **`service`** reads lanes round-robin, one record from each in turn. It
  hands each record to the handler where it lies, then advances that lane's
  `head`. One unit of its budget is a batch of up to 32 records (see below).
- **One handler.** A participant has one inbox, so the transport takes one
  `listen`, whatever its locator, and a second fails until `unlisten`.
- **Ingress backpressure.** The handler is the participant's `try_receive`.
  When ingress has no room, the inbox holds the record and pauses its source
  (`pause_input`), and `notify_room` resumes it, as the TCP transport does for
  a stream. Records then wait in shared memory rather than being read and
  dropped. A producer that keeps sending fills its lane, and its sends are
  lost there, which is the inbox-full rule.
- **Coalesced wake-ups.** A producer rings the doorbell only when the consumer
  has said it is about to sleep:
  - The consumer, finding every lane empty, sets `sleeping` and checks the
    lanes again. If one has a record, it clears `sleeping` and carries on.
  - A producer publishes `tail`, then loads `sleeping`. If it is 1, the
    producer rings: it writes one byte to its connection.
  - Only the consumer clears `sleeping`, when it wakes and starts reading.

  Both pairs of operations are sequentially consistent. So either the
  consumer's recheck sees the new record, or the producer sees `sleeping` and
  rings: a record is never stranded. Under load the consumer rarely sleeps,
  and producers rarely make a syscall. While a wake-up is in flight, several
  producers may ring. Each connection's source drains its bytes, and a byte
  left over only makes a spurious wake-up.

  Producers don't clear the flag themselves (by swapping it to 0) because a
  producer can die between clearing it and ringing. Every later producer
  would then see 0 and skip the doorbell, and one crash would stall every
  lane. With the flag left set, the next send from any producer rings.
- **A missed ring can't strand a record.** A producer that dies between
  publishing and ringing closes its connection as it dies, and the hang-up
  wakes the consumer. A ring whose write would block isn't needed: bytes are
  already waiting on that connection, so the consumer will wake anyway. Any
  other write error means the consumer is gone.
- **While records remain,** the source stays kicked: it calls `resume_input`
  on itself when its budget runs out. Otherwise a consumer that stopped early
  with no ring byte pending would not be serviced again. A kick wakes the
  backend, which costs a syscall, so a unit of budget is a batch of records
  rather than one: a busy consumer kicks itself once per batch.

### Doorbell

An **AF_UNIX stream connection per producer participant**, on every
platform. The owner listens on `<dir>/<key>.sock`. Each producer that
reaches the inbox connects once, says hello with its key, and keeps the
connection for as long as it holds its lane.

- **Why a socket.** It is the only kind of handle that `WSAPoll` waits on
  and that the external loop can watch on every platform. An eventfd can't
  be opened by another process, and an external loop on Windows (libuv's,
  for one) generally can't watch a named event.
- **Why AF_UNIX, not loopback UDP:**
  - The socket is a file in the per-user directory, so other users can't
    connect. Any local process can send to a UDP port.
  - It works wherever the directory is shared, across network namespaces
    too. A loopback UDP doorbell would reach the sender's own namespace and
    wake nobody.
  - A connection tells each side when the other dies, at once. That replaces
    probing for dead producers and dead consumers, and the timer that bounded
    a missed ring (see Liveness).
  - It runs both ways, which a later "lane has room" signal can use.
- **Windows** has AF_UNIX stream sockets since Windows 10 1803, and no
  datagram ones, so stream it is everywhere. Checked on Windows 11 with
  `WSAPoll`:
  - a pending connection makes the listener readable;
  - a ring byte makes the connection readable, and draining it clears that;
  - a peer that closes shows as a hang-up.
- **Connecting doesn't wait for the owner.** A connect completes against the
  listener's backlog, without the owner running. So `can_reach` can connect
  even to a participant served by the same thread.
  - On POSIX a nonblocking connect succeeds or fails at once. A full backlog
    fails, and `can_reach` says no.
  - On Windows it reports would-block, then completes within a moment.
    `can_reach` waits a few milliseconds at most for the socket to become
    writable. Eight connects to a listener with a backlog of 4 and no
    `accept` all completed by the first wait.
- **Cost.** One write per wake-up, only when the consumer is asleep: the same
  as a datagram. The owner waits on one socket per producer (at most `lanes`)
  plus the listener, and a producer on one per inbox it reaches.
- **Path length.** Socket paths are limited to 108 bytes (104 on macOS), so
  the directory to 93 bytes (89 on macOS), leaving room for `/<key>.sock`.
  The default directories fit. One that doesn't fails at start, and the
  participant runs without the transport. On Windows the directory must also
  be ASCII, the only AF_UNIX paths tested there, so a user name that isn't
  needs `transport.shmem.directory`.

### Shared objects per platform

| | Inbox (phase 5: segment extents) | Removed by |
|---|---|---|
| Linux | file in the per-user directory on `/dev/shm`, `mmap`ed | the reaper `unlink`s it |
| macOS | `shm_open` (names ≤ 31 bytes: `/zz<token><key>` is 27, leaving 4 for a suffix), mode 0600 | the reaper `shm_unlink`s it |
| Windows | named pagefile-backed mapping, `Local\` namespace | the kernel, when the last handle closes |

macOS POSIX shared memory can be sized only once. The inbox's size is fixed,
and phase 5's segment grows by adding extents, so that's enough.

A Windows mapping keeps its name only while a handle to it is open: a view
alone keeps the memory but not the name. So every participant that maps an
inbox, its owner above all, keeps the mapping's handle until it unmaps.

The doorbell socket `<key>.sock` is a file on every platform, and stays after
its owner dies, on Windows too. Its owner removes it on a clean close, and
the reaper after a crash.

### Liveness

The three rules of `shmem-zero-copy.md` (owners clean their own structures;
the OS decides who is dead; taking a dead participant's lock elects its one
reaper), made concrete:

- **Lock files.** Each participant holds `<dir>/<key>.lock` for its whole life.
  - **POSIX:** `flock(LOCK_EX)`, close-on-exec. The file is created and locked
    under a temporary name, then linked into place and the temporary name
    removed, so a sweep never finds an unlocked lock file belonging to a
    participant that is still starting. It is linked, not renamed, because a
    link fails when a lock file is already there, where a rename would
    replace it. A participant whose key's lock file is there takes the next
    key from the counter.
  - **Windows:** `CreateFile` with no sharing and `FILE_FLAG_DELETE_ON_CLOSE`,
    not inheritable. Another process's open fails with a sharing violation
    while the owner lives. When the owner's process exits, crash included, the
    kernel closes the handle and the file disappears. This is simpler than
    `LockFileEx`: no separate lock step, and no file is left behind. The
    file is created only if none is there, and a participant whose key's
    lock file is there takes the next key.
  - **Order:** the lock file is in place before its participant creates its
    doorbell socket or inbox, or announces its locator.
- **A producer that leaves or dies** closes its connection. For a process
  that dies, the kernel closes it. The owner's connection source sees the
  hang-up. It reads what the lane still holds, since a published record is
  whole, and then frees the lane. A clean leave and a crash take the same
  path, and nothing has to be probed. Only the owner frees lanes.
- **A lane with no connection** is one whose producer the owner never heard
  from: accepting its connection failed, and was closed before its hello was
  read. Each sweep probes the holders of such lanes, and a lane whose holder
  is dead is freed like a departed producer's, once drained.
- **A consumer that leaves or dies** closes the other end, in the same way.
  The producer's connection source sees the hang-up, and the producer unmaps
  and forgets that inbox. Sends to it had already stopped mattering:
  discovery removes the peer when its lease expires.
- **Sweeps** remove what a crashed participant leaves behind: its doorbell
  socket, and on POSIX its inbox. They run at start and on a slow timer
  (`attach_runtime`).
  - **POSIX:** a participant tries to lock every `*.lock` in the directory. A
    lock it takes is a dead participant's, and taking it makes this
    participant the only reaper. It removes the inbox, the socket and the lock
    file, then releases the lock.
  - **Windows:** the kernel has already removed the lock file and the inbox.
    A `<key>.sock` with no `<key>.lock` beside it is a dead participant's,
    and is deleted. Two sweepers deleting it at once is harmless.
  - **Temporary files.** The host token and, on POSIX, a lock file are
    written as `<random>.tmp` before they are linked or renamed into place.
    One whose writer died is removed: on POSIX when its lock can be taken,
    since its writer locks it; on Windows when it can be deleted, since its
    writer keeps it open. A writer whose file is swept before it is in place
    tries again.

Only sweeps probe lock files. Connections, lock files and mappings are
close-on-exec. A child forked without exec still holds its parent's, so the
parent's death shows only once the child exits too, as with `flock` alone.

### Configuration

```toml
[transport.shmem]
enabled = false          # opt-in at first
lanes = 32               # most same-host producer participants per inbox, 1 to 1024
lane_bytes = 262144      # per lane, 256 KiB to 64 MiB, a power of two
directory = ""           # "" = the platform default above
```

That's 8 MiB of inbox per participant by default.

- **Linux** allocates all of it when the inbox is created (`fallocate`). A
  sparse file on a `/dev/shm` that later filled up would crash a producer
  with SIGBUS on its next write into a new page. This way creating the inbox
  fails instead, and the participant runs without the transport.
- **Windows** commits the whole mapping against the pagefile.
- **macOS** commits pages as they are touched, from virtual memory rather
  than a file system that can fill.

### Participant integration

- With `transport.shmem.enabled`, the participant creates a `ShmemTransport`
  it owns, as it does a TCP transport. A participant that can't create its
  inbox (an unsupported platform, a refused directory, a full `/dev/shm`)
  logs a warning and runs as it would with the option off. The participant
  wraps it with its data transport (UDP, or TCP when enabled) in a
  **composite** (`transport/composite.zig`). Every vtable field is accounted
  for, so that nothing the network transport does today is lost behind it:

  | Field | Composite |
  |---|---|
  | `capabilities` | the network transport's |
  | `attach_backend`, `attach_runtime`, `close` | neither side: each is attached and closed by its owner. The network side is often the factory's shared UDP transport, which a second `attach_backend` must not reach. |
  | `can_reach`, `send`, `send_gather` | by locator kind |
  | `send_on_channel`, `open_channel`, `close_channel` | the network transport (shared memory has no channels) |
  | `connection_generation` | by locator kind: TCP's for TCP locators, so a reconnect still replays to its readers; 0 for `shmem` |
  | `notify_writable`, `cancel_writable` | the network transport, the only side that returns `would_block` |
  | `listen`, `unlisten` | by locator kind |
  | `join_multicast`, `leave_multicast` | the network transport |
  | `unicast_locators` | shared memory's locator, then the network transport's (each fills its own list, since the callee clears `out`) |
  | `set_locator_change_handler` | the network transport. The handler is only a signal, and the caller re-reads `unicast_locators`. The shared-memory locator never changes. |

  The composite has an optional entry exactly when the network transport
  does, so a caller that checks for one (`canNotifyWritable`, channels) sees
  what the network side can do.
- The factory attaches the shared-memory transport to the participant's
  runtime, as it does the TCP transport: `attach_backend` lets the inbox be
  a source, and `attach_runtime` arms the sweep timer. Without a backend,
  the participant runs without it.
- **`start`** listens on the inbox first, before anything is announced. Its
  locator is announced only once it is read, so a peer never sends into an
  inbox nobody reads.
- Two places in `participant.zig` took the data transport's path only when
  TCP is enabled, and take it with shared memory too:
  - **`appendDataLocators`** advertises the shared-memory locator first. With
    TCP it then adds TCP's own locators. With UDP it adds the data locators
    derived from the metatraffic ones. Without this the shared-memory locator
    would never be announced.
  - **`data_reachable`** is given to discovery when TCP is enabled or the
    inbox is read, so discovery filters a peer's locators through the
    composite's `can_reach`. Without it, discovery filters through UDP and
    discards every `shmem` locator.
- **Discovery must filter.** A send to a `shmem` locator whose peer
  `can_reach` never reached is lost, and selection keeps choosing it. SPDP
  and SEDP filter through `data_reachable`. In-process discovery
  (`DirectDiscovery`) now does too: what a participant is told of another's
  locators passes through the told participant's check. A participant
  without one (UDP alone) is told none of the `shmem` locators, as SEDP's
  filter through UDP drops them. Otherwise it would prefer a peer's inbox to
  its network locators and lose what it sends.
- Metatraffic stays on the discovery transport (UDP).
- RTPS message protection (security) works unchanged, since a message is a
  message. Payload protection only matters once payloads go by reference, in
  phase 5.

## Alongside other transports

How a participant with shared memory enabled behaves next to UDP, TCP and
other DDS implementations.

- **Which path a peer gets.** A participant chooses a path for each peer it
  sends to, from the locators that peer announces. Shared memory is used
  whenever `can_reach` says yes. The network transport carries everything
  else:
  - a peer on another host, under another user, or in a container that
    doesn't share the per-user directory: its host token differs;
  - a peer whose inbox has another layout version (another zzdds release):
    the locator's `port` says so;
  - a peer whose inbox has no free lane;
  - a peer with the transport disabled: it announces no `shmem` locator.

  Each direction is chosen by its sender. A may reach B's inbox while B,
  finding A's lanes full, sends to A over UDP. Both directions still work.
- **One path per peer, for the peer's life.** `can_reach` remembers its
  answer for a peer, yes or no (see Sending). Reader and writer proxies take
  the peer's locators again on every lease refresh, and a fresh answer could
  move the peer between shared memory and the network. Messages sent just
  before and after such a move could then arrive out of order. With the answer
  fixed, a peer never switches paths while it lives. The cost: a peer refused
  for lack of lanes stays on the network even after a lane frees, until it
  leaves and is discovered again.
- **Discovery is unchanged.** SPDP, SEDP and all other metatraffic stay on
  UDP. A participant finds same-host peers exactly as now, and learns from
  their locators that it can use shared memory. User data and its HEARTBEATs,
  ACKNACKs and GAPs go over the lanes.
- **TCP.** With TCP enabled, the composite wraps TCP instead of UDP. Shared
  memory comes first either way. Remote peers use TCP as now, reconnects and
  replay included (see the composite's table).
- **Fan-out.** A writer sends to each matched reader separately, over the
  path chosen for that reader's participant. zzdds announces no multicast
  locators for user data, so over UDP this is already one datagram per
  reader. Over shared memory it becomes one copy into a lane per reader,
  with no syscall. Phase 5 shrinks each of those copies to a reference.
- **Other implementations.** Their shared-memory transports are their own
  (see Non-goals). On one host, zzdds and another vendor talk UDP as now.
  zzdds never takes another vendor's locator for its own, since the host
  token wouldn't match. Its `shmem` locator's kind is zzdds's
  own, which another vendor reads as one it doesn't know (see Locator).
- **Security.** The per-user directory is the trust boundary. Other users
  can't open an inbox, connect to a doorbell or touch the lock files. The same
  user's processes are trusted, as they are with the rest of the user's
  files. RTPS message protection applies over a lane as over UDP, and access control
  decides matching as before.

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
  - The lane ring: wrap-around, full, and exactly full, and its 32-bit
    counts wrapping.
  - Lane claiming and freeing.
  - Keys from the counter, past a key whose lock file is in place and past
    0 when it wraps.
  - The sleeping-flag handshake, raced from threads with the runtime's
    deterministic test seams.
  - A producer that publishes, then closes its connection without ringing
    (standing in for a crash): the hang-up wakes the consumer, which delivers
    what was published and frees the lane.
- **Platform tests** on Linux, macOS and Windows CI:
  - creating, opening and removing the shared objects;
  - the lock-file life cycle, including the create-then-rename on POSIX;
  - the doorbell socket:
    - a nonblocking connect with the owner not running, from the owner's own
      thread;
    - a full backlog;
    - hang-up seen on both sides;
    - the path-length check;
  - sweeps removing a dead participant's socket (and on POSIX its inbox);
  - the host token race, and the key counter's creation race and processes
    racing for keys;
  - two directories handing out the same keys, whose participants' objects
    don't collide on macOS and Windows;
  - the directory checks.
- **Multi-process tests** (`integration-tests`): a writer and reader process
  over the inbox, reliable and best-effort.
  - A large sample fragmented over the lane.
  - A full lane counted as a drop and repaired, with no retry loop.
  - A producer killed mid-stream (its lane freed), and a consumer killed (its
    inbox swept by the next run).
  - More producers than lanes falling back to UDP, and staying there when a
    lane frees.
  - On Linux, two processes in different network namespaces (`unshare
    --net`) sharing the directory, still reaching each other.
- **Interop:** the dds-rtps suite with the transport enabled. Other vendors on
  the same host must ignore the `shmem` locator and keep talking UDP.

## Pull requests

1. **Platform layer:**
   - the per-user directory and host token;
   - shared-object create, open, map and remove;
   - lock files and probing;
   - AF_UNIX stream listen and nonblocking connect.

   Tested on all three CI platforms.
2. **The inbox:**
   - the layout, lane rings, claiming and freeing;
   - the sleeping-flag handshake;
   - allocating the inbox in full on Linux.

   Pure shared-memory code, with unit tests.
3. **`ShmemTransport`:**
   - the locator layout and silent filtering;
   - `can_reach` with its remembered answers, and `send_gather`;
   - the doorbell connections, and the inbox `Source` with ingress
     backpressure;
   - hang-ups, and sweeps on their timer.
4. **Participant integration:**
   - the composite transport and `transport.shmem` configuration;
   - advertising the shared-memory locator and giving discovery
     `data_reachable` whether the network side is UDP or TCP;
   - multi-process tests;
   - a CI leg running the integration and interop suites with the transport
     enabled.
5. **The revision** (decision 4), after 1 to 4 landed:
   - the key counter in `<dir>/keys`, mapped by every participant;
   - 32-bit keys in names, the locator, the hello and the lane table, with
     lock files linked into place;
   - the host token in macOS and Windows object names;
   - 32-bit ring counts, power-of-two lanes, layout version 2, and no more
     64-bit-only gate.

## Decisions

1. **Lanes** (one SPSC ring per producer participant) instead of a single
   MPSC ring, for the reasons above. Confirmed in review of #226.
2. **An AF_UNIX connection per producer as the doorbell**, on every platform.
   It replaces the loopback UDP doorbell first proposed in #226:
   - UDP let any local user ring;
   - it failed across network namespaces;
   - it said nothing about liveness, which then needed probing and a timer.
3. **Opt-in** (`enabled = false`). Confirmed in review of #226, then made
   indefinite (2026-12-04): a full payload segment fails large writes, every
   participant commits an inbox, so a small `/dev/shm` holds few of them,
   same-host traffic no longer shows in packet captures, and a crashed
   participant leaves shared objects until a sweep. Making it the default
   waits for real-world use and performance measurements.
4. **Atomics of 32 bits or less** in shared memory, so that 32-bit targets
   with shared memory are supported. Following from it:
   - the participant key is 32 bits, so one compare-and-swap still claims a
     lane and names its holder. It isn't the GUID prefix, which takes 12
     bytes (see Participant key);
   - keys come from a counter in `<dir>/keys`, since 32 random bits could
     repeat a key that an inbox still holds a lane under;
   - a counter's key is unique only in its directory, so macOS and Windows
     object names, which aren't per directory, carry the host token too;
   - the ring counts are 32 bits, over lanes whose size is a power of two;
   - the inbox's layout version becomes 2, and the transport's 64-bit-only
     gate goes.
