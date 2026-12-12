import assert from "node:assert/strict";
import { once } from "node:events";
import { setTimeout as delay } from "node:timers/promises";
import { failure, rejectedUpgrade, webSocketUrl } from "./support/http.mjs";

// Timings default to the shipping values; start `wrangler dev` with the same
// `--var RELAY_LEASE_MS:2000 --var RELAY_TOKEN_CHECK_MS:1000` to run fast.
const leaseMs = Number(process.env.RELAY_LEASE_MS ?? 60_000);
const tokenCheckMs = Number(process.env.RELAY_TOKEN_CHECK_MS ?? 10_000);

function relayPath(sessionId, role, peer) {
  return `/v1/relay?${new URLSearchParams({ session_id: sessionId, role, peer })}`;
}

const next = (ws, event, timeout = 5000) =>
  once(ws, event, { signal: AbortSignal.timeout(timeout) }).then(([value]) => value);

const closeCode = (ws, timeout = 5000) => next(ws, "close", timeout).then((event) => event.code);

async function forward(sender, receiver, packet) {
  const message = next(receiver, "message");
  sender.send(packet);
  assert.deepEqual(Buffer.from((await message).data), packet);
}

/** Resolves true when nothing arrives within the window. */
function quiet(ws, ms) {
  return new Promise((resolve) => {
    const settle = (silent) => {
      clearTimeout(timer);
      ws.removeEventListener("message", onMessage);
      resolve(silent);
    };
    const onMessage = () => settle(false);
    const timer = setTimeout(() => settle(true), ms);
    ws.addEventListener("message", onMessage);
  });
}

export async function verifyRelay({ deviceA, deviceB, aToken, bToken, identity, register }) {
  const sessionId = "18446744073709551615"; // largest u64
  const clientPath = relayPath(sessionId, "client", deviceB.device_id);
  const hostPath = relayPath(sessionId, "host", deviceA.device_id);
  const sockets = [];
  async function connect(path, token, protocols = []) {
    const ws = new WebSocket(webSocketUrl(path), { protocols, headers: { Authorization: `Bearer ${token}` } });
    ws.binaryType = "arraybuffer";
    sockets.push(ws);
    await next(ws, "open");
    return ws;
  }

  failure(await rejectedUpgrade(clientPath), 401, "TOKEN_INVALID");
  failure(await rejectedUpgrade(clientPath, `${deviceA.device_id}.${"A".repeat(43)}`), 401, "TOKEN_INVALID");
  for (const path of [
    relayPath("18446744073709551616", "client", deviceB.device_id),
    relayPath("01", "client", deviceB.device_id),
    relayPath(sessionId, "invalid", deviceB.device_id),
    relayPath(sessionId, "client", deviceA.device_id),
    `${clientPath}&session_id=123`, `${clientPath}&role=host`, `${clientPath}&peer=${deviceA.device_id}`,
  ]) {
    failure(await rejectedUpgrade(path, aToken), 400, "SIGNAL_REJECTED");
  }

  try {
    const client = await connect(clientPath, aToken);
    // A different device may not take an occupied role, even before the peer joins.
    failure(await rejectedUpgrade(relayPath(sessionId, "client", deviceA.device_id), bToken), 403, "AUTH_FAILED");
    const host = await connect(hostPath, bToken);
    await forward(client, host, Buffer.from([0x00, 0x01, 0xff]));

    const oldClosed = next(client, "close");
    const replacement = await connect(clientPath, aToken);
    assert.equal((await oldClosed).code, 1000);
    // The old socket's close callback must not close the peer or its replacement.
    await forward(host, replacement, Buffer.alloc(4096, 0x2a));
    await forward(replacement, host, Buffer.from([0x02, 0x00]));

    const bothClosed = Promise.all([next(replacement, "close"), next(host, "close")]);
    replacement.send(Buffer.alloc(4097));
    assert.deepEqual((await bothClosed).map((event) => event.code), [1009, 1000]);
  } finally {
    for (const ws of sockets.splice(0)) ws.close();
  }
  console.log("PASS relay auth, query validation, role ownership, reconnect, binary forwarding and frame limit");

  const protocol = "nyadesk.relay.batch.v1";
  const record = Buffer.from([0, 1, 42]);
  const malformed = [Buffer.from([0]), Buffer.from([0, 0]), Buffer.from([0, 2, 1]),
    Buffer.concat([Buffer.from([16, 1]), Buffer.alloc(4097)]), Buffer.concat(Array(17).fill(record))];
  for (const [i, invalid] of malformed.entries()) {
    const id = String(501 + i);
    const sender = await connect(relayPath(id, "client", deviceB.device_id), aToken, [protocol]);
    const legacy = await connect(relayPath(id, "host", deviceA.device_id), bToken);
    assert.equal(sender.protocol, protocol);
    assert.equal(legacy.protocol, "");
    // Verify both conversions on an established tunnel before testing rejection.
    const wrapped = next(sender, "message");
    legacy.send(record.subarray(2));
    assert.deepEqual(Buffer.from((await wrapped).data), record);
    const unwrapped = next(legacy, "message");
    sender.send(record);
    assert.deepEqual(Buffer.from((await unwrapped).data), record.subarray(2));
    const received = [];
    legacy.addEventListener("message", ({ data }) => received.push(data));
    const closed = Promise.all([closeCode(sender), closeCode(legacy)]);
    sender.send(Buffer.concat([record, invalid]));
    assert.deepEqual(await closed, [1009, 1000]);
    assert.equal(received.length, 0, "invalid tail must reject the whole batch");
  }
  const batched = await connect(relayPath("510", "client", deviceB.device_id), aToken, [protocol]);
  const peer = await connect(relayPath("510", "host", deviceA.device_id), bToken, [protocol]);
  const maxRecord = Buffer.concat([Buffer.from([16, 0]), Buffer.alloc(4096, 42)]);
  await forward(batched, peer, Buffer.concat(Array(16).fill(maxRecord)));
  await forward(peer, batched, record);
  for (const ws of sockets.splice(0)) ws.close();
  console.log("PASS batch negotiation, maximum frame and atomic rejection of invalid records");

  // A third device that knows the session ID still cannot address the pair's
  // room: the room is the session ID plus the sorted device pair, so it can
  // only ever fill a room of its own.
  {
    const outsider = await identity();
    const { token: outsiderToken } = await register(outsider, "Relay outsider");
    const pairClient = await connect(clientPath, aToken);
    const pairHost = await connect(hostPath, bToken);
    const outsiderClaimingHost = await connect(relayPath(sessionId, "client", deviceB.device_id), outsiderToken);
    const outsiderClaimingClient = await connect(relayPath(sessionId, "host", deviceA.device_id), outsiderToken);

    await forward(pairClient, pairHost, Buffer.from([0x11]));
    assert.equal(await quiet(outsiderClaimingHost, 500), true, "outsider must not receive the pair's packets");
    outsiderClaimingHost.send(Buffer.from([0x22]));
    assert.equal(await quiet(pairClient, 500), true, "the pair must not receive an outsider's packets");
    assert.equal(await quiet(pairHost, 500), true, "the pair's host must not receive an outsider's packets");
    assert.equal(await quiet(outsiderClaimingClient, 500), true, "an outsider room stays separate");

    for (const ws of sockets.splice(0)) ws.close();
  }
  console.log("PASS relay room is addressed by session and device pair, so a session ID alone cannot be preempted");

  // Traffic renews the lease, so a live tunnel outlives a single lease window.
  {
    const keeper = await identity();
    const keepPeer = await identity();
    const { token: keeperToken } = await register(keeper, "Relay keeper");
    const { token: keepPeerToken } = await register(keepPeer, "Relay keep peer");
    const keepSession = "9007199254740991";
    const keepClient = await connect(relayPath(keepSession, "client", keepPeer.device_id), keeperToken);
    const keepHost = await connect(relayPath(keepSession, "host", keeper.device_id), keepPeerToken);

    const until = Date.now() + leaseMs + 500;
    while (Date.now() < until) {
      await delay(Math.max(200, Math.floor(leaseMs / 4)));
      await forward(keepClient, keepHost, Buffer.from([0x33]));
    }
    assert.equal(keepClient.readyState, WebSocket.OPEN, "traffic must keep renewing the lease");
    await forward(keepClient, keepHost, Buffer.from([0x34]));
    for (const ws of sockets.splice(0)) ws.close();
  }
  console.log("PASS relay lease is renewed by traffic and does not cut a live tunnel");

  // An idle tunnel is closed when its lease lapses; the peer is then told the
  // relay is gone instead of being left hanging.
  {
    const lessee = await identity();
    const leasePeer = await identity();
    const { token: lesseeToken } = await register(lessee, "Relay lessee");
    const { token: leasePeerToken } = await register(leasePeer, "Relay lease peer");
    const leaseSession = "9007199254740993";
    const leaseClient = await connect(relayPath(leaseSession, "client", leasePeer.device_id), lesseeToken);
    const leaseHost = await connect(relayPath(leaseSession, "host", lessee.device_id), leasePeerToken);
    await forward(leaseClient, leaseHost, Buffer.from([0x44]));

    const leaseTimeout = leaseMs + 15_000;
    if (leaseMs > 5000) console.log(`Waiting ${Math.ceil(leaseMs / 1000)}s for the relay lease to lapse`);
    const codes = await Promise.all([closeCode(leaseClient, leaseTimeout), closeCode(leaseHost, leaseTimeout)]);
    assert.deepEqual(codes.sort(), [1000, 1008], "the lapsed tunnel and its peer must both close");
    for (const ws of sockets.splice(0)) ws.close();
  }
  console.log("PASS relay lease expiry closes an idle tunnel");

  // Rotating a device token converges: the old tunnel is closed within one
  // revalidation interval even though the packets themselves are never checked
  // against device storage.
  {
    const rotator = await identity();
    const rotatorPeer = await identity();
    const { token: rotatorToken } = await register(rotator, "Relay rotator");
    const { token: rotatorPeerToken } = await register(rotatorPeer, "Relay rotator peer");
    const rotationSession = "9007199254740995";
    const rotatorClientPath = relayPath(rotationSession, "client", rotatorPeer.device_id);
    const rotatorHostPath = relayPath(rotationSession, "host", rotator.device_id);
    const rotatorClient = await connect(rotatorClientPath, rotatorToken);
    const rotatorHost = await connect(rotatorHostPath, rotatorPeerToken);
    await forward(rotatorClient, rotatorHost, Buffer.from([0x55]));

    const rotated = await register(rotator, "Relay rotator");
    assert.notEqual(rotated.token, rotatorToken);
    failure(await rejectedUpgrade(rotatorClientPath, rotatorToken), 401, "TOKEN_INVALID");

    const rotationTimeout = 2 * tokenCheckMs + 15_000;
    if (tokenCheckMs > 2000) console.log(`Waiting up to ${Math.ceil(rotationTimeout / 1000)}s for relay token convergence`);
    const codes = await Promise.all([
      closeCode(rotatorClient, rotationTimeout), closeCode(rotatorHost, rotationTimeout),
    ]);
    assert.deepEqual(codes.sort(), [1000, 1008], "a rotated token must close the tunnel and its peer");

    // The new generation can open the room again.
    const renewed = await connect(rotatorClientPath, rotated.token);
    assert.equal(renewed.readyState, WebSocket.OPEN);
    for (const ws of sockets.splice(0)) ws.close();
  }
  console.log("PASS relay tunnel converges to the rotated device token generation");
}