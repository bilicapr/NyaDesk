import assert from "node:assert/strict";
import { randomBytes, webcrypto } from "node:crypto";
import { api, failure, rejectedUpgrade, success, webSocketUrl } from "./support/http.mjs";
import { identity, begin, completion, register } from "./support/devices.mjs";

const create = (token, ip) => api("/v1/pairings", {}, token, ip);
const lookup = (token, code, ip) => api("/v1/pairings/lookup", { code }, token, ip);

/** A WebSocket client that records every JSON message for assertions. */
function rawSocket(path, token) {
  const ws = new WebSocket(webSocketUrl(path), { headers: { Authorization: `Bearer ${token}` } });
  const messages = [];
  let wake;
  ws.addEventListener("message", ({ data }) => {
    messages.push(typeof data === "string" ? JSON.parse(data) : data);
    wake?.();
  });
  const opened = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("WebSocket open timed out")), 5000);
    ws.addEventListener("open", () => { clearTimeout(timer); resolve(); }, { once: true });
    ws.addEventListener("error", () => { clearTimeout(timer); reject(new Error("WebSocket upgrade failed")); }, { once: true });
  });
  return {
    ws, messages,
    async open() { await opened; return this; },
    async next(predicate, description, timeout = 10_000) {
      const deadline = Date.now() + timeout;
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
    close() { if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) ws.close(); },
  };
}

async function connectDevice(token) {
  const socket = await rawSocket("/v1/ws", token).open();
  socket.ws.send(JSON.stringify({ type: "hello", proto: 1 }));
  await socket.next((message) => message.type === "hello_ok", "hello_ok");
  return socket;
}

function openRelay(path, token) {
  const ws = new WebSocket(webSocketUrl(path), { headers: { Authorization: `Bearer ${token}` } });
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("relay open timed out")), 5000);
    ws.addEventListener("open", () => { clearTimeout(timer); resolve(ws); }, { once: true });
    ws.addEventListener("error", () => { clearTimeout(timer); reject(new Error("relay upgrade failed")); }, { once: true });
  });
}

async function verifyCustomRenewalQuota() {
  const device = await register(await identity(), "Renew quota");
  const ip = "203.0.113.110";
  const suffix = String(Math.floor(Math.random() * 10_000)).padStart(4, "0");
  const codes = Array.from({ length: 8 }, (_, i) => `r${i}${suffix}`);
  for (const code of codes) {
    success(await api("/v1/pairings", { code, ttl_ms: 3_600_000 }, device.token, ip));
  }
  // Renewing a code the device already owns is allowed while it holds the
  // maximum of eight active custom codes...
  const renewed = success(await api("/v1/pairings", { code: codes[0], ttl_ms: 3_600_000, renew: true }, device.token, ip));
  assert.equal(renewed.code, codes[0]);
  // ...but the renewal path no longer skips the quota: minting a ninth code is
  // still refused, and an existing row cannot be used to grow the namespace.
  const refused = await api("/v1/pairings", { code: `r8${suffix}`, ttl_ms: 3_600_000 }, device.token, ip);
  failure(refused, 429, "RATE_LIMITED");
  assert.match(refused.body.message, /capacity reached/i);
  console.log("PASS custom-code renewal is quota-checked and does not need a free slot");
}

async function verifyPairingSourceQuota() {
  // 30 pairing requests a minute per trusted source address, shared across
  // devices behind that address. A fourth device from the same address is
  // refused even though its own device bucket is empty.
  const sharedIp = "198.51.100.77";
  for (let i = 0; i < 3; i++) {
    const { token } = await register(await identity(), `Source quota ${i}`);
    for (let j = 0; j < 10; j++) success(await create(token, sharedIp));
  }
  const fourth = (await register(await identity(), "Source quota fourth")).token;
  const blocked = await create(fourth, sharedIp);
  failure(blocked, 429, "RATE_LIMITED");
  success(await create(fourth)); // another address (none) is unaffected
  console.log("PASS pairing has a per-source 30/minute quota shared across devices");

  // Failed guesses start a per-device backoff at the eighth miss. The ninth
  // request is refused with RATE_LIMITED even before the 10/minute bucket.
  const backoffDevice = (await register(await identity(), "Backoff device")).token;
  for (let i = 0; i < 8; i++) {
    failure(await lookup(backoffDevice, "zzzzzz", "198.51.100.79"), 404, "PAIR_CODE_INVALID");
  }
  failure(await lookup(backoffDevice, "zzzzzz", "198.51.100.79"), 429, "RATE_LIMITED");
  // A different device and address is not collateral damage.
  const clean = (await register(await identity(), "Backoff clean")).token;
  failure(await lookup(clean, "zzzzzz", "198.51.100.81"), 404, "PAIR_CODE_INVALID");
  console.log("PASS failed pairing guesses trigger a per-device exponential backoff");

  // The source-wide failure streak backs off every device using that address:
  // 20 misses spread over three devices (seven each, below the device
  // threshold) lock out a fresh fourth device from the same address.
  const sourceIp = "198.51.100.82";
  const sourceDevices = [];
  for (let i = 0; i < 3; i++) sourceDevices.push((await register(await identity(), `Source backoff ${i}`)).token);
  for (const [index, token] of sourceDevices.entries()) {
    for (let i = 0; i < (index < 2 ? 7 : 6); i++) {
      failure(await lookup(token, "zzzzzz", sourceIp), 404, "PAIR_CODE_INVALID");
    }
  }
  const fresh = (await register(await identity(), "Source backoff fresh")).token;
  failure(await lookup(fresh, "zzzzzz", sourceIp), 429, "RATE_LIMITED");
  console.log("PASS failed pairing guesses trigger a per-source exponential backoff");
}

async function verifyRegistrationQuota() {
  // Registration is unauthenticated: 20 begins a minute per trusted address.
  const beginIp = "198.51.100.90";
  const device = await identity();
  let lastChallenge;
  for (let i = 0; i < 20; i++) lastChallenge = success(await begin(device, device.device_id, beginIp));
  const blocked = await begin(device, device.device_id, beginIp);
  failure(blocked, 429, "RATE_LIMITED");
  assert.match(blocked.body.message, /registration/i);
  // complete has its own per-address bucket, so the challenge just minted can
  // still be redeemed from the same address.
  const proof = await completion(device, lastChallenge.challenge_b64, "Address limited");
  success(await api("/v1/devices/complete", proof, undefined, beginIp));
  console.log("PASS device registration begin has a per-source 20/minute quota");

  // Ten rejected completions from one address engage its backoff; an eleventh
  // request is refused before the challenge is even examined.
  const failIp = "198.51.100.91";
  const failing = await identity();
  success(await begin(failing, failing.device_id, failIp));
  for (let i = 0; i < 10; i++) {
    const bogus = randomBytes(32).toString("base64");
    failure(await api("/v1/devices/complete", await completion(failing, bogus, "Bogus"), undefined, failIp), 401, "AUTH_FAILED");
  }
  const bogus = randomBytes(32).toString("base64");
  failure(await api("/v1/devices/complete", await completion(failing, bogus, "Bogus"), undefined, failIp), 429, "RATE_LIMITED");
  // A different address registers normally, so the backoff is address-scoped.
  const clean = await identity();
  const challenge = success(await begin(clean, clean.device_id, "198.51.100.92"));
  success(await api("/v1/devices/complete", await completion(clean, challenge.challenge_b64, "Clean address"), undefined, "198.51.100.92"));
  console.log("PASS rejected registration completions trigger a per-source exponential backoff");
}

async function verifySignalLimits() {
  const deviceA = await identity();
  const deviceB = await identity();
  const deviceC = await identity();
  const { token: aToken } = await register(deviceA, "Signal A");
  const { token: bToken } = await register(deviceB, "Signal B");
  const { token: cToken } = await register(deviceC, "Signal C");
  const a = await connectDevice(aToken);
  const b = await connectDevice(bToken);
  const c = await connectDevice(cToken);
  try {
    const sessionId = webcrypto.randomUUID();
    const offer = (overrides = {}) => ({
      kind: "offer", session_id: sessionId, candidates: [], cert_fingerprint: deviceA.fingerprint,
      password_required: false, ...overrides,
    });
    const invalidPayloads = [
      offer({ session_id: "s".repeat(129) }),
      offer({ session_id: "has space" }),
      offer({ cert_fingerprint: "f".repeat(129) }),
      offer({ candidates: Array.from({ length: 33 }, (_, i) => ({ addr: `10.0.0.1:${1000 + i}`, family: "ipv4", type: "host" })) }),
      { kind: "candidate", session_id: sessionId, candidate: { addr: "a".repeat(65), family: "ipv4", type: "host" } },
      { kind: "reject", session_id: sessionId, reason: "r".repeat(257) },
    ];
    for (const payload of invalidPayloads) {
      a.ws.send(JSON.stringify({ type: "signal", to: deviceB.device_id, payload }));
      assert.equal((await a.next((message) => message.type === "error", "invalid payload error")).code, "SIGNAL_REJECTED");
    }
    // Unknown frame types are dropped without a reply and without touching KV.
    a.ws.send(JSON.stringify({ type: "mystery-type", padding: "x".repeat(1000) }));
    a.ws.send(JSON.stringify({ type: "ping", t: 7 }));
    assert.deepEqual(await a.next(() => true, "pong after unknown type"), { type: "pong", t: 7 });

    const candidate = (id = sessionId) => ({
      kind: "candidate", session_id: id, candidate: { addr: "[2001:db8::1]:4433", family: "ipv6", type: "host" },
    });
    a.ws.send(JSON.stringify({ type: "signal", to: deviceB.device_id, payload: candidate() }));
    assert.equal((await b.next((message) => message.type === "signal", "valid signal")).from, deviceA.device_id);

    // 300 signals a minute from one device: the probe above was the first, so
    // the remaining 299 reach the target and the 301st is refused with
    // RATE_LIMITED while the socket stays open. The target's receive budget
    // (300) is filled at the same time.
    const burst = Array.from({ length: 299 }, (_, i) => ({
      kind: "candidate", session_id: sessionId, candidate: { addr: `10.0.0.2:${2000 + i}`, family: "ipv4", type: "host" },
    }));
    for (const payload of burst) a.ws.send(JSON.stringify({ type: "signal", to: deviceB.device_id, payload }));
    for (let i = 0; i < burst.length; i++) {
      const message = await b.next((entry) => entry.type === "signal", `burst signal ${i}`, 20_000);
      assert.equal(message.payload.candidate.addr, burst[i].candidate.addr);
    }
    a.ws.send(JSON.stringify({ type: "signal", to: deviceB.device_id, payload: candidate() }));
    assert.equal((await a.next((message) => message.type === "error", "send limit")).code, "RATE_LIMITED");
    assert.equal(a.ws.readyState, WebSocket.OPEN, "rate limiting must not close the sender's socket");

    // B can still send (its send budget is untouched) and A can still receive.
    b.ws.send(JSON.stringify({ type: "signal", to: deviceA.device_id, payload: candidate() }));
    assert.equal((await a.next((message) => message.type === "signal", "b to a")).from, deviceB.device_id);

    // B already received 300 signals this minute, so a third device's signal
    // is refused at the receiver's budget; C is told RATE_LIMITED, not offline.
    c.ws.send(JSON.stringify({ type: "signal", to: deviceB.device_id, payload: candidate() }));
    assert.equal((await c.next((message) => message.type === "error", "receive limit")).code, "RATE_LIMITED");
  } finally {
    a.close(); b.close(); c.close();
  }
  console.log("PASS signal field bounds, unknown-frame drop, and 300/minute send and receive budgets");
}

async function verifyPresenceEviction() {
  const target = await identity();
  const { token: targetToken } = await register(target, "Presence target");
  const targetSocket = await connectDevice(targetToken);
  const watchers = [];
  try {
    const payload = { kind: "reject", session_id: webcrypto.randomUUID(), reason: "hello" };
    for (let i = 0; i < 33; i++) {
      const watcher = await identity();
      const { token } = await register(watcher, `Presence watcher ${i}`);
      const socket = await connectDevice(token);
      watchers.push(socket);
      socket.ws.send(JSON.stringify({ type: "signal", to: target.device_id, payload }));
      await targetSocket.next((message) => message.type === "signal", `watcher ${i} signal`);
    }
    // The 33rd subscriber needed the 32-slot table and evicted the oldest one.
    // That peer must be told this device is offline, not silently dropped.
    const notice = await watchers[0].next(
      (message) => message.type === "peer_online" && message.device_id === target.device_id && message.online === false,
      "eviction offline notice",
    );
    assert.equal(notice.online, false);
    assert.equal(watchers[1].messages.some(
      (message) => message.type === "peer_online" && message.device_id === target.device_id && message.online === false,
    ), false, "only the evicted peer is told offline");
  } finally {
    for (const socket of watchers) socket.close();
    targetSocket.close();
  }
  console.log("PASS presence table eviction sends peer_online=false to the evicted peer");
}

async function verifyRelayQuota() {
  const relayPath = (sessionId, role, peer) =>
    `/v1/relay?${new URLSearchParams({ session_id: sessionId, role, peer })}`;

  // 30 join attempts a minute per device; the 31st is refused before the room.
  {
    const a = await identity();
    const b = await identity();
    const { token: aToken } = await register(a, "Relay join quota a");
    const { token: bToken } = await register(b, "Relay join quota b");
    const path = relayPath("12345678901234567890", "client", b.device_id);
    for (let i = 0; i < 30; i++) {
      const ws = await openRelay(path, aToken);
      ws.close();
    }
    failure(await rejectedUpgrade(path, aToken), 429, "RATE_LIMITED");
    // The peer's own join budget is separate and still available.
    const host = await openRelay(relayPath("12345678901234567890", "host", a.device_id), bToken);
    host.close();
  }
  console.log("PASS relay join attempts are limited to 30/minute per device");

  // 16 active rooms per device: the 17th distinct session ID is refused.
  {
    const c = await identity();
    const d = await identity();
    const { token: cToken } = await register(c, "Relay rooms c");
    const { token: dToken } = await register(d, "Relay rooms d");
    for (let i = 0; i < 16; i++) {
      const ws = await openRelay(relayPath(String(1000 + i), "client", d.device_id), cToken);
      ws.close();
    }
    failure(await rejectedUpgrade(relayPath("1016", "client", d.device_id), cToken), 429, "RATE_LIMITED");
    // Joining a room that is already reserved does not need a new slot, and the
    // peer's quota is independent of the device that opened the room.
    const host = await openRelay(relayPath("1000", "host", c.device_id), dToken);
    host.close();
  }
  console.log("PASS relay rooms are capped at 16 active rooms per device");
}

/**
 * Last section: exhausts the global registration budget (300 writes/minute
 * shared by begin and complete). Run the suite against fresh local state; a
 * second run within the same minute waits for the window to drain.
 */
async function verifyRegistrationGlobalBudget() {
  let attempts = 0;
  for (;;) {
    const device = await identity();
    const result = await begin(device);
    attempts++;
    if (result.status === 429) {
      failure(result, 429, "RATE_LIMITED");
      assert.match(result.body.message, /registration/i);
      break;
    }
    success(result);
    if (attempts > 500) throw new Error("registration global budget never applied");
  }
  console.log(`PASS unauthenticated registration has a shared global budget (refused after ${attempts} requests)`);
}

export async function verifyLimits() {
  await verifyCustomRenewalQuota();
  await verifyPairingSourceQuota();
  await verifyRegistrationQuota();
  await verifySignalLimits();
  await verifyPresenceEviction();
  await verifyRelayQuota();
  await verifyRegistrationGlobalBudget();
}
