import assert from "node:assert/strict";
import { once } from "node:events";
import { identity, register } from "./support/devices.mjs";
import { base, webSocketUrl } from "./support/http.mjs";

assert.equal(base.hostname, "127.0.0.1", "Benchmark only runs against loopback");
const sockets = [];
const event = async (ws, type) => (await once(ws, type, { signal: AbortSignal.timeout(10000) }))[0];
async function connect(device, path = "/v1/ws") {
  const ws = new WebSocket(webSocketUrl(path), { headers: { Authorization: "Bearer " + device.token } });
  sockets.push(ws);
  ws.binaryType = "arraybuffer";
  await event(ws, "open");
  if (path === "/v1/ws") {
    ws.send(JSON.stringify({ type: "hello", proto: 1 }));
    assert.equal(JSON.parse((await event(ws, "message")).data).type, "hello_ok");
  }
  return ws;
}

async function device(name) {
  const id = await identity();
  const { token } = await register(id, name);
  return { id: id.device_id, token };
}

function signal(to, kind, i) {
  const payload = { kind, session_id: String(i) };
  if (kind === "candidate") payload.candidate = { addr: "127.0.0.1:1234", type: "host", family: "ipv4" };
  else Object.assign(payload, { candidates: [], cert_fingerprint: "a".repeat(64), password_required: false });
  return JSON.stringify({ type: "signal", to, payload });
}

async function latency(a, b, count) {
  const times = [];
  for (let i = 0; i < count; i++) {
    const start = performance.now();
    a.ws.send(signal(b.id, "offer", i));
    const offer = JSON.parse((await event(b.ws, "message")).data);
    assert.equal(offer.payload.kind, "offer");
    b.ws.send(signal(offer.from, "answer", offer.payload.session_id));
    const answer = JSON.parse((await event(a.ws, "message")).data);
    times.push(performance.now() - start);
    assert.equal(answer.payload.kind, "answer");
    assert.equal(answer.payload.session_id, String(i));
  }
  return times.sort((x, y) => x - y);
}

// Bound the send queue and count only frames observed by the other endpoint.
async function rate(sender, receiver, frames, batch, sequence) {
  const start = performance.now();
  for (let offset = 0; offset < frames.length; offset += batch) {
    const done = Promise.withResolvers();
    const timeout = setTimeout(() => done.reject(new Error("Incomplete batch")), 10000);
    const seen = new Set();
    receiver.onmessage = ({ data }) => {
      try {
        const i = sequence(data);
        assert.ok(i >= offset && i < offset + batch && !seen.has(i));
        seen.add(i);
        if (seen.size === batch) done.resolve();
      } catch (err) { done.reject(err); }
    };
    try {
      for (let i = offset; i < offset + batch; i++) sender.send(frames[i]);
      await done.promise;
    } finally {
      clearTimeout(timeout);
      receiver.onmessage = null;
    }
  }
  return frames.length * 1000 / (performance.now() - start);
}

const packets = Array.from({ length: 8192 }, (_, i) => {
  const packet = Buffer.alloc(1200);
  packet.writeUInt32BE(i);
  return packet;
});

async function pair(withSignals) {
  const [a, b] = await Promise.all([device("bench A"), device("bench B")]);
  if (withSignals) {
    a.ws = await connect(a);
    b.ws = await connect(b);
  }
  const client = await connect(a, "/v1/relay?session_id=123&role=client&peer=" + b.id);
  const host = await connect(b, "/v1/relay?session_id=123&role=host&peer=" + a.id);
  return { a, b, client, host };
}

async function relayMbps({ client, host }) {
  const packetsPerSec = await rate(client, host, packets, 128, (data) => {
    assert.equal(data.byteLength, 1200);
    return new DataView(data).getUint32(0);
  });
  return packetsPerSec * 1200 * 8 / 1e6;
}

async function benchmark() {
  const endpoints = await pair(true);
  const { a, b } = endpoints;
  const signals = Array.from({ length: 1024 }, (_, i) => signal(b.id, "candidate", i));
  const results = [];
  for (let round = 0; round <= 5; round++) {
    const times = await latency(a, b, 100);
    const signalsPerSec = await rate(a.ws, b.ws, signals, 32, (data) => Number(JSON.parse(data).payload.session_id));
    const mbps = await relayMbps(endpoints);
    if (round) results.push({ signalsPerSec, p50ms: times[49], p95ms: times[94], relayMbps: mbps });
  }
  return results;
}

async function compareRelay(reference) {
  const other = new URL(reference);
  assert.equal(other.hostname, "127.0.0.1");
  assert.notEqual(other.origin, base.origin);
  const after = await pair(false);
  base.href = other.href;
  const before = await pair(false);
  const results = [];
  for (let round = 0; round <= 6; round++) {
    const row = {};
    const order = round % 2 ? ["before", "after"] : ["after", "before"];
    for (const key of order) row[key] = await relayMbps(key === "before" ? before : after);
    if (round) results.push(row);
  }
  return results;
}

function median(values) {
  values.sort((x, y) => x - y);
  return (values[Math.floor((values.length - 1) / 2)] + values[Math.floor(values.length / 2)]) / 2;
}

try {
  const reference = process.env.RELAY_BASELINE_URL;
  const results = reference ? await compareRelay(reference) : await benchmark();
  console.table(results);
  console.log("Median:", Object.fromEntries(Object.keys(results[0]).map(key => [key, median(results.map(r => r[key]))])));
} finally {
  for (const ws of sockets) ws.close();
}
