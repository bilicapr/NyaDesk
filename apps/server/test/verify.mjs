import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import { api, failure, rejectedUpgrade, success, webSocketUrl } from "./support/http.mjs";
import { verifyHttp } from "./verify_http.mjs";
import { verifyRelay } from "./verify_relay.mjs";

const socketUrl = webSocketUrl("/v1/ws");
const alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const sockets = [];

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
  return api(path, body, token, ip);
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

  await verifyHttp();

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
  failure(await rejectedUpgrade("/v1/ws"), 401, "TOKEN_INVALID");
  console.log("PASS Bearer required for pairings, revoke and WebSocket upgrade");

  await verifyRelay({ deviceA, deviceB, aToken, bToken, identity, register });

  const first = success(await create(aToken));
  assert.match(first.code, /^\d{6}$/);
  // Five concurrent lookups race for one one-time code. The handler reads the
  // device status first and only the request that still sees the unchanged
  // record may consume it, so exactly one caller gets paired.
  const paired = await Promise.all(Array.from({ length: 5 }, () => lookup(bToken, first.code)));
  const winners = paired.filter((result) => result.status === 200);
  assert.equal(winners.length, 1, "exactly one concurrent lookup should consume the pairing code");
  const winner = winners[0];
  assert.deepEqual(winner.body, { device_id: deviceA.device_id, fingerprint: deviceA.fingerprint, online: false });
  for (const loser of paired.filter((result) => result !== winner)) failure(loser, 404, "PAIR_CODE_INVALID");
  // Losing the race means the winner deleted the row: a retry must not pair again.
  failure(await lookup(bToken, first.code), 404, "PAIR_CODE_INVALID");
  console.log("PASS pairing fingerprint, offline status and conditional single-winner consumption (200/404)");

  // Registration retries must not lock a device out of its own pending
  // challenge quota; the oldest challenge of the same key is evicted instead.
  const flooder = await identity();
  let lastChallenge;
  for (let i = 0; i < 40; i++) lastChallenge = success(await begin(flooder));
  const flooded = success(await api("/v1/devices/complete", await completion(flooder, lastChallenge.challenge_b64, "Flooded")));
  assert.equal(flooded.device_id, flooder.device_id);
  failure(await api("/v1/devices/complete", await completion(flooder, lastChallenge.challenge_b64, "Flooded")), 401, "AUTH_FAILED");
  console.log("PASS begin retries evict the same key's oldest challenge instead of locking it out");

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
  failure(await rejectedUpgrade("/v1/ws", bToken), 401, "TOKEN_INVALID");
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

  // Quotas are per device. A client-supplied address header is not trusted by
  // default (a direct caller can forge it; see TRUSTED_CLIENT_IP_HEADER), so
  // rotating it must not hand out a fresh quota.
  const rateTokens = [];
  for (let i = 0; i < 2; i++) rateTokens.push((await register(await identity(), `Rate ${i}`)).token);
  for (let i = 0; i < 10; i++) success(await create(rateTokens[0]));
  failure(await create(rateTokens[0]), 429, "RATE_LIMITED");
  failure(await lookup(rateTokens[0], "invalid"), 429, "RATE_LIMITED");
  failure(await create(rateTokens[0], "203.0.113.7"), 429, "RATE_LIMITED");
  for (let i = 0; i < 10; i++) success(await create(rateTokens[1]));
  failure(await create(rateTokens[1]), 429, "RATE_LIMITED");
  console.log("PASS pairing quota is per device (10/minute) and a forged address header cannot extend it");

  // Custom codes live longer than the five-minute default and stay usable for
  // every lookup until they expire. They use their own devices, so the per-device
  // quota the rate-limit test just filled does not apply to them.
  const customIp = "198.51.100.42";
  const customIdentity = await identity();
  const customDevice = await register(customIdentity, "Custom");
  const customReader = await register(await identity(), "Custom code reader");
  const suffix = String(Math.floor(Math.random() * 10_000)).padStart(4, "0");
  const customCode = `aB${suffix}`;
  const custom = success(await pairingRequest("/v1/pairings", { code: customCode, ttl_ms: 3_600_000 }, customDevice.token, customIp));
  assert.equal(custom.code, customCode);
  assert.ok(custom.expires_at > Date.now() + 3_000_000, "custom code should outlive the five-minute default");
  assert.equal(success(await lookup(customReader.token, customCode, customIp)).device_id, customIdentity.device_id);
  assert.equal(success(await lookup(customReader.token, customCode, customIp)).device_id, customIdentity.device_id);
  failure(await lookup(customReader.token, `ab${suffix}`, customIp), 404, "PAIR_CODE_INVALID");
  const upperCode = `Ab${suffix}`;
  assert.equal(success(await pairingRequest("/v1/pairings", { code: upperCode }, customDevice.token, customIp)).code, upperCode);
  const digitFirst = `2a${suffix}`;
  assert.equal(success(await pairingRequest("/v1/pairings", { code: digitFirst }, customDevice.token, customIp)).code, digitFirst);
  assert.equal(success(await lookup(customReader.token, upperCode, customIp)).device_id, customIdentity.device_id);
  assert.equal(success(await lookup(customReader.token, digitFirst, customIp)).device_id, customIdentity.device_id);
  console.log("PASS reusable custom pairing codes preserve case in both letter and numeric shards");

  // Renewing keeps the same one-time code alive and never resurrects a code a
  // successful pairing already consumed.
  const renewBase = success(await pairingRequest("/v1/pairings", { ttl_ms: 120_000 }, customDevice.token, customIp));
  const renewed = success(await pairingRequest("/v1/pairings", { code: renewBase.code, ttl_ms: 120_000, renew: true }, customDevice.token, customIp));
  assert.equal(renewed.code, renewBase.code);
  assert.ok(renewed.expires_at >= renewBase.expires_at);
  assert.equal(success(await lookup(aToken, renewBase.code, customIp)).device_id, customIdentity.device_id);
  failure(await pairingRequest("/v1/pairings", { code: renewBase.code, renew: true }, customDevice.token, customIp), 410, "PAIR_CODE_EXPIRED");
  console.log("PASS renew extends the same code but refuses to resurrect a consumed one");

  // A consumed one-time code keeps a refusing tombstone: neither a plain
  // re-creation nor a renewal can bring the same string back (S-N10).
  const burnIdentity = await identity();
  const burnDevice = await register(burnIdentity, "Consumed code owner");
  const burnReader = await register(await identity(), "Consumed code reader");
  const burn = success(await pairingRequest("/v1/pairings", {}, burnDevice.token, customIp));
  assert.equal(success(await lookup(burnReader.token, burn.code, customIp)).device_id, burnIdentity.device_id);
  failure(await pairingRequest("/v1/pairings", { code: burn.code }, burnDevice.token, customIp), 410, "PAIR_CODE_EXPIRED");
  failure(await pairingRequest("/v1/pairings", { code: burn.code, renew: true }, burnDevice.token, customIp), 410, "PAIR_CODE_EXPIRED");
  console.log("PASS a consumed one-time code cannot be re-created or renewed");

  // Custom codes share the generated namespace, so one device may only hold a
  // bounded number of them; the generated path keeps working (S-N2).
  const quotaIdentity = await identity();
  const quotaDevice = await register(quotaIdentity, "Custom quota");
  const quotaSuffix = String(Math.floor(Math.random() * 10_000)).padStart(4, "0");
  for (let i = 0; i < 8; i++) {
    success(await pairingRequest("/v1/pairings", { code: `q${i}${quotaSuffix}`, ttl_ms: 3_600_000 }, quotaDevice.token, "203.0.113.90"));
  }
  failure(await pairingRequest("/v1/pairings", { code: `q8${quotaSuffix}`, ttl_ms: 3_600_000 }, quotaDevice.token, "203.0.113.90"), 429, "RATE_LIMITED");
  assert.match(success(await pairingRequest("/v1/pairings", {}, quotaDevice.token, "203.0.113.90")).code, /^\d{6}$/);
  console.log("PASS per-device custom-code quota returns 429 while generated codes still work");

  // TTLs are clamped into the range the refresh policy can actually use.
  const clampedLow = success(await pairingRequest("/v1/pairings", { ttl_ms: 1 }, customDevice.token, customIp));
  assert.ok(clampedLow.expires_at - Date.now() >= 55_000, "tiny ttl should clamp up to one minute");
  const clampedHigh = success(await pairingRequest("/v1/pairings", { ttl_ms: 30 * 24 * 60 * 60_000 }, customDevice.token, customIp));
  assert.ok(clampedHigh.expires_at - Date.now() <= 24 * 60 * 60_000 + 6 * 60_000, "huge ttl should clamp to a day");
  console.log("PASS pairing TTL clamps to [1 minute, 24 hours + grace]");

  const invalidIp = "198.51.100.43";
  const invalidDevice = await register(await identity(), "Invalid custom options");
  const invalidReader = await register(await identity(), "Invalid code reader");
  const customRequest = (body) => pairingRequest("/v1/pairings", body, invalidDevice.token, invalidIp);
  failure(await customRequest({ code: "abc" }), 400, "PAIR_CODE_INVALID");
  for (const code of ["ab-cd1", "Ａb1234", "aB1234\n", "abcdef7"]) {
    failure(await pairingRequest("/v1/pairings", { code }, invalidDevice.token, invalidIp), 400, "PAIR_CODE_INVALID");
    failure(await lookup(invalidReader.token, code, invalidIp), 404, "PAIR_CODE_INVALID");
  }
  failure(await customRequest({ ttl_ms: "120000" }), 400, "SIGNAL_REJECTED");
  failure(await customRequest({ renew: "true" }), 400, "SIGNAL_REJECTED");
  failure(await customRequest({ renew: true }), 400, "PAIR_CODE_INVALID");
  console.log("PASS malformed custom pairing options are rejected");
}

try {
  await verify();
  console.log("PASS all NyaDesk signaling checks");
} finally {
  for (const ws of sockets) {
    if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) ws.close();
  }
}
