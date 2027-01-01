// Reusable browser JS driver for `zzdds` WebAssembly (`wasm32-freestanding`) modules.
//
// Bridges WebSocket binary datagrams (`[type:1][ip4:4][port:2 BE][rtps...]`),
// clocks (`performance.now`, `Date.now`), CSPRNG (`crypto.getRandomValues`),
// and the cooperative `nextDeadline` timer loop into a `zzdds_wasm` module.

export const WIRE_ASSIGN_LOCATOR = 0x01;
export const WIRE_DATAGRAM = 0x02;

export class ZzddsWasmClient {
  constructor({
    wasmUrl,
    wsUrl,
    extraEnv = () => ({}),
    onInit,
    onTick,
    onStatus,
    onLog,
  }) {
    this.wasmUrl = wasmUrl;
    this.wsUrl = wsUrl;
    this.extraEnv = extraEnv;
    this.onInit = onInit;
    this.onTick = onTick;
    this.onStatus = onStatus || (() => {});
    this.onLog = onLog || ((lvl, msg) => console.log(`[zzdds:${lvl}]`, msg));

    this.wasm = null;
    this.mem = null;
    this.ws = null;
    this.timerId = null;
    this.initialized = false;
    this.locatorStr = "";
    this.decoder = new TextDecoder();
    this.encoder = new TextEncoder();
  }

  async start() {
    this.onStatus("Loading WASM...");
    const resp = await fetch(this.wasmUrl);
    if (!resp.ok) throw new Error(`Failed to fetch WASM: ${resp.status}`);
    const bytes = await resp.arrayBuffer();

    const baseEnv = {
      js_now_mono_ns: () => BigInt(Math.round(performance.now() * 1e6)),
      js_now_wall_ns: () => BigInt(Date.now()) * 1000000n,
      js_random_fill: (ptr, len) => {
        crypto.getRandomValues(new Uint8Array(this.mem.buffer, ptr, len));
      },
      js_net_send: (ipBe, port, ptr, len) => {
        if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return 1;
        const frame = new Uint8Array(7 + len);
        const dv = new DataView(frame.buffer);
        frame[0] = WIRE_DATAGRAM;
        dv.setUint32(1, ipBe >>> 0, false);
        dv.setUint16(5, port & 0xffff, false);
        frame.set(new Uint8Array(this.mem.buffer, ptr, len), 7);
        this.ws.send(frame);
        return 0;
      },
      js_log: (level, ptr, len) => {
        const msg = this.decoder.decode(new Uint8Array(this.mem.buffer, ptr, len));
        this.onLog(level, msg);
      },
    };

    const env = { ...baseEnv, ...this.extraEnv(this) };
    const { instance } = await WebAssembly.instantiate(bytes, { env });
    this.wasm = instance.exports;
    this.mem = instance.exports.memory;

    this.onStatus("Connecting WebSocket...");
    this.ws = new WebSocket(this.wsUrl);
    this.ws.binaryType = "arraybuffer";

    this.ws.onopen = () => {
      this.onStatus("Connected (waiting for locator)...");
    };

    this.ws.onmessage = (ev) => {
      const buf = new Uint8Array(ev.data);
      if (buf.length < 7) return;
      const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
      const kind = buf[0];
      const ipBe = dv.getUint32(1, false);
      const port = dv.getUint16(5, false);

      if (kind === WIRE_ASSIGN_LOCATOR && !this.initialized) {
        const ipStr = `${(ipBe >>> 24) & 255}.${(ipBe >>> 16) & 255}.${(ipBe >>> 8) & 255}.${ipBe & 255}`;
        this.locatorStr = `${ipStr}:${port}`;
        const rc = this.onInit(this, ipBe, port);
        if (rc !== 0) {
          this.onStatus(`WASM init failed (${rc})`);
          return;
        }
        this.initialized = true;
        this.onStatus(`Active — locator ${this.locatorStr}`);
        this.tick();
      } else if (kind === WIRE_DATAGRAM && this.initialized) {
        const payload = buf.subarray(7);
        const ptr = this.wasm.wasm_alloc(payload.length);
        if (ptr) {
          new Uint8Array(this.mem.buffer, ptr, payload.length).set(payload);
          this.wasm.zzdds_on_recv(ipBe, port, ptr, payload.length);
          this.wasm.wasm_free(ptr, payload.length);
        }
        this.tick();
      }
    };

    this.ws.onclose = () => {
      if (this.timerId !== null) clearTimeout(this.timerId);
      this.onStatus("Disconnected");
    };
  }

  tick() {
    if (!this.initialized) return;
    if (this.timerId !== null) {
      clearTimeout(this.timerId);
      this.timerId = null;
    }
    const delayMs = this.onTick(this);
    if (delayMs >= 0) {
      this.timerId = setTimeout(() => this.tick(), delayMs);
    }
  }

  allocString(str) {
    const bytes = this.encoder.encode(str);
    const ptr = this.wasm.wasm_alloc(bytes.length);
    if (!ptr) return { ptr: 0, len: 0 };
    new Uint8Array(this.mem.buffer, ptr, bytes.length).set(bytes);
    return { ptr, len: bytes.length };
  }

  freeBytes(ptr, len) {
    if (ptr) this.wasm.wasm_free(ptr, len);
  }

  readString(ptr, len) {
    return this.decoder.decode(new Uint8Array(this.mem.buffer, ptr, len));
  }
}
