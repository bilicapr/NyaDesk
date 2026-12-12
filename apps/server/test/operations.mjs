// Local API call counts only, not Cloudflare billing or network timings.
import assert from "node:assert/strict";
import { timingSafeEqual } from "node:crypto";
import { mock } from "node:test";
import { build } from "esbuild";

const bundle = await build({
  stdin: { contents: 'export {DeviceDO, RelayDO} from "./src/index.ts"; export {DevicePresence} from "./src/device/presence.ts"', resolveDir: process.cwd() },
  format: "esm", bundle: true, write: false,
  plugins: [{ name: "workers", setup(builder) {
    builder.onResolve({ filter: /^cloudflare:workers$/ }, () => ({ path: "workers", namespace: "mock" }));
    builder.onLoad({ filter: /.*/, namespace: "mock" }, () => ({
      contents: "export class DurableObject { constructor(ctx, env) { this.ctx = ctx; this.env = env; } }",
    }));
  } }],
});
const { DeviceDO, RelayDO, DevicePresence } = await import("data:text/javascript;base64," + Buffer.from(bundle.outputFiles[0].contents).toString("base64"));
crypto.subtle.timingSafeEqual = timingSafeEqual;
globalThis.WebSocketRequestResponsePair = class {};
const a = "AAAAAAAAA", b = "BBBBBBBBB", tokenHash = "a".repeat(64);
const counts = { reads: 0, writes: 0, rpc: 0, lists: 0, attachments: 0, sends: 0, getAlarm: 0, setAlarm: 0 };
function socket(attachment) {
  return {
    readyState: WebSocket.OPEN,
    deserializeAttachment() { counts.attachments++; return structuredClone(attachment); },
    serializeAttachment(value) { attachment = structuredClone(value); },
    send() { counts.sends++; },
  };
}
function context(...sockets) {
  const store = new Map([["token_hash", tokenHash]]);
  return {
    storage: {
      kv: {
        get(key) { counts.reads++; return structuredClone(store.get(key)); },
        put(key, value) { counts.writes++; store.set(key, structuredClone(value)); },
      },
      sql: { exec: () => ({ toArray: () => [{ name: "device_id" }] }) },
      async getAlarm() { counts.getAlarm++; return null; },
      async setAlarm() { counts.setAlarm++; },
    },
    setWebSocketAutoResponse() {},
    getWebSockets() { counts.lists++; return sockets.slice(); },
  };
}
const devices = new Map();
const env = { DEVICE_DO: { getByName(id) { counts.rpc++; return devices.get(id); } } };
const [sender] = [a, b].map(deviceId => {
  const ws = socket({ deviceId, sessionId: "1", tokenHash, hello: true });
  devices.set(deviceId, new DeviceDO(context(ws), env));
  return ws;
});
function reset() { for (const key of Object.keys(counts)) counts[key] = 0; }
reset();
const start = Date.now();
mock.timers.enable({ apis: ["Date", "setTimeout"], now: start });
for (let i = 0; i < 1024; i++) {
  if (i) mock.timers.tick(1);
  const candidate = { addr: "127.0.0.1:1234", type: "host", family: "ipv4" };
  await devices.get(a).webSocketMessage(sender, JSON.stringify({ type: "signal", to: b,
    payload: { kind: "candidate", session_id: String(i), candidate } }));
}
mock.timers.tick(1000); // Include the final trailing flush.
const now = Date.now();
assert.equal(counts.sends, 1024);
console.log("1024 signals (1 ms spacing):", { ...counts });
const client = socket({ deviceId: a, peerId: b, role: "client", tokenHash, leaseUntil: now + 60000 });
const host = socket({ deviceId: b, peerId: a, role: "host", tokenHash, leaseUntil: now + 60000 });
const room = new RelayDO(context(client, host), env);
reset();
const packet = new ArrayBuffer(1200);
for (let i = 0; i < 8192; i++) await room.webSocketMessage(client, packet);
assert.equal(counts.sends, 8192);
console.log("8192 packets (one token check window):", counts);
// Rebuild with only the serialized attachments, after the original lease expires.
mock.timers.tick(31000);
await room.webSocketMessage(client, packet);
mock.timers.tick(30000);
const restored = new RelayDO(context(client, host), env);
await restored.webSocketMessage(host, packet);
assert.equal(counts.sends, 8194);
assert.equal(client.deserializeAttachment().leaseUntil, Date.now() + 30000);
assert.equal(host.deserializeAttachment().leaseUntil, Date.now() + 30000);

const { storage: { kv } } = context();
const notifications = [];
const watchers = { getByName: id => ({ receivePresence: (...args) => notifications.push([id, ...args]) }) };
const alarms = { schedule: async () => {} };
const presence = new DevicePresence(kv, watchers, alarms);
presence.track(b);
assert.equal(kv.get("peers")[b], Date.now() + 300000);
mock.timers.tick(500);
presence.track(b);
const expiry = Date.now() + 300000;
mock.timers.tick(1000);
assert.equal(kv.get("peers")[b], expiry);
const resumed = new DevicePresence(kv, watchers, alarms);
mock.timers.tick(298999);
await resumed.sweep(a);
assert.deepEqual(notifications, []);
mock.timers.tick(1);
await resumed.sweep(a);
await resumed.sweep(a);
assert.deepEqual(notifications, [[b, a, false]]);
assert.deepEqual(kv.get("peers"), {});
mock.timers.reset();
console.log("PASS relay lease restoration, presence refresh persistence and single expiry notification");
