import assert from "node:assert/strict";
import { once } from "node:events";
import { failure, rejectedUpgrade, webSocketUrl } from "./support/http.mjs";

function relayPath(sessionId, role, peer) {
  return `/v1/relay?${new URLSearchParams({ session_id: sessionId, role, peer })}`;
}

const next = (ws, event) => once(ws, event, { signal: AbortSignal.timeout(5000) }).then(([value]) => value);

async function forward(sender, receiver, packet) {
  const message = next(receiver, "message");
  sender.send(packet);
  assert.deepEqual(Buffer.from((await message).data), packet);
}

export async function verifyRelay(deviceA, deviceB, aToken, bToken) {
  const sessionId = "18446744073709551615"; // largest u64
  const clientPath = relayPath(sessionId, "client", deviceB.device_id);
  const hostPath = relayPath(sessionId, "host", deviceA.device_id);
  const sockets = [];
  async function connect(path, token) {
    const ws = new WebSocket(webSocketUrl(path), { headers: { Authorization: `Bearer ${token}` } });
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
    for (const ws of sockets) ws.close();
  }
  console.log("PASS relay auth, query validation, role ownership, reconnect, binary forwarding and frame limit");
}
