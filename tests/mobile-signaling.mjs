// Run with node --test tests/mobile-signaling.mjs. No broker or real keys needed.
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";
import { test } from "node:test";
import assert from "node:assert/strict";

const html = readFileSync(new URL("../apps/mobile-web/index.html", import.meta.url), "utf8");
const source = html.slice(html.indexOf("const LuXianMQTT ="), html.indexOf("function sendImmediateBye"));

function fixture(fast, dropFirst = false, silentCount = 1) {
  const sockets = [];
  class Socket {
    static OPEN = 1;
    readyState = 1;
    sent = [];
    constructor() {
      sockets.push(this);
      queueMicrotask(() => this.onopen());
    }
    close() { this.readyState = 3; this.onclose?.(); }
    send(bytes) {
      this.sent.push(bytes);
      const reply = data => queueMicrotask(() => this.onmessage({ data: Uint8Array.from(data).buffer }));
      if (bytes[0] === 16) reply([32, 2, 0, 0]);
      if (bytes[0] === 130) reply([144, 3, 0, 1, 0]);
      if (bytes[0] !== 48 || sockets.indexOf(this) < silentCount) return;
      if (dropFirst) { dropFirst = false; return; }
      const body = new TextEncoder().encode(JSON.stringify({id: "abcd", status: 200, body: "{}"}));
      reply([48, body.length + 3, 0, 1, 97, ...body]);
    }
  }
  const { Client } = runInNewContext(source + "\nLuXianMQTT", {
    WebSocket: Socket, TextEncoder, TextDecoder, AbortController, setTimeout, clearTimeout,
    LuXianCrypto: { randomSeed: () => new Uint8Array(32), toHex: () => "abcd" }
  });
  return { client: new Client("test-room", fast), sockets };
}

for (const fast of [true, false]) {
  test("drop first challenge, reuse request ID and ignore silent broker, fast=" + fast, async () => {
    const { client, sockets } = fixture(fast, true);
    const response = await client.post("/challenge", {}, new AbortController().signal, 3500);
    assert.equal(response.status, 200);
    for (const socket of sockets) {
      assert.deepEqual(socket.sent.map(b => b[0]), [16, 130, 48, 48]);
      assert.deepEqual(socket.sent[2], socket.sent[3]);
      assert.deepEqual(socket.sent[2], sockets[0].sent[2]);
    }
    assert.ok(client.brokers.every(b => b.pending.size === 0));
    client.close();
  });
}
test("cancel during socket startup prevents late publishing", async () => {
  const { client, sockets } = fixture(true);
  const ctrl = new AbortController();
  const pending = client.post("/challenge", {}, ctrl.signal, 2000);
  ctrl.abort();
  await assert.rejects(pending);
  assert.ok(sockets.every(ws => !ws.sent.some(b => b[0] === 48)));
  client.close();
});
test("a fresh subscription recovers two silent sockets without a second pair", async () => {
  const { client, sockets } = fixture(true, false, 2);
  const ctrl = new AbortController();
  const response = await client.post("/challenge", {}, ctrl.signal, 5000);
  assert.equal(response.status, 200);
  assert.equal(sockets.length, 4);
  assert.ok(sockets.slice(0, 2).every(ws => ws.readyState === 3));
  assert.deepEqual(sockets[0].sent[2], sockets[2].sent[2]);
  assert.equal((await client.post("/pair", {}, ctrl.signal, 1000)).status, 200);
  assert.equal(sockets.length, 4);
  client.close();
});

test("lost late ICE upload is resent with the same ID before the retry deadline", async () => {
  const { client, sockets } = fixture(false, true);
  try {
    const result = await client.post("/ice", {Candidates:[{candidate:"new"}]}, new AbortController().signal, 1800);
    assert.equal(result.status, 200);
    for (const s of sockets) {
      assert.equal(s.sent.length, 4);
      assert.deepEqual(s.sent[2], s.sent[3]);
    }
  } finally { client.close(); }
});

test("an answered session can reuse its broker only for the same computer", async () => {
  const { client, sockets } = fixture(true, false, 0);
  const ctrl = new AbortController();
  assert.equal(client.canReuse("test-room"),false);
  await client.post("/challenge", {}, ctrl.signal, 4000);
  ctrl.abort();
  assert.equal(client.canReuse("TEST-room"),true);
  assert.equal(client.canReuse("other"),false);
  await client.post("/challenge", {}, new AbortController().signal, 4000);
  assert.equal(sockets.length,2);
  assert.ok(sockets.every(ws => ws.sent.filter(b => b[0]===16).length === 1));
  client.close();
  assert.equal(client.canReuse("test-room"),false);
});
