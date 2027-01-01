//! Browser WebAssembly adapter for `zzdds`.

pub const rx_ring = @import("rx_ring.zig");
pub const ws_udp_transport = @import("ws_udp_transport.zig");
pub const progress_backend = @import("progress_backend.zig");
pub const wasm_host = @import("wasm_host.zig");

pub const RxRing = rx_ring.RxRing;
pub const RxStats = rx_ring.RxStats;
pub const WsUdpTransport = ws_udp_transport.WsUdpTransport;
pub const TransportConfig = ws_udp_transport.TransportConfig;
pub const SendResult = ws_udp_transport.SendResult;
pub const WireType = ws_udp_transport.WireType;
pub const WasmProgressBackend = progress_backend.WasmProgressBackend;
