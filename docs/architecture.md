# Zenzen DDS Architecture

## Key Design Decisions

**RTPS framing is NOT a plugin.** It is Zenzen DDS core. Transport carries RTPS messages
(opaque byte buffers to/from locators). If a future zero-copy SHMEM path needs to bypass
RTPS framing entirely, that will be a separate "fast channel" plugin added later.

**Discovery sits above transport.** The default SPDP/SEDP implementation uses the transport
plugin directly. Alternative discovery implementations (static config, broker) may open their
own connections or read files.

**Allocator strategy.** Always accept `std.mem.Allocator` explicitly at call sites. No global
allocator. Users can bring an arena allocator for sample-heavy paths.

**DomainParticipantFactory is not a singleton.** It is an explicitly-constructed struct holding
transport(s), discovery plugin, security plugins, and config.

**History cache stores bytes, not structs.** Both writer and reader caches hold serialized CDR
payloads. See `docs/design/history-cache.md`.

**Send path uses iovec assembly.** `CacheChange.data` is read-only (`[]const u8`); headers
are built on the stack. The iovec list is flattened to a stack buffer at the transport
boundary (`Transport.send`). See `docs/design/rtps-message-builder.md`.

**Configuration: no env vars, no merge precedence.** `resolveParticipantConfig()`
(`src/config/resolve.zig`) returns just the IDL `@default`s; `resolveParticipantConfigFrom(alloc,
path)` applies a named TOML file over them. Whichever you call, `create_participant_ex`/
`set_default_participant_config` always use exactly the struct you hand them — there is no
further merging, and no environment-variable layer at all (env vars are one value per process;
`DomainParticipantConfig` is per-participant/per-factory, and this codebase explicitly supports
many of each per process, so a flat env var can't express "which one"). Want an env-driven
tweak? Read it yourself and mutate the resolved struct — same as any other override. See
`docs/decisions.md` §Configuration for the full rationale.

Process-wide config (`resolveProcessConfig`/`resolveProcessConfigFrom`, `src/config/process.zig`)
is a deliberate, singular exception: creating a factory lazily resolves+installs it at
most once per process (trying `./zzdds.toml`) unless the app already called
`zzdds_process_configure()` itself, then seeds each new factory's default participant config
from it.

**Conditional compilation (build-time feature flags).** Dead-code elimination for constrained targets:

| Flag | Default | Effect when false |
|---|---|---|
| `-Dipv4` | true | Exclude IPv4 UDP transport |
| `-Dipv6` | true | Exclude IPv6 UDP transport |
| `-Dinterface-monitor` | true | Enumerate NICs once at startup |
| `-Dwire-trace` | false | `Tracer` is zero-size; all trace calls are dead-code eliminated. When true, each participant's `[trace]` config chooses what is traced and where (see Wire Trace) |
| `-Dxtypes` | true | The group flag over DDS-XTypes. When false: leave `DataRepresentationQosPolicy` and `TypeConsistencyEnforcementQosPolicy` out of the QoS structs (endpoints use XCDR1), register no type metadata, send and read neither `PID_TYPE_INFORMATION` nor `PID_TYPE_CONSISTENCY`, run no TypeLookup service, and match endpoints on type names. Implies `-Dtype-lookup=false`. |
| `-Dtype-lookup` | `-Dxtypes` | When false: leave out the TypeLookup server and client (XTypes 1.3 §7.6.3.3); endpoints whose type identifiers differ match on their type names. When true, each participant's `[xtypes]` config can still turn the service off. True with `-Dxtypes=false` is a build error. |
| `-Dbuiltin-types` | true | When false: leave out the built-in types (XTypes 1.3 §7.6.5): `DDS::String`, `DDS::KeyedString`, `DDS::Bytes` and `DDS::KeyedBytes` are not registered, and libzzdds ships no `builtin_types.h`. |
| `-Dcontent-subscription-profile` | true | When false: disable the ContentFilteredTopic/QueryCondition SQL parser and evaluator (DDS v1.4 Annex A). MultiTopic is not implemented. |

Usage in source: `const opts = @import("build_options"); if (opts.wire_trace) { ... }`

---

## Plugin Interfaces

### Transport (`src/transport/interface.zig`)

Lowest layer. Sends/receives raw byte buffers to/from locators. Zero knowledge of RTPS framing.

```zig
can_reach(locator) bool
send(locator, data) !void
listen(port, handler) !void   // logical registration; transport manages actual socket set
unlisten(port) void
unicast_locators(out) !void
set_locator_change_handler(cb) void
close() void
```

Multiple transport instances can be active; RTPS picks the transport per locator via `can_reach`.

### InterfaceMonitor (`src/transport/monitor/`)

Detects NIC changes; notifies `UdpTransport` to update its socket set. Vtable-based so
implementations can be swapped and compiled out with build flags.

```zig
pub const InterfaceMonitor = struct {
    ctx: *anyopaque,
    vtable: *const Vtable,
    pub const Vtable = struct {
        start: *const fn (ctx: *anyopaque, cb: ChangeCallback) anyerror!void,
        stop:  *const fn (ctx: *anyopaque) void,
    };
};
pub const ChangeCallback = struct {
    ctx: *anyopaque,
    on_change: *const fn (ctx: *anyopaque) void,
};
```

Implementations (gated by build options):
- `monitor/polling.zig` — enumerate + diff every N ms (default, all platforms)
- `monitor/netlink.zig` — Linux NETLINK_ROUTE (deferred)
- `monitor/pf_route.zig` — macOS/BSD PF_ROUTE (deferred)
- `monitor/windows.zig` — NotifyIpInterfaceChange (deferred)

### Discovery (`src/discovery/interface.zig`)

Discovers participants and endpoints; delivers events to DCPS via callbacks.

```zig
start(local_participant_info, callbacks) !void
prepare_writer(info) !void    // reserves what announcing and disposing need;
                              // for a prepared writer, holds its replacement
adopt_writer(guid) void       abandon_writer(guid) void  // keep or drop it
announce_writer(guid) void    retract_writer(guid) void
prepare_reader(info) !void    adopt_reader / abandon_reader
announce_reader(guid) void    retract_reader(guid) void
stop() void

// Callbacks delivered to DCPS:
on_participant_discovered / on_participant_lost
on_writer_discovered / on_writer_lost
on_reader_discovered / on_reader_lost
```

### Security (`src/security/interface.zig`)

Three sub-plugins: Authentication, AccessControl, Cryptographic. Default: `security/noop.zig`.
The security interface is plumbed through the RTPS/DCPS boundary but has no active
enforcement in the current data path — only the noop pass-through is implemented.
See `docs/design/security-pipeline.md` for the intended protection scope model.

### IntraProcessDelivery (`src/delivery/intraprocess.zig`)

A bundle that wires `MemoryTransport` and `DirectDiscovery` together for deterministic
in-process testing. Used by all DCPS-level tests added in Phase 29 and later.

```zig
var delivery = try IntraProcessDelivery.init(alloc);
defer delivery.deinit();

const t_w = try delivery.newTransport();
const d_w = try delivery.newDiscovery();
var factory_w = try DomainParticipantFactoryImpl.init(
    alloc, t_w.transport(), d_w.toDiscovery(), noop_security, .random, .{});
```

Each participant gets its own `MemoryTransport` and `DirectDiscovery` instance from the
shared `MemoryBus` / `DiscoveryBus`. Endpoint matching and data delivery are synchronous
with no timer threads. BEST_EFFORT QoS is fully supported; use `MockTransport` for
RELIABLE protocol-level tests (see `docs/design/testing-strategy.md`).

### MemoryTransport (`src/transport/memory.zig`)

Synchronous in-process transport. `send()` delivers immediately via a shared `MemoryBus`
port→handler map — no queue, no `deliverAll()` pump. Assigns each participant a fake
IPv4 address derived from its participant ID for locator routing.

### DirectDiscovery (`src/discovery/direct.zig`)

In-process discovery without SPDP/SEDP. When a writer or reader is announced, all
participants sharing the `DiscoveryBus` are notified synchronously, triggering immediate
QoS matching. No UDP packets, no timer threads, no leases.

### LossyTransport (`src/transport/lossy.zig`)

A transport shim that wraps any `Transport` and applies a `PacketPolicy` to each outgoing
`send()`. Built-in policies:

- `DropEveryNth` — drop every Nth packet (deterministic, 1-indexed)
- `DropRate` — drop each packet with probability p (0.0–1.0)
- `DropFirst` — drop the first N packets then pass all remaining

```zig
var policy = LossyTransport.DropEveryNth.init(3);
var lossy = try LossyTransport.init(alloc, inner_transport, policy.packetPolicy());
defer lossy.deinit(alloc);
```

Used in RELIABLE retransmit and NACK-triggered resend tests.

### Timer clock

Every participant's internal timers (deadline, liveliness, lease checks, heartbeats) read its
runtime's scheduling clock. A test drives them with a manual runtime's clock
(`test/support/manual_runtime.zig`).

### ContentFilteredTopic and QueryCondition evaluator (`src/dcps/filter.zig`)

SQL-subset parser and evaluator for `ContentFilteredTopic.filter_expression`. Gated by the
`-Dcontent-subscription-profile` build option. When false, parsed expressions are disabled
and the evaluator returns "match".

Supported grammar: comparison (`=`, `<>`, `<`, `<=`, `>`, `>=`, `LIKE`), `BETWEEN`,
`AND`, `OR`, `NOT`, parameter references (`%0`–`%99`), and dot-path field names.

The `FieldAccessor` vtable lets a typed wrapper or generated deserializer supply field
values without the filter module depending on generated code. Readers get that accessor
from `TypeSupport.get_field`. `ContentFilteredTopic` readers apply the expression before
enqueueing samples; `QueryCondition` applies its expression during `read()` / `take()`.
If a type has no registered field accessor, expressions are treated as unevaluable and
samples pass through.

---

## Configuration Schema (`idl/zzdds.idl`'s `DomainParticipantConfig`)

The schema is IDL, not hand-written: `zzdds::DomainParticipantConfig` in `idl/zzdds.idl` is the
source of truth, and `zidl -b zig --zig-generate-toml-config` (see `build.zig`'s `gen_zzdds_vendor`
step) generates the TOML-applying code for every field directly from it — there is no separate,
hand-maintained parser to fall out of sync, and no partial coverage: every field the IDL declares
is covered, because the codegen walks the IDL struct itself rather than a curated list. (The
converse also holds: only the field-type subset the codegen backend supports — scalars, strings,
enums, nested structs, `sequence<string>` — can appear in one of these structs at all; anything
else is a compile error in `zidl`'s own generated code, not a silent gap here.) `src/config/schema.zig`
is a separate, internal runtime representation the factory/participant impls use internally;
`src/config/generated.zig` converts from the IDL-generated type into it.

TOML values for enum fields are the exact IDL enumerator identifier (e.g. `"GUID_SPEC_RANDOM"`,
not a shortened alias) — mechanically derived by the codegen, not curated by hand. A key you omit
entirely is left at its IDL `@default`; there is no `null` literal (TOML doesn't have one, by
design — see `docs/decisions.md` §Configuration).

```toml
[domain]
id = 0
tag = ""                    # RTPS domain tag, at most 256 bytes; peers match only on equal id and tag

[participant]
name = ""                   # empty = auto
lease_duration_ms = 10000
announcement_period_ms = 3000
guid_strategy = "GUID_SPEC_RANDOM"  # "GUID_SPEC_RANDOM" | "GUID_HOST_BASED" | "GUID_FULLY_RANDOM"

[rtps]
fragment_size = 1280        # max RTPS message size before DATA_FRAG splitting (bytes); MTU-safe default, builtin endpoints too
reassembly_max_samples = 16         # per matched writer: fragmented samples reassembled at once
reassembly_max_bytes = 268435456    # per matched writer: bytes they declare; 0 = no bound

[transport.udp]
enabled = true
ipv4_enabled = true         # hard override; auto-detected per-interface otherwise
ipv6_enabled = true

# RTPS port formula (§9.6.1.1): PB + DG×domain_id + PG×participant_id + offset
port_base = 7400            # PB
domain_gain = 250           # DG
participant_gain = 2        # PG
meta_multicast_offset = 0   # D0
meta_unicast_offset = 10    # D1
data_multicast_offset = 1   # D2
data_unicast_offset = 11    # D3

# participant_id, meta_unicast_port, data_unicast_port: omit entirely for
# auto-assign / the computed RTPS-formula port. There's no "null" override —
# just don't mention the key.

# Interface names ("eth0") or IPs ("192.168.1.5"). Empty = all interfaces.
interfaces = []

multicast_group_v4 = "239.255.0.1"
multicast_group_v6 = "ff02::1"
multicast_ttl = 1

# false = bind to interface IP (Cyclone style); true = bind to 0.0.0.0 / ::
bind_wildcard = false

recv_buffer_size = 0          # bytes; 0 = OS default, grown toward 1 MiB if smaller (clamped/halved to OS limits)
send_buffer_size = 0          # bytes; 0 = OS default, grown to 64 KiB if smaller
interface_poll_interval_ms = 5000

[transport.tcp]
enabled = false               # TCP user data, independent of broker transport
bind_address = ""             # concrete IPv4 or unbracketed IPv6 address when enabled
reuse_connection_by_host = false
no_delay = true               # TCP_NODELAY: send each RTPS message at once, without Nagle
recv_buffer_size = 0          # bytes, per connection; 0 = OS default, which grows as needed
send_buffer_size = 0

[transport.shmem]             # docs/design/shmem-inbox-transport.md
enabled = false               # user data to same-host participants through shared memory, beside UDP or TCP
lanes = 32                    # most same-host participants sending to this one at once, 1 to 1024
lane_bytes = 262144           # per lane, a power of two from 256 KiB to 64 MiB
directory = ""                # "" = the platform's per-user default
sweep_interval_ms = 10000     # sweeps up after crashed participants; 0 = only at creation
payloads = true               # large payloads to same-host readers by reference (docs/design/shmem-payload-segments.md)
inline_below = 4096           # smaller payloads always go inline
segment_extent_bytes = 8388608   # each extent of payload memory, a multiple of 1 MiB
segment_max_bytes = 268435456    # the cap on all of them, below 4 GiB
reader_quota_bytes = 67108864    # most bytes lent to one reader participant at once
readers = 64                  # most same-host reader participants lent payloads at once, 1 to 1024

[discovery]
kind = "DISCOVERY_SPDP"  # a preset: "DISCOVERY_SPDP" | "DISCOVERY_STATIC" | "DISCOVERY_BROKER"
initial_peers = []       # ordinary SPDP seeds, with transport.udp.initial_peers; e.g. ["192.168.1.100:7400"]
static_config_file = ""
# peer_discovery_enabled = true   # overrides the preset; unset takes the preset's
# multicast_enabled = true        # needs peer discovery
# SPDP (with or without multicast), the broker beside it, or the broker alone run: a
# participant whose resolved discovery is STATIC, or none at all, is not created.

[discovery.broker]       # one broker authority; filling addresses alone enables nothing
# enabled = false        # unset takes the preset's: on for DISCOVERY_BROKER
addresses = []           # e.g. ["tcp://192.0.2.10:7400", "udp://[2001:db8::10]:7400"]; at most 16
view = "BROKER_VIEW_ALL" # or "BROKER_VIEW_TOPIC_CANDIDATES" | "BROKER_VIEW_TOPIC_PARTITION_CANDIDATES"
startup = "BROKER_ALLOW_DEGRADED"  # or "BROKER_REQUIRE_READY"

[discovery.broker.bootstrap]  # each optional; zero is invalid
# udp_payload_limit_bytes = 1232
# tcp_sample_limit_bytes = 65535
# attempt_timeout_ms = 2000
# startup_timeout_ms = 10000
# retry_min_delay_ms = 250
# retry_max_delay_ms = 30000

[qos]
reliability_kind = "BEST_EFFORT_RELIABILITY_QOS"  # or "RELIABLE_RELIABILITY_QOS"
durability_kind = "VOLATILE_DURABILITY_QOS"       # or "TRANSIENT_LOCAL_DURABILITY_QOS" | "TRANSIENT_DURABILITY_QOS" | "PERSISTENT_DURABILITY_QOS"
history_kind = "KEEP_LAST_HISTORY_QOS"            # or "KEEP_ALL_HISTORY_QOS"
history_depth = 1

[xtypes]
# type_lookup_enabled = true  # unset: the -Dtype-lookup setting; true without it fails creation
# dynamic_data_filtering = true  # unset: the -Ddynamic-types setting; true without it fails creation

[trace]                  # used only in a -Dwire-trace build; see Wire Trace
sink = "none"            # "none" | "stderr" | "stdout" | a file path
scope = "TRACE_ALL"      # or "TRACE_DISCOVERY" | "TRACE_USER"
format = "TRACE_TEXT"    # or "TRACE_NDJSON"
filter_mode = "TRACE_EXCLUDE"  # or "TRACE_INCLUDE"
filter_participants = [] # GUID prefixes, 24 hex digits each
```

`ProcessConfig` (also in `idl/zzdds.idl`) holds `default_participant_config`, read from
`./zzdds.toml` by `resolveProcessConfig`, and the settings of the implicit default runtime,
which a participant gets when its factory selects no runtime:

```toml
default_runtime_policy = "DEFAULT_RUNTIME_IMPLICIT"  # or "DEFAULT_RUNTIME_DISABLED": creation
                                                     # without a selected runtime fails

[default_runtime]
mode = "RUNTIME_MODE_BUILD_DEFAULT"  # or "RUNTIME_MODE_HOSTED"; the implicit default is
                                     # never manual, so "RUNTIME_MODE_MANUAL" is refused
hosted_workers = 2                   # worker threads, at least 1
inline_turns = 8                     # turns a submitting thread may run directly; 0 queues
```

Installing a process config hands these to the default registry: implicit runtimes started
afterwards use them, and the disabled policy applies only if nothing configured the default
first. Adding more process-wide fields later is just adding a member to that IDL struct —
no codegen or parser changes needed.

---

## Logging (`src/log.zig`)

All diagnostic log output uses scoped loggers defined in `src/log.zig`.
Do not call `std.log.*` directly — use the appropriate scope:

| Scope | Constant | Used in |
|---|---|---|
| `zzdds_rtps` | `log.rtps` | `src/rtps/` |
| `zzdds_spdp` | `log.spdp` | `src/discovery/spdp.zig` |
| `zzdds_sedp` | `log.sedp` | `src/discovery/sedp.zig` |
| `zzdds_transport` | `log.transport` | `src/transport/` |
| `zzdds_dcps` | `log.dcps` | `src/dcps/` |

Applications control verbosity at compile time in their root module:

```zig
pub const std_options = std.Options{
    .log_scope_levels = &.{
        .{ .scope = .zzdds_rtps,      .level = .debug },
        .{ .scope = .zzdds_spdp,      .level = .err   },
        .{ .scope = .zzdds_sedp,      .level = .warn  },
        .{ .scope = .zzdds_transport, .level = .warn  },
        .{ .scope = .zzdds_dcps,      .level = .warn  },
    },
};
```

Scopes not listed default to the process-wide `std.options.log_level`.
For runtime filtering, override `std_options.logFn`.

---

## Wire Trace (`src/trace.zig`)

A second, independent observability system for structured RTPS wire events: each DATA,
HEARTBEAT, ACKNACK and GAP a participant's endpoints send or receive, with the sending
participant and, where known, the one it went to (`dst`).

**Cost is a build choice, behavior is configuration.** `-Dwire-trace=true` compiles the trace
in; without it (the default) `Tracer` is a zero-size struct and every `tracer.submit(...)` call
is dead-code eliminated. What a `-Dwire-trace` build traces, and where, is each participant's
`[trace]` config (`zzdds::TraceConfig`), so a C, C++ or Java application can trace from
`zzdds.toml` with no code:

```toml
[default_participant_config.trace]
sink = "stderr"            # "none" (default) | "stderr" | "stdout" | a file path
scope = "TRACE_DISCOVERY"  # SPDP/SEDP/WLP built-in endpoints; or "TRACE_USER" | "TRACE_ALL"
format = "TRACE_TEXT"      # or "TRACE_NDJSON" (one JSON object per line)
filter_mode = "TRACE_INCLUDE"
filter_participants = ["011b87d8376af345fb91073d"]
```

- **Sinks** are opened once per process and shared by every participant that names them (a file
  by identity, so `trace.txt` and `./trace.txt` are one sink); they
  stay open until the process exits and flush every event, so a crash or `exit` loses none. A
  file is truncated when first opened, so give each process its own path. Stderr output holds
  the process's stderr lock, so it does not interleave with log lines.
- **The filter** selects events by the participants they involve, the sender or the
  destination: `TRACE_EXCLUDE` (the default; an empty list traces everything) drops events
  involving a listed participant, `TRACE_INCLUDE` keeps only those.
- **Without `-Dwire-trace`** the `[trace]` section is still validated, so a config valid in one
  build is valid in the other, and ignored; a configured sink logs one warning per process.

A Zig application can install a sink of its own, an in-memory one in a test or an
`AsyncRingSink`, in place of the configured one; the scope and filter still apply:

```zig
var asink = try trace.AsyncRingSink.init(alloc, 4096, file_writer_ptr, .ndjson);
try asink.attachRuntime(rt);       // drains on the runtime; or call asink.flush() yourself
factory.setTraceSink(asink.sink());
// ... create participants, use them ...
asink.deinit();  // flushes remaining events before returning
```

A participant computes its tracers from its config (`trace.tracersFor`) when it is created: one
for its user DataWriters and DataReaders, and one it hands to the discovery plugin through
`ParticipantAnnouncement.tracer` when discovery starts serving it.

**Key types:** `TraceEvent` (tagged union covering all RTPS submessages + `skipped`),
`GuidFilter` (include/exclude by participant), `Sink` vtable, `SyncSink`, `AsyncRingSink`,
`NoopSink`, `Tracer`, `Tracers`.
