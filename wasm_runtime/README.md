# `zzdds` WebAssembly Runtime (`wasm_runtime`)

Browser WebAssembly (`wasm32-freestanding`) adapter for `zzdds`, built on the
Tier 2 single-driver freestanding profile.

## Components

- **`src/rx_ring.zig`**: Bounded static-slot RX ring buffer for incoming RTPS datagrams.
- **`src/ws_udp_transport.zig`**: `zzdds.transport.Transport` over binary WebSocket envelopes (`[type:1][ip4:4][port:2 BE][rtps_payload...]`).
- **`src/progress_backend.zig`**: Cooperative nonblocking `zzdds.runtime.ProgressBackend` driven by the browser event loop.
- **`src/wasm_host.zig`**: `extern "env"` browser host bindings (`performance.now`, `Date.now`, `crypto.getRandomValues`, `js_net_send`, `js_log`) and `nextDelayMs` / allocator export helpers.
- **`js/zzdds-wasm.js`**: Reusable ES module driver connecting WebSockets and `setTimeout` scheduling to a compiled `.wasm` participant.
- **`tools/wasm_relay.zig`**: Lightweight dual-mode HTTP + WebSocket RTPS dev relay (`--mode virtual-lan` for browser-to-browser, `--mode lan-udp` for transparent LAN UDP/multicast interop with native/MCU DDS peers).

## Build & Test

```bash
# Run host unit tests for the WASM adapter
zig build test-wasm

# Build the WASM chat example + dev relay (zig-out/wasm-chat/ & zig-out/bin/zzdds-ws-relay)
zig build wasm-chat -Doptimize=ReleaseSmall

# Run the browser-to-browser chat demo
./zig-out/bin/zzdds-ws-relay --mode virtual-lan --port 8080 --web-dir zig-out/wasm-chat
# Open http://localhost:8080 in two or more browser tabs.

# Run the Node 24 end-to-end WebSocket verification test
node test/wasm/e2e_chat_test.mjs
```
