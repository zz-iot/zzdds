# zzdds performance measurements

Not part of `zig build test`: wall-clock numbers from real processes on one host, which
vary with the machine and its load. Each package here builds against the zzdds repo root
as an out-of-tree package, like `examples/`.

## transport-bench

One reliable writer and one reliable reader in two processes, over UDP, TCP or shared
memory, chosen by the `zzdds.toml` in each process's working directory.

- **Latency:** `ping` writes a sample and waits for `pong` to echo it; the round trip's
  median and 99th percentile.
- **Throughput:** `flood` writes as fast as a KEEP_ALL history of 64 samples lets it, and
  waits for every sample to be acknowledged; `sink` takes them.
- **Messages per sample:** the user-data messages both participants received while
  measuring (`DomainParticipantImpl.ingress_messages`, a test-only peek at zzdds
  internals), over the samples. The sink counts the whole run, warm-up included,
  since it can't tell where the warm-up's messages end. A reliable sample costs at least a DATA and its share of
  ACKNACKs; the rest is HEARTBEATs, fragments and repairs.

```
perf/run_transport_bench.py --build                         # every transport and size, median of 3
perf/run_transport_bench.py --transports tcp shmem --sizes 64 1048576 --json after.json
perf/run_transport_bench.py --compare before.json after.json
```

`--build` runs `zig build -Doptimize=ReleaseFast` in `perf/zig/transport-bench` (`ZIG`
names the compiler, default `zig`). A run takes several minutes; keep the machine
otherwise idle, since a build alongside skews it.
