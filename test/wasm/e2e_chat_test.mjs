// End-to-end verification for zzdds wasm_runtime:
//   1. Spawns zig-out/bin/zzdds-ws-relay --mode virtual-lan
//   2. Verifies static HTTP serving (index.html, zzdds-wasm.js, zzdds_wasm_chat.wasm)
//   3. Connects 2 WASM DDS participants (alice & bob) over WebSocket
//   4. Verifies SPDP/SEDP discovery + RELIABLE ChatMessage delivery (alice <-> bob)
//   5. Connects late-joining participant (charlie) and verifies TRANSIENT_LOCAL history delivery

import { spawn } from "node:child_process";
import crypto from "node:crypto";
import assert from "node:assert/strict";

const PORT = 18089;
const BASE_HTTP = `http://127.0.0.1:${PORT}`;
const WS_URL = `ws://127.0.0.1:${PORT}/rtps`;
const RELAY_PATH = new URL("../../zig-out/bin/zzdds-ws-relay", import.meta.url).pathname;
const WEB_DIR = new URL("../../zig-out/wasm-chat", import.meta.url).pathname;

const WIRE_ASSIGN_LOCATOR = 0x01;
const WIRE_DATAGRAM = 0x02;

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

async function createNodeClient(wasmBytes, senderName) {
  const decoder = new TextDecoder();
  const encoder = new TextEncoder();
  const received = [];
  const startNs = process.hrtime.bigint();
  let mem;
  let ws;
  let wasm;
  let timerId = null;
  let initialized = false;
  let resolveReady;
  const ready = new Promise((r) => { resolveReady = r; });

  const env = {
    js_now_mono_ns: () => process.hrtime.bigint() - startNs,
    js_now_wall_ns: () => BigInt(Date.now()) * 1000000n,
    js_random_fill: (ptr, len) => {
      crypto.randomFillSync(new Uint8Array(mem.buffer, ptr, len));
    },
    js_net_send: (ipBe, port, ptr, len) => {
      if (!ws || ws.readyState !== WebSocket.OPEN) return 1;
      const frame = new Uint8Array(7 + len);
      const dv = new DataView(frame.buffer);
      frame[0] = WIRE_DATAGRAM;
      dv.setUint32(1, ipBe >>> 0, false);
      dv.setUint16(5, port & 0xffff, false);
      frame.set(new Uint8Array(mem.buffer, ptr, len), 7);
      ws.send(frame);
      return 0;
    },
    js_log: (lvl, ptr, len) => {
      if (lvl <= 1) {
        console.error(`[${senderName} wasm log ${lvl}]`, decoder.decode(new Uint8Array(mem.buffer, ptr, len)));
      }
    },
    js_on_chat_message: (sPtr, sLen, seq, tPtr, tLen) => {
      const sender = decoder.decode(new Uint8Array(mem.buffer, sPtr, sLen));
      const text = decoder.decode(new Uint8Array(mem.buffer, tPtr, tLen));
      received.push({ sender, seq: seq >>> 0, text });
    },
  };

  const { instance } = await WebAssembly.instantiate(wasmBytes, { env });
  wasm = instance.exports;
  mem = instance.exports.memory;

  function tick() {
    if (!initialized) return;
    if (timerId !== null) {
      clearTimeout(timerId);
      timerId = null;
    }
    const delayMs = wasm.chat_tick();
    if (delayMs >= 0) {
      timerId = setTimeout(tick, Math.min(delayMs, 50));
    }
  }

  ws = new WebSocket(WS_URL);
  ws.binaryType = "arraybuffer";
  ws.addEventListener("message", (ev) => {
    const buf = new Uint8Array(ev.data);
    if (buf.length < 7) return;
    const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
    const kind = buf[0];
    const ipBe = dv.getUint32(1, false);
    const port = dv.getUint16(5, false);

    if (kind === WIRE_ASSIGN_LOCATOR && !initialized) {
      const nameBytes = encoder.encode(senderName);
      const ptr = wasm.wasm_alloc(nameBytes.length);
      new Uint8Array(mem.buffer, ptr, nameBytes.length).set(nameBytes);
      const rc = wasm.chat_init(ipBe, port, ptr, nameBytes.length);
      wasm.wasm_free(ptr, nameBytes.length);
      assert.equal(rc, 0, `${senderName} chat_init failed: ${rc}`);
      initialized = true;
      tick();
      resolveReady();
    } else if (kind === WIRE_DATAGRAM && initialized) {
      const payload = buf.subarray(7);
      const ptr = wasm.wasm_alloc(payload.length);
      new Uint8Array(mem.buffer, ptr, payload.length).set(payload);
      wasm.zzdds_on_recv(ipBe, port, ptr, payload.length);
      wasm.wasm_free(ptr, payload.length);
      tick();
    }
  });

  await ready;

  return {
    received,
    send(text) {
      const b = encoder.encode(text);
      const ptr = wasm.wasm_alloc(b.length);
      new Uint8Array(mem.buffer, ptr, b.length).set(b);
      const rc = wasm.chat_send(ptr, b.length);
      wasm.wasm_free(ptr, b.length);
      assert.equal(rc, 0, `${senderName} chat_send failed: ${rc}`);
      tick();
    },
    stats() {
      return {
        tx: wasm.chat_tx_packets() >>> 0,
        rx: wasm.chat_rx_packets() >>> 0,
      };
    },
    close() {
      if (timerId !== null) clearTimeout(timerId);
      ws.close();
    },
  };
}

async function waitFor(pred, timeoutMs, label) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await pred()) return;
    await sleep(25);
  }
  throw new Error(`Timed out waiting for: ${label}`);
}

const relay = spawn(RELAY_PATH, [
  "--mode", "virtual-lan",
  "--port", String(PORT),
  "--web-dir", WEB_DIR,
], { stdio: ["ignore", "pipe", "pipe"] });

relay.stderr.on("data", (d) => process.stderr.write(d));

try {
  await waitFor(async () => {
    try {
      const r = await fetch(`${BASE_HTTP}/index.html`);
      return r.ok;
    } catch {
      return false;
    }
  }, 3000, "relay HTTP ready");

  assert.equal((await fetch(`${BASE_HTTP}/`)).status, 200);
  assert.equal((await fetch(`${BASE_HTTP}/zzdds-wasm.js`)).status, 200);
  const rWasm = await fetch(`${BASE_HTTP}/zzdds_wasm_chat.wasm`);
  assert.equal(rWasm.status, 200);
  const wasmBytes = new Uint8Array(await rWasm.arrayBuffer());
  console.log(`[e2e] fetched zzdds_wasm_chat.wasm (${wasmBytes.byteLength} bytes)`);

  const alice = await createNodeClient(wasmBytes, "alice");
  const bob = await createNodeClient(wasmBytes, "bob");

  alice.send("hello from wasm alice!");
  await waitFor(
    () => bob.received.some((m) => m.sender === "alice" && m.text === "hello from wasm alice!"),
    5000,
    "bob receives alice's message"
  );
  console.log("[e2e] PASS: bob received alice's message");

  bob.send("hi alice, from wasm bob!");
  await waitFor(
    () => alice.received.some((m) => m.sender === "bob" && m.text === "hi alice, from wasm bob!"),
    5000,
    "alice receives bob's reply"
  );
  console.log("[e2e] PASS: alice received bob's reply");

  const charlie = await createNodeClient(wasmBytes, "charlie");
  await waitFor(
    () =>
      charlie.received.some((m) => m.sender === "alice" && m.text === "hello from wasm alice!") &&
      charlie.received.some((m) => m.sender === "bob" && m.text === "hi alice, from wasm bob!"),
    5000,
    "late-joiner charlie receives TRANSIENT_LOCAL history"
  );
  console.log("[e2e] PASS: late-joiner charlie received TRANSIENT_LOCAL history");
  console.log("[e2e] stats:", { alice: alice.stats(), bob: bob.stats(), charlie: charlie.stats() });

  alice.close();
  bob.close();
  charlie.close();
} finally {
  relay.kill("SIGTERM");
}
