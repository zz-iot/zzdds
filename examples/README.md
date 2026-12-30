# zzdds examples

Start with [HelloWorld](docs/design/hello-world-reference-app.md) for a
reliable publisher and subscriber, or [Shape](docs/design/shape-reference-app.md)
for configurable traffic and content filters.

The `zig/`, `c/`, `cpp/`, `java/`, `python/` and `rust/` directories each
contain `hello_world`, `shape`, `waitset`, `catchup`, `presence`, `registry`,
`discovery`, `participant-config` and `raw-loan`. See the
[reference designs](docs/design/) for the scenarios and [interop](interop/)
for cross-language tests.

- C and C++ include custom allocator examples. C++ also has an optional
  [OpenCV example](cpp/opencv_zzdds/README.md).
- Java, Python and Rust include `listener-pubsub`.
- Zig includes [resource inspection](zig/resource-inspect/) and
  [experimental loadable typesupport](zig/typesupport-library/).

Every example builds against the zzdds it lives inside — a core fix and the
example that needed it land as one commit, so there's no separate version to
track and nothing to pin against a specific zzdds release.

Build zzdds first with whatever bindings you need — `run_all.py` (below)
detects which of these you actually built and skips accordingly, so it's
fine to only build what you're testing:

```sh
cd /path/to/zzdds  # repo root, one level up from examples/
zig build -Dc-binding=true -Dcpp-binding=true -Djava-binding=true -Dpython-binding=true -Drust-binding=true install
```

Run the commands below from `examples/` unless indicated otherwise.

## Config file library

`config/` holds a handful of standalone `zzdds.toml`-style scenarios
(`ipv4-only.toml`, `ipv6-only.toml`, `tcp-non-discovery.toml`,
`unicast-only.toml`, `custom-ports.toml`, `short-lease.toml`) that any
binding's `--config <path>` support can point at, to reproduce/isolate a
reported interop or config-resolution bug without writing new code each
time. Each file has a top comment describing exactly what it isolates and
why. All six `shape` ports support `--config`. See
[Java Shape](java/shape/README.md) for the Java configuration path.

## Running everything at once

```sh
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./run_all.py
```

Builds and runs every example and smoke test below in one pass. Whatever
that zig-out wasn't built to support (a missing binding, missing OpenCV) is
**skipped**, not failed — e.g. a c-binding-only zzdds build just skips the
cpp/java/interop sections and still exits 0. That's the right default for a
human pointing this at whatever they happened to build.

For CI wired into zzdds's own pipeline, pass `--strict` instead: every skip
becomes a hard failure, so a change to zzdds's build flags that accidentally
drops a binding these examples need shows up as a red CI run instead of a
silently-shrinking test surface. A real build/run failure is always a
failure, in both modes — `--strict` only changes how a *missing
prerequisite* is treated.

```sh
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./run_all.py --strict
```

On Windows, run from a development shell with Zig, a JDK, Python, Rust, CMake and
the Visual Studio C++ tools on PATH. From the repository root:

```bat
zig build -Dc-binding=true -Dcpp-binding=true -Djava-binding=true -Dpython-binding=true -Drust-binding=true install
python examples\run_all.py --strict --skip-opencv
```

`--skip-opencv` explicitly excludes only the optional OpenCV example. Every
binding and cross-language scenario remains required. The runners support
Windows `.exe` names and both single-config CMake generators (Ninja/Makefiles)
and multi-config generators (Visual Studio, using `Debug`). Shape filter tests
observe flushed application output directly and do not require `stdbuf`.

## Building everything for one language

`run_all.py` covers all of this at once; the commands below are the same
work broken out per language, for when you only want one of them:

C and C++ use CMake. Java, Python and Rust each have `build_all.py` and
`run_all.py`. Build Zig packages separately as shown below.

```sh
# C
cmake -DCMAKE_PREFIX_PATH=/path/to/zzdds/zig-out -B c/build -S c
cmake --build c/build

# C++ (opencv_zzdds is skipped automatically if OpenCV isn't installed)
cmake -DCMAKE_PREFIX_PATH=/path/to/zzdds/zig-out -B cpp/build -S cpp
cmake --build cpp/build

# Java (replace java with python or rust for those bindings)
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out python3 java/build_all.py
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out python3 java/run_all.py
```

Zig examples are plain `zig build` packages with no shared aggregator —
build each one directly (see `zig/hello_world/README.md` /
`zig/shape/README.md`):

```sh
(cd zig/hello_world && zig build)
(cd zig/shape && zig build)
```

## CI-friendly execution checks

Also covered by `run_all.py`. Building everything is necessary but not
sufficient — these actually run each example and check for correct output,
no camera/display/hardware required:

```sh
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./interop/cross_binding_smoke_test.py
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./interop/shape_cross_binding_smoke_test.py
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./interop/hello_world_cross_binding_smoke_test.py
ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./cpp/opencv_zzdds/smoke_test.py
```

## Experimental loadable typesupport

[Loadable typesupport](zig/typesupport-library/README.md): experimental typesupport
inspection/pub/sub host, two independent providers and an optional Fast DDS peer.
Build and run it explicitly using the linked instructions; it requires the
experimental zidl package and is separate from the normal example runner.
