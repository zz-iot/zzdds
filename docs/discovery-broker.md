# Standalone discovery broker

`zzdds-broker` distributes participant and endpoint discovery metadata. Matched
peers exchange application data directly, so they still need a mutually
reachable data transport. Use a trusted network. The broker protocol is
provisional and provides no authenticated or encrypted discovery.

## Run locally

Platform SDK archives built after v0.4.3 include the broker and a loopback example. From the
extracted directory, run

```sh
bin/zzdds-broker --config share/zzdds/broker.example.toml
```

On Windows use `bin\zzdds-broker.exe`. The Python wheel and standalone Java
JAR do not include the broker.

For a source build, run `zig build broker` from the zzdds repository root.
Then run the command above from `zig-out/` to start the server. To customize it,
copy the example to `broker.toml`, edit it and pass its path to `--config`.
The example uses these settings.

```toml
listen = "tcp://127.0.0.1:7500"
domain_id = 0
domain_tag = ""
max_clients = 64
```

Only `listen` is required. The other values shown are defaults. Each process
serves one domain ID and tag on one unicast address. Choose a local numeric
IPv4 or bracketed IPv6 address and a nonzero port, e.g. `udp://[::1]:7500`.
The listener binds that address specifically. Pick a port outside the ports
used by your DDS participants. Use a reachable interface address for remote
clients. Running separate processes at different addresses creates independent
discovery stores, even when both have the same domain ID and tag.

The broker logs its listener after binding. Use a client's discovery readiness
to check admission and synchronization. Stop with Ctrl+C, SIGTERM on POSIX or
Ctrl+Break on Windows. The broker stops receiving, releases sessions and logs
the cumulative number of confirmed sessions, including reconnections. It
doesn't persist the store or wait for clients to acknowledge shutdown.
Invalid configuration exits with status 2 and a bind failure with status 1.

## Connect applications

For applications loading a **process** configuration, save this separately as
`client.toml`. Both clients must use the broker's domain ID and tag.

```toml
[default_participant_config.discovery]
kind = "DISCOVERY_BROKER"

[default_participant_config.discovery.broker]
addresses = ["tcp://127.0.0.1:7500"]
startup = "BROKER_REQUIRE_READY"
```

For a participant configuration, omit the `default_participant_config.`
prefix. To keep direct SPDP/SEDP discovery alongside the broker, change
`kind` to `"DISCOVERY_SPDP"` and set `enabled = true` in the broker table.
See [discovery configuration](architecture.md) for view and timing options.

The broker address selects the discovery connection. User data defaults to UDP.
To use direct TCP data between two clients on this host, add the following
to both client configurations. For IPv4 loopback use `"127.0.0.1"` instead.

```toml
[default_participant_config.transport.tcp]
enabled = true
bind_address = "::1"
```

For clients on different hosts, each needs its own reachable interface address.
Use a numeric IP address without brackets or a port. The participant binds an
ephemeral port and advertises it with that address. Both peers need compatible
data transports. A single broker listener serves one protocol and address
family, so all clients of that listener use the same broker transport.

To try two separate processes, build the [Shape example](../examples/zig/shape)
with `(cd examples/zig/shape && zig build)`. Run these commands from the
repository root in separate terminals with the broker running.

```sh
examples/zig/shape/zig-out/bin/shape_main -S --config client.toml
examples/zig/shape/zig-out/bin/shape_main -P --config client.toml
```

The subscriber should print BLUE Square samples. The broker carries discovery
only. If the broker stops, clients retry admission. Remote associations survive
while their freshness grants hold or another discovery source sustains them.
The next session uploads a fresh inventory and synchronizes a new view.

When you delete a participant with an established broker session, zzdds
allows up to 100 ms in total for pending endpoint removals to reach the
broker and receive a reply. Deletion can finish earlier when the upload
completes or the session fails. This wait does not cover propagation to
other participants. If a removal never reaches the broker, peers can
retain the association until discovery expires or updates it.

See [standalone broker process tests](testing.md#standalone-broker-processes)
for an automated check of this setup. The [Linux virtual LAN tests](testing.md#separate-network-stacks-on-linux)
also isolate the running broker from both clients while leaving the direct path
between clients intact.

Broker-only peers exchange writer liveliness assertions (WLP) and, when
enabled, TypeLookup requests and replies directly. Allow traffic between
the peers' advertised metatraffic addresses as well as their user data
addresses. Reaching the broker alone does not establish either path.

## First release limits

- `max_clients` (1–65535) sizes each of the pending challenge, introduction
  and registration tables at startup. It counts participant sessions, not
  processes. It does not bound total memory or unauthenticated TCP connections.
- UDP sessions share a receive queue. Its runtime limit is eight entries
  per configured client, with a minimum of 64 and a maximum of 1,024.
  One entry is reserved for work in progress. The queue allocates on demand
  and still limits payloads to 4 MiB in total. Per-peer limits can cause
  earlier drops during a burst.
- The broker accepts up to 256 records per origin inventory, 32 KiB per record
  and 1 MiB per inventory, subject to negotiated frame and client view limits.
  Registration leases range from 1 to 30 seconds, capped at admission by the
  advertised participant lease. A participant lease below 1 second is refused.
- One listener keeps every registration in the same driver and store.
  Multiple listeners sharing an authority, administrative inspection and
  bounded session draining remain future work.
