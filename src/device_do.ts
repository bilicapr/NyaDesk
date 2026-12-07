import { DurableObject } from "cloudflare:workers";
import {
  decodeBase64, hashToken, isDeviceId, makeChallenge, makeToken, publicKeyIdentity,
  readBearer, tokenMatches, verifyRegistration,
} from "./auth";
import {
  fail, FIVE_MINUTES_MS, isObject, MAX_MESSAGE_BYTES, ok, PROTOCOL_VERSION, protocolError,
  type DeviceRecord, type DeviceStatus, type Env, type ErrorCode, type JsonObject,
  type Result, type SocketSession,
} from "./types";

const DEVICE_KEY = "device";
const PEERS_KEY = "peers";
const MAX_ACTIVE_PEERS = 32;
const MAX_PENDING_CHALLENGES = 32;
const encoder = new TextEncoder();
const HEARTBEAT_REQUEST = '{"type":"ping","t":0}';
const HEARTBEAT_RESPONSE = '{"type":"pong","t":0}';

type PendingChallenge = {
  pubkey_b64: string;
  fingerprint: string;
  expires_at: number;
};

function isCandidate(value: unknown): boolean {
  return isObject(value) && typeof value.addr === "string" && value.addr.length > 0 &&
    (value.family === "ipv4" || value.family === "ipv6") &&
    (value.type === "srflx" || value.type === "host");
}

function isSignalPayload(value: unknown): value is JsonObject {
  if (!isObject(value) || typeof value.session_id !== "string" || value.session_id.length === 0) return false;
  switch (value.kind) {
    case "offer":
    case "answer":
      return Array.isArray(value.candidates) && value.candidates.every(isCandidate) &&
        typeof value.cert_fingerprint === "string" &&
        (value.kind === "answer" || typeof value.password_required === "boolean");
    case "candidate":
      return isCandidate(value.candidate);
    case "relay":
      return true;
    case "reject":
      return typeof value.reason === "string";
    default:
      return false;
  }
}

export class DeviceDO extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.storage.sql.exec(`CREATE TABLE IF NOT EXISTS challenges (
      challenge_b64 TEXT PRIMARY KEY,
      pubkey_b64 TEXT NOT NULL,
      fingerprint TEXT NOT NULL,
      expires_at INTEGER NOT NULL
    )`);
    this.updateAutoHeartbeat();
  }

  async begin(deviceId: string, pubkeyB64: unknown): Promise<Result<{ challenge_b64: string; expires_at: number }>> {
    const pubkey = decodeBase64(pubkeyB64, 32);
    if (!pubkey || typeof pubkeyB64 !== "string") return fail("AUTH_FAILED", "Invalid Ed25519 public key", 400);
    const identity = await publicKeyIdentity(pubkey);
    if (deviceId !== identity.deviceId || !this.keyBelongsToDevice(pubkeyB64)) {
      return fail("AUTH_FAILED", "Public key does not match device ID", 400);
    }

    const now = Date.now();
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM challenges WHERE expires_at <= ?", now);
    if (sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM challenges").one().count >= MAX_PENDING_CHALLENGES) {
      return fail("RATE_LIMITED", "Too many pending registration challenges", 429);
    }
    const challenge = { challenge_b64: makeChallenge(), expires_at: now + FIVE_MINUTES_MS };
    sql.exec("INSERT INTO challenges VALUES (?, ?, ?, ?)",
      challenge.challenge_b64, pubkeyB64, identity.fingerprint, challenge.expires_at);
    await this.scheduleChallengeCleanup();
    return ok(challenge);
  }

  async complete(deviceId: string, input: JsonObject): Promise<Result<{ device_token: string; device_id: string }>> {
    const { challenge_b64, name, platform } = input;
    const signature = decodeBase64(input.signature_b64, 64);
    if (typeof challenge_b64 !== "string" || !decodeBase64(challenge_b64, 32) || !signature ||
        typeof name !== "string" || typeof platform !== "string") {
      return fail("AUTH_FAILED", "Invalid registration response", 400);
    }

    // Claim the nonce before awaiting crypto so concurrent completions cannot reuse it.
    const [challenge] = this.ctx.storage.sql.exec<PendingChallenge>(
      "DELETE FROM challenges WHERE challenge_b64 = ? RETURNING pubkey_b64, fingerprint, expires_at", challenge_b64,
    ).toArray();
    if (!challenge || challenge.expires_at <= Date.now() ||
        !(await verifyRegistration(challenge.pubkey_b64, deviceId, challenge_b64, signature))) {
      return fail("AUTH_FAILED", "Invalid or expired registration challenge or signature", 401);
    }

    const device_token = makeToken(deviceId);
    const tokenHash = await hashToken(device_token);
    if (!this.keyBelongsToDevice(challenge.pubkey_b64)) {
      return fail("AUTH_FAILED", "Public key does not match existing device", 401);
    }
    this.ctx.storage.kv.put<DeviceRecord>(DEVICE_KEY, {
      device_id: deviceId, pubkey_b64: challenge.pubkey_b64, fingerprint: challenge.fingerprint,
      name, platform, tokenHash,
    });
    await this.closeSessions(deviceId);
    return ok({ device_token, device_id: deviceId });
  }

  async alarm(): Promise<void> {
    this.ctx.storage.sql.exec("DELETE FROM challenges WHERE expires_at <= ?", Date.now());
    await this.scheduleChallengeCleanup();
  }

  private async scheduleChallengeCleanup(): Promise<void> {
    const { next } = this.ctx.storage.sql.exec<{ next: number | null }>(
      "SELECT MIN(expires_at) AS next FROM challenges",
    ).one();
    if (next !== null) {
      const current = await this.ctx.storage.getAlarm();
      if (current === null || next < current) await this.ctx.storage.setAlarm(next);
    }
  }

  private device(): DeviceRecord | undefined {
    return this.ctx.storage.kv.get<DeviceRecord>(DEVICE_KEY);
  }

  private keyBelongsToDevice(pubkeyB64: string): boolean {
    const device = this.device();
    return device === undefined || device.pubkey_b64 === pubkeyB64;
  }

  async authorize(token: string): Promise<boolean> {
    const tokenHash = await hashToken(token);
    return tokenMatches(this.device()?.tokenHash, tokenHash);
  }

  async revoke(token: string): Promise<Result<{ ok: true }>> {
    const tokenHash = await hashToken(token);
    const device = this.device();
    if (!device || !tokenMatches(device.tokenHash, tokenHash)) {
      return fail("TOKEN_INVALID", "Missing or invalid device token", 401);
    }
    delete device.tokenHash;
    this.ctx.storage.kv.put(DEVICE_KEY, device);
    await this.closeSessions(device.device_id);
    return ok({ ok: true });
  }

  status(): DeviceStatus | null {
    const device = this.device();
    return device ? { device_id: device.device_id, fingerprint: device.fingerprint, online: this.onlineSockets().length > 0 } : null;
  }

  async fetch(request: Request): Promise<Response> {
    const bearer = readBearer(request);
    const tokenHash = bearer && await hashToken(bearer.token);
    const device = this.device();
    if (!bearer || !tokenHash || !device || bearer.deviceId !== device.device_id ||
        !tokenMatches(device.tokenHash, tokenHash)) {
      return Response.json(protocolError("TOKEN_INVALID", "Missing or invalid device token"), { status: 401 });
    }

    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server);
    const session: SocketSession = {
      deviceId: device.device_id, sessionId: crypto.randomUUID(), tokenHash, hello: false,
    };
    server.serializeAttachment(session);
    this.updateAutoHeartbeat();
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
    const session = this.session(ws);
    if (!session || !tokenMatches(this.device()?.tokenHash, session.tokenHash)) {
      return this.rejectSocket(ws, "TOKEN_INVALID", "Device token is invalid", 1008);
    }
    if (typeof raw !== "string") return this.rejectSocket(ws, "SIGNAL_REJECTED", "Expected JSON text", 1003);
    if (raw.length > MAX_MESSAGE_BYTES || encoder.encode(raw).byteLength > MAX_MESSAGE_BYTES) {
      return this.rejectSocket(ws, "SIGNAL_REJECTED", "Message exceeds 64 KiB", 1009);
    }
    let message: unknown;
    try {
      message = JSON.parse(raw);
    } catch {
      return this.rejectSocket(ws, "SIGNAL_REJECTED", "Invalid JSON message", 1007);
    }
    if (!isObject(message) || typeof message.type !== "string") {
      return this.rejectSocket(ws, "SIGNAL_REJECTED", "Expected a JSON message with a type", 1007);
    }
    if (!session.hello && message.type !== "hello") {
      return this.rejectSocket(ws, "SIGNAL_REJECTED", "Send hello before signaling", 1008);
    }

    switch (message.type) {
      case "hello": {
        if (message.proto !== PROTOCOL_VERSION) {
          return this.rejectSocket(ws, "PROTO_UNSUPPORTED", "Unsupported protocol version", 1008);
        }
        const wasOnline = this.onlineSockets().length > 0;
        if (!this.send(ws, { type: "hello_ok", device_id: session.deviceId, proto: PROTOCOL_VERSION })) return;
        ws.serializeAttachment({ ...session, hello: true });
        this.updateAutoHeartbeat();
        if (!wasOnline) await this.notifyPeers(session.deviceId, true);
        return;
      }
      case "signal": {
        const { to, payload } = message;
        if (!isDeviceId(to) || to === session.deviceId || !isSignalPayload(payload)) {
          this.send(ws, protocolError("SIGNAL_REJECTED", "Invalid signal destination or payload"));
          return;
        }
        let delivered: boolean;
        try {
          const relay = JSON.stringify({ type: "signal", from: session.deviceId, payload });
          if (encoder.encode(relay).byteLength > MAX_MESSAGE_BYTES) {
            return this.rejectSocket(ws, "SIGNAL_REJECTED", "Relayed message exceeds 64 KiB", 1009);
          }
          delivered = await this.env.DEVICE_DO.getByName(to).deliverSignal(session.deviceId, relay);
        } catch {
          this.send(ws, protocolError("SIGNAL_REJECTED", "Signaling delivery failed"));
          return;
        }
        if (!delivered) {
          this.send(ws, protocolError("DEVICE_OFFLINE", "Target device is offline"));
          return;
        }
        this.trackPeer(to);
        // The socket may close while the relay RPC is in flight.
        if (this.onlineSockets().length === 0) await this.notifyPeers(session.deviceId, false, [to]);
        return;
      }
      case "ping":
        if (typeof message.t === "number" && Number.isInteger(message.t)) {
          this.send(ws, { type: "pong", t: message.t });
        } else {
          this.send(ws, protocolError("SIGNAL_REJECTED", "Invalid ping timestamp"));
        }
        return;
      default: {
        const kv = this.ctx.storage.kv;
        kv.put("unknown_messages", (kv.get<number>("unknown_messages") ?? 0) + 1);
      }
    }
  }

  deliverSignal(from: string, relay: string): boolean {
    let delivered = false;
    for (const ws of this.onlineSockets()) {
      if (this.send(ws, relay)) delivered = true;
    }
    if (delivered) this.trackPeer(from);
    return delivered;
  }

  receivePresence(deviceId: string, online: boolean): void {
    for (const ws of this.onlineSockets()) this.send(ws, { type: "peer_online", device_id: deviceId, online });
  }

  async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    await this.disconnect(ws, code === 1005 ? 1000 : code, reason);
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    await this.disconnect(ws, 1011, "WebSocket error");
  }

  private session(ws: WebSocket): SocketSession | null {
    return (ws.deserializeAttachment() as SocketSession | null) ?? null;
  }

  private updateAutoHeartbeat(excluded?: WebSocket): void {
    // The runtime applies auto responses to every socket on this DO.
    const open = this.ctx.getWebSockets().filter((ws) => ws !== excluded && ws.readyState === WebSocket.OPEN);
    const pair = open.length > 0 && open.every((ws) => this.session(ws)?.hello)
      ? new WebSocketRequestResponsePair(HEARTBEAT_REQUEST, HEARTBEAT_RESPONSE)
      : undefined;
    this.ctx.setWebSocketAutoResponse(pair);
  }

  private onlineSockets(): WebSocket[] {
    return this.ctx.getWebSockets().filter((ws) => ws.readyState === WebSocket.OPEN && this.session(ws)?.hello);
  }

  private async rejectSocket(ws: WebSocket, code: ErrorCode, message: string, closeCode: number): Promise<void> {
    this.send(ws, protocolError(code, message));
    await this.disconnect(ws, closeCode, message);
  }

  private async disconnect(ws: WebSocket, code: number, reason: string): Promise<void> {
    const session = this.session(ws);
    if (session?.hello) ws.serializeAttachment({ ...session, hello: false });
    this.closeSocket(ws, code, reason);
    this.updateAutoHeartbeat(ws);
    if (session?.hello && this.onlineSockets().length === 0) await this.notifyPeers(session.deviceId, false);
  }

  private async closeSessions(deviceId: string): Promise<void> {
    this.ctx.setWebSocketAutoResponse(undefined);
    let wasOnline = false;
    for (const ws of this.ctx.getWebSockets()) {
      const session = this.session(ws);
      if (session?.hello) {
        wasOnline = true;
        ws.serializeAttachment({ ...session, hello: false });
      }
      this.closeSocket(ws, 1008, "Device token changed");
    }
    if (wasOnline) await this.notifyPeers(deviceId, false);
  }

  private closeSocket(ws: WebSocket, code: number, reason?: string): void {
    try {
      ws.close(code, reason);
    } catch {
      // The transport may already have closed.
    }
  }

  private send(ws: WebSocket, message: string | object): boolean {
    try {
      if (ws.readyState !== WebSocket.OPEN) return false;
      ws.send(typeof message === "string" ? message : JSON.stringify(message));
      return true;
    } catch {
      return false;
    }
  }

  private activePeers(): [string, number][] {
    const peers = this.ctx.storage.kv.get<Record<string, number>>(PEERS_KEY) ?? {};
    const now = Date.now();
    return Object.entries(peers).filter(([, expiresAt]) => expiresAt > now);
  }

  private trackPeer(deviceId: string): void {
    const peers = this.activePeers().filter(([peer]) => peer !== deviceId);
    peers.sort((a, b) => b[1] - a[1]);
    peers.unshift([deviceId, Date.now() + FIVE_MINUTES_MS]);
    this.ctx.storage.kv.put(PEERS_KEY, Object.fromEntries(peers.slice(0, MAX_ACTIVE_PEERS)));
  }

  private async notifyPeers(deviceId: string, online: boolean, peers = this.activePeers().map(([peer]) => peer)): Promise<void> {
    await Promise.allSettled(peers.map(async (peer) => {
      await this.env.DEVICE_DO.getByName(peer).receivePresence(deviceId, online);
    }));
  }
}
