# Shape example — what it demonstrates

Shape is a configurable publisher and subscriber in Zig, C, C++, Java,
Python and Rust. The [interop runner](../../interop/shape_cross_binding_smoke_test.py)
checks all 30 cross-language directions and exercises content filtering
within each binding. Use the [Zig port](../../zig/shape/README.md) for
`--report-discovery`, which reports broker status and endpoint matches.

## The type

All six ports use this [appendable type](../../zig/shape/idl/shape.idl).

```idl
@appendable
struct ShapeType {
  @key
  string<128> color;
  int32 x;
  int32 y;
  int32 shapesize;
  sequence<uint8> additional_payload_size;
};
```

Topic name is one of `Square`/`Circle`/`Triangle` (`-t`, default `Square`) —
these are different topics of the same `ShapeType`, not different IDL types.

## CLI

Run any binding's `shape_main`-equivalent with `-h`/`--help` for the full,
authoritative flag list — it changes independently of this doc, so this is a
summary, not a source of truth:

- **Mode:** `-P`/`-S` (publisher/subscriber, required)
- **QoS:** `-b`/`-r` (reliability), `-k` (history depth), `-D` (durability),
  `-f`/`--deadline`, `--lifespan`, `-s` (ownership strength), `-x`
  (XCDR1/XCDR2), `-p` (partition)
- **Topic/data:** `-t`, `-c` (color/key), `-z` (size), `-n` (instance count),
  `--num-topics`, `--additional-payload`, `--cft` (content filter)
- **Timing:** `-i`/`--num-iterations`, `--write-period`, `--read-period`
- **Presentation/coherent sets:** `--access-scope`, `--ordered`,
  `--coherent`, `--coherent-sample-count`
- **Other:** `-d` (domain), `-w` (print writer-side samples), `--take-read`,
  `-R` (read instead of take)

QoS here is entirely CLI-driven, built fresh per run — the `--config` file
support below is separate and doesn't affect these flags.

## Config-file support (`--config <path>`)

Pass a [configuration file](../../config/) to select discovery, transports,
static peers and port allocation before creating the participant factory.
C and C++ use the process configuration API. The Zig adapter calls
`configureFromFile`, Java uses [`ZzddsRuntime.configureFromFile`](../../java/shape/README.md#config-file-support---config-path),
and Python and Rust call their runtime’s `configure_from_file`.
