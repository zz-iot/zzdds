# interop

Run these Python scripts from `examples/interop/` after
[building the bindings](../README.md). The runners share
[`_common.py`](../_common.py).

Shape and HelloWorld test all 30 ordered cross-language pairs across Zig,
C, C++, Java, Python and Rust. Catchup adds six same-language pairs.
Discovery, participant configuration, presence, registry, raw loans and
waitsets use smaller matrices. See each script’s `PAIRS` for the exact cases.

- `cross_binding_smoke_test.py` — builds `c/custom-allocator` and
  `cpp/custom-allocator`, then runs each one's publisher against the other's
  subscriber (both directions), over real UDP DDS discovery. Confirms the C
  and C++ bindings are wire-compatible, not just each internally consistent.

  ```sh
  ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./cross_binding_smoke_test.py
  ```

- `shape_cross_binding_smoke_test.py` also checks each binding's `--cft` support in a
  same-language pub/sub pair with the subscriber filtering on `shapesize`,
  confirming every binding's reader actually drops non-matching samples. The
  CFT check runs both sides indefinitely and waits for the publisher's own
  logged match confirmation (not a fixed delay) before checking results, so
  it isn't a guess about how long DDS discovery happens to take on a given
  machine.

  ```sh
  ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./shape_cross_binding_smoke_test.py
  ```

- `hello_world_cross_binding_smoke_test.py` checks that all ten samples arrive in order.

  ```sh
  ZZDDS_ZIG_OUT=/path/to/zzdds/zig-out ./hello_world_cross_binding_smoke_test.py
  ```
