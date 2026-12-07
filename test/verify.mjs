import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import http from "node:http";
import https from "node:https";
import { setTimeout as delay } from "node:timers/promises";

const base = new URL(process.env.SIGNAL_URL ?? "http://127.0.0.1:8787");
const socketUrl = new URL("/v1/ws", base);
socketUrl.protocol = base.protocol === "https:" ? "wss:" : "ws:";
const alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const sockets = [];
const acceptedPairingRequests = [];

async function api(path, body, token, ip) {
  const headers = {};
  if (body !== undefined) headers["Content-Type"] = "application/json";
  if (token) headers.Authorization = `Bearer ${token}`;
  // Tests that would otherwise exhaust the shared 30/minute IP quota can pin
  // their own client address; miniflare honours the header for local runs.
  if (ip) headers["CF-Connecting-IP"] = ip;
  const response = await fetch(new URL(path, base), {
    method: body === undefined ? "GET" : "POST", headers,
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(10_000),
  });
  assert.match(response.headers.get("Content-Type") ?? "", /^application\/json\b/);
  return { status: response.status, body: await response.json() };
}

function success(result) {
  assert.equal(result.status, 200, result.body.message);
  return result.body;
}

function failure(result, status, code) {
  assert.equal(result.status, status, result.body.message);
  assert.equal(result.body.code, code);
}

async function identity() {
  const { publicKey, privateKey } = await webcrypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  const bytes = Buffer.from(await webcrypto.subtle.exportKey("raw", publicKey));
  const digest = Buffer.from(await webcrypto.subtle.digest("SHA-256", bytes));
  const bits = [...digest].map((byte) => byte.toString(2).padStart(8, "0")).join("");
  const device_id = Array.from({ length: 9 }, (_, i) => alphabet[Number.parseInt(bits.slice(i * 5, i * 5 + 5), 2)]).join("");
  assert.match(device_id, /^[2-9A-HJ-NP-Z]{9}$/);
  return { privateKey, device_id, pubkey_b64: bytes.toString("base64"), fingerprint: digest.toString("hex") };
}

function begin(device, device_id = device.device_id) {
  return api("/v1/devices/begin", { device_id, pubkey_b64: device.pubkey_b64 });
}

async function completion(device, challenge_b64, name, signingKey = device.privateKey) {
  const message = new TextEncoder().encode(`NyaDesk-register:${device.device_id}:${challenge_b64}`);
  const signature_b64 = Buffer.from(await webcrypto.subtle.sign("Ed25519", signingKey, message)).toString("base64");
  return { device_id: device.device_id, challenge_b64, signature_b64, name, platform: "windows" };
}

async function register(device, name) {
  const started = Date.now();
  const { challenge_b64, expires_at } = success(await begin(device));
  assert.equal(Buffer.from(challenge_b64, "base64").length, 32);
  assert.ok(expires_at >= started + 300_000 && expires_at <= Date.now() + 300_000);
  const proof = await completion(device, challenge_b64, name);
  const result = success(await api("/v1/devices/complete", proof));
  assert.equal(result.device_id, device.device_id);
  assert.equal(typeof result.device_token, "string");
  return { token: result.device_token, proof };
}

function unauthorizedUpgrade(token) {
  return new Promise((resolve, reject) => {
    const client = base.protocol === "https:" ? https : http;
    const headers = {
      Connection: "Upgrade", Upgrade: "websocket", "Sec-WebSocket-Version": "13",
      "Sec-WebSocket-Key": Buffer.from(webcrypto.getRandomValues(new Uint8Array(16))).toString("base64"),
    };
    if (token) headers.Authorization = `Bearer ${token}`;
    const request = client.get(new URL("/v1/ws", base), { headers, signal: AbortSignal.timeout(5000) }, async (response) => {
      try {
        let text = "";
        for await (const chunk of response.setEncoding("utf8")) text += chunk;
        resolve({ status: response.statusCode, body: JSON.parse(text) });
      } catch (error) {
        reject(error);
      }
    });
    request.on("error", reject);
    request.on("upgrade", (_response, socket) => {
      socket.destroy();
      reject(new Error("Unauthorized WebSocket unexpectedly upgraded"));
    });
  });
}

async function connect(token) {
  const ws = new WebSocket(socketUrl, { headers: { Authorization: `Bearer ${token}` } });
  sockets.push(ws);
  const messages = [];
  let wake;
  ws.addEventListener("message", ({ data }) => {
    messages.push(JSON.parse(data));
    wake?.();
  });
  const closed = new Promise((resolve) => ws.addEventListener("close", resolve, { once: true }));
  await new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("WebSocket open timed out")), 5000);
    ws.addEventListener("open", () => {
      clearTimeout(timeout);
      resolve();
    }, { once: true });
    ws.addEventListener("error", () => {
      clearTimeout(timeout);
      reject(new Error("WebSocket upgrade failed"));
    }, { once: true });
  });
  return {
    ws,
    send(value) { ws.send(JSON.stringify(value)); },
    async next(predicate, description) {
      const deadline = Date.now() + 5000;
      for (;;) {
        const index = messages.findIndex(predicate);
        if (index >= 0) return messages.splice(index, 1)[0];
        const remaining = deadline - Date.now();
        if (remaining <= 0) throw new Error(`Timed out waiting for ${description}`);
        await new Promise((resolve) => {
          const timer = setTimeout(resolve, remaining);
          wake = () => { clearTimeout(timer); resolve(); };
        });
        wake = undefined;
      }
    },
    async closeCode() {
      let timer;
      try {
        const event = await Promise.race([closed, new Promise((_, reject) => {
          timer = setTimeout(() => reject(new Error("WebSocket close timed out")), 5000);
        })]);
        return event.code;
      } finally {
        clearTimeout(timer);
      }
    },
  };
}

async function hello(socket, device) {
  socket.send({ type: "hello", proto: 1 });
  assert.deepEqual(await socket.next((message) => message.type === "hello_ok", "hello_ok"), {
    type: "hello_ok", device_id: device.device_id, proto: 1,
  });
}

async function pairingRequest(path, body, token, ip) {
  const sentAt = Date.now();
  const result = await api(path, body, token, ip);
  if ([200, 404, 410].includes(result.status)) acceptedPairingRequests.push(sentAt);
  return result;
}

const create = (token, ip) => pairingRequest("/v1/pairings", {}, token, ip);
const lookup = (token, code, ip) => pairingRequest("/v1/pairings/lookup", { code }, token, ip);
const errorFrom = (socket) => socket.next((message) => message.type === "error", "WebSocket error");
const presenceFrom = (socket, deviceId, online) => socket.next(
  (message) => message.type === "peer_online" && message.device_id === deviceId && message.online === online,
  `peer_online ${online}`,
);

async function verify() {
  const health = success(await api("/v1/health"));
  assert.equal(health.ok, true);
  assert.equal(typeof health.version, "string");
  console.log(`PASS health ${JSON.stringify(health)}`);

  const [deviceA, deviceB] = await Promise.all([identity(), identity()]);
  failure(await begin(deviceA, deviceB.device_id), 400, "AUTH_FAILED");
  const wrong = success(await begin(deviceA));
  const wrongProof = await completion(deviceA, wrong.challenge_b64, "Wrong", deviceB.privateKey);
  failure(await api("/v1/devices/complete", wrongProof), 401, "AUTH_FAILED");
  failure(await api("/v1/devices/complete", await completion(deviceA, wrong.challenge_b64, "Wrong")), 401, "AUTH_FAILED");
  const { token: aToken, proof } = await register(deviceA, "Device A");
  const { token: bToken } = await register(deviceB, "Device B");
  failure(await api("/v1/devices/complete", proof), 401, "AUTH_FAILED");
  console.log("PASS Ed25519 registration, Base32 device IDs, wrong signature and challenge replay");

  failure(await create(), 401, "TOKEN_INVALID");
  failure(await lookup(undefined, "000000"), 401, "TOKEN_INVALID");
  failure(await api("/v1/token/revoke", {}), 401, "TOKEN_INVALID");
  failure(await unauthorizedUpgrade(), 401, "TOKEN_INVALID");
  console.log("PASS Bearer required for pairings, revoke and WebSocket upgrade");

  const first = success(await create(aToken));
  assert.match(first.code, /^\d{6}$/);
  const paired = await Promise.all([lookup(bToken, first.code), lookup(bToken, first.code)]);
  const winner = paired.find((result) => result.status === 200);
  assert.ok(winner, "exactly one concurrent lookup should consume the pairing code");
  assert.deepEqual(winner.body, { device_id: deviceA.device_id, fingerprint: deviceA.fingerprint, online: false });
  failure(paired.find((result) => result !== winner), 404, "PAIR_CODE_INVALID");
  console.log("PASS pairing fingerprint, offline status and atomic consumption (200/404)");

  const a = await connect(aToken);
  let b = await connect(bToken);
  await Promise.all([hello(a, deviceA), hello(b, deviceB)]);
  const onlinePair = success(await create(aToken));
  assert.deepEqual(success(await lookup(bToken, onlinePair.code)), { ...winner.body, online: true });
  a.send({ type: "ping", t: 9123 });
  assert.deepEqual(await a.next((message) => message.type === "pong", "JSON pong"), { type: "pong", t: 9123 });
  b.send({ type: "ping", t: 0 });
  assert.deepEqual(await b.next((message) => message.type === "pong", "automatic pong"), { type: "pong", t: 0 });

  const offer = {
    kind: "offer", session_id: webcrypto.randomUUID(), candidates: [],
    cert_fingerprint: deviceA.fingerprint, password_required: false,
  };
  a.send({ type: "signal", to: deviceB.device_id, payload: offer });
  assert.deepEqual(await b.next((message) => message.type === "signal", "offer"), {
    type: "signal", from: deviceA.device_id, payload: offer,
  });
  const answer = { kind: "answer", session_id: offer.session_id, candidates: [], cert_fingerprint: deviceB.fingerprint };
  b.send({ type: "signal", to: deviceA.device_id, payload: answer });
  assert.deepEqual(await a.next((message) => message.type === "signal", "answer"), {
    type: "signal", from: deviceB.device_id, payload: answer,
  });
  const candidate = {
    kind: "candidate", session_id: offer.session_id, candidate: { addr: "[2001:db8::1]:4433", family: "ipv6", type: "host" },
  };
  a.send({ type: "signal", to: deviceB.device_id, payload: candidate });
  assert.deepEqual(await b.next((message) => message.type === "signal", "candidate"), {
    type: "signal", from: deviceA.device_id, payload: candidate,
  });
  const rejection = { kind: "reject", session_id: offer.session_id, reason: "test" };
  b.send({ type: "signal", to: deviceA.device_id, payload: rejection });
  assert.deepEqual(await a.next((message) => message.type === "signal", "reject"), {
    type: "signal", from: deviceB.device_id, payload: rejection,
  });
  console.log("PASS WebSocket hello, both heartbeats, and offer/answer/candidate/reject relay");

  a.send({ type: "signal", to: "bad-device-id", payload: offer });
  assert.equal((await errorFrom(a)).code, "SIGNAL_REJECTED");
  const bare = await connect(aToken);
  bare.send({ type: "signal", to: deviceB.device_id, payload: offer });
  assert.equal((await errorFrom(bare)).code, "SIGNAL_REJECTED");
  assert.equal(await bare.closeCode(), 1008);
  const prematureHeartbeat = await connect(aToken);
  prematureHeartbeat.send({ type: "ping", t: 0 });
  assert.equal((await errorFrom(prematureHeartbeat)).code, "SIGNAL_REJECTED");
  assert.equal(await prematureHeartbeat.closeCode(), 1008);
  const incompatible = await connect(aToken);
  incompatible.send({ type: "hello", proto: 2 });
  assert.equal((await errorFrom(incompatible)).code, "PROTO_UNSUPPORTED");
  assert.equal(await incompatible.closeCode(), 1008);
  const invalid = await connect(aToken);
  await hello(invalid, deviceA);
  invalid.ws.send("{malformed JSON");
  assert.equal((await errorFrom(invalid)).code, "SIGNAL_REJECTED");
  assert.equal(await invalid.closeCode(), 1007);
  const oversized = await connect(aToken);
  await hello(oversized, deviceA);
  oversized.send({ type: "ping", padding: "猫".repeat(22_000), t: 0 });
  assert.equal((await errorFrom(oversized)).code, "SIGNAL_REJECTED");
  assert.equal(await oversized.closeCode(), 1009);
  console.log("PASS invalid destination, missing hello, protocol mismatch, invalid JSON and 64 KiB byte limit");

  b.ws.close(1000, "test disconnect");
  assert.equal(await b.closeCode(), 1000);
  await presenceFrom(a, deviceB.device_id, false);
  a.send({ type: "signal", to: deviceB.device_id, payload: offer });
  assert.equal((await errorFrom(a)).code, "DEVICE_OFFLINE");
  b = await connect(bToken);
  await hello(b, deviceB);
  await presenceFrom(a, deviceB.device_id, true);
  console.log("PASS peer_online offline/online transitions and DEVICE_OFFLINE");

  assert.deepEqual(success(await api("/v1/token/revoke", {}, bToken)), { ok: true });
  assert.equal(await b.closeCode(), 1008);
  await presenceFrom(a, deviceB.device_id, false);
  failure(await unauthorizedUpgrade(bToken), 401, "TOKEN_INVALID");
  failure(await create(bToken), 401, "TOKEN_INVALID");
  console.log("PASS revoked token closes existing WebSocket and new upgrade returns 401");

  const beforeExpiry = Date.now();
  const expiring = success(await create(aToken));
  assert.ok(expiring.expires_at > beforeExpiry && expiring.expires_at <= Date.now() + 300_000);
  const wait = expiring.expires_at - Date.now() + 75;
  if (wait > 1000) console.log(`Waiting ${Math.ceil(wait / 1000)}s for pairing expiry`);
  await delay(Math.max(wait, 0));
  failure(await lookup(aToken, expiring.code), 410, "PAIR_CODE_EXPIRED");
  failure(await lookup(aToken, expiring.code), 404, "PAIR_CODE_INVALID");
  console.log("PASS expired pairing code returns 410 once, then 404");

  const rateTokens = [];
  for (let i = 0; i < 3; i++) rateTokens.push((await register(await identity(), `Rate ${i}`)).token);
  for (let i = 0; i < 10; i++) success(await create(rateTokens[0]));
  failure(await create(rateTokens[0]), 429, "RATE_LIMITED");
  for (let i = 0; i < 10; i++) success(await create(rateTokens[1]));
  const available = 30 - acceptedPairingRequests.filter((time) => time > Date.now() - 60_000).length;
  assert.ok(available >= 0 && available < 10);
  for (let i = 0; i < available; i++) success(await create(rateTokens[2]));
  failure(await create(rateTokens[2]), 429, "RATE_LIMITED");
  console.log("PASS sliding rate limits (device 10/minute, IP 30/minute)");

  // Custom codes live longer than the five-minute default and stay usable for
  // every lookup until they expire. These run on their own client address so
  // they do not consume the shared IP quota the rate-limit test just filled.
  const customIp = "198.51.100.42";
  const customIdentity = await identity();
  const customDevice = await register(customIdentity, "Custom");
  const customCode = String(400000 + Math.floor(Math.random() * 100000));
  const custom = success(await pairingRequest("/v1/pairings", { code: customCode, ttl_ms: 3_600_000 }, customDevice.token, customIp));
  assert.equal(custom.code, customCode);
  assert.ok(custom.expires_at > Date.now() + 3_000_000, "custom code should outlive the five-minute default");
  assert.equal(success(await lookup(aToken, customCode, customIp)).device_id, customIdentity.device_id);
  assert.equal(success(await lookup(aToken, customCode, customIp)).device_id, customIdentity.device_id);
  console.log("PASS custom pairing code survives repeat lookups with a long TTL");

  // Renewing keeps the same one-time code alive and never resurrects a code a
  // successful pairing already consumed.
  const renewBase = success(await pairingRequest("/v1/pairings", { ttl_ms: 120_000 }, customDevice.token, customIp));
  const renewed = success(await pairingRequest("/v1/pairings", { code: renewBase.code, ttl_ms: 120_000, renew: true }, customDevice.token, customIp));
  assert.equal(renewed.code, renewBase.code);
  assert.ok(renewed.expires_at >= renewBase.expires_at);
  assert.equal(success(await lookup(aToken, renewBase.code, customIp)).device_id, customIdentity.device_id);
  failure(await pairingRequest("/v1/pairings", { code: renewBase.code, renew: true }, customDevice.token, customIp), 404, "PAIR_CODE_INVALID");
  console.log("PASS renew extends the same code but refuses to resurrect a consumed one");

  // TTLs are clamped into the range the refresh policy can actually use.
  const clampedLow = success(await pairingRequest("/v1/pairings", { ttl_ms: 1 }, customDevice.token, customIp));
  assert.ok(clampedLow.expires_at - Date.now() >= 55_000, "tiny ttl should clamp up to one minute");
  const clampedHigh = success(await pairingRequest("/v1/pairings", { ttl_ms: 30 * 24 * 60 * 60_000 }, customDevice.token, customIp));
  assert.ok(clampedHigh.expires_at - Date.now() <= 24 * 60 * 60_000 + 6 * 60_000, "huge ttl should clamp to a day");
  console.log("PASS pairing TTL clamps to [1 minute, 24 hours]");
}

try {
  await verify();
  console.log("PASS all NyaDesk signaling checks");
} finally {
  for (const ws of sockets) {
    if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) ws.close();
  }
}
