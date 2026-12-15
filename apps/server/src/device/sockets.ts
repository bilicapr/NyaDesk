import { isDeviceId } from "../auth";
import type { AlarmScheduler } from "../alarm";
import { RateLimit } from "../rate_limit";
import { isObject, PROTOCOL_VERSION, protocolError, type Env, type ErrorCode } from "../types";
import { closeSocket, upgradeSocket } from "../websocket";
import { DevicePresence } from "./presence";
import { isOversized, isSignalPayload, parseFrame, type SignalMessage } from "./signaling";

const HEARTBEAT_REQUEST = '{"type":"ping","t":0}';
const HEARTBEAT_RESPONSE = '{"type":"pong","t":0}';
// Per-device signaling budget: every forwarded signal spends one send slot on
// the sender and one receive slot on the target. A peer that floods a target
// is refused with RATE_LIMITED instead of being able to push arbitrary volumes
// of relayed frames (each already capped at 64 KiB) to another device.
const SIGNALS_SENT_PER_MINUTE = 300;
const SIGNALS_RECEIVED_PER_MINUTE = 300;

export type SignalDelivery = "delivered" | "offline" | "limited";

export interface SignalReceipt {
  status: SignalDelivery;
  /** Peers evicted from this device's presence table; the caller notifies them. */
  evicted: string[];
}

interface SocketSession {
  deviceId: string;
  sessionId: string;
  tokenHash: string;
  hello: boolean;
}

function isSocketSession(value: unknown): value is SocketSession {
  return isObject(value) && isDeviceId(value.deviceId) && typeof value.sessionId === "string" &&
    typeof value.tokenHash === "string" && typeof value.hello === "boolean";
}

export class DeviceSockets {
  private readonly presence: DevicePresence;
  private readonly signals: RateLimit;

  constructor(
    private readonly ctx: DurableObjectState,
    private readonly devices: Env["DEVICE_DO"],
    private readonly matchesTokenHash: (tokenHash: string) => boolean,
    alarms: AlarmScheduler,
  ) {
    this.presence = new DevicePresence(ctx.storage, devices, alarms);
    this.signals = new RateLimit(ctx.storage);
    this.updateAutoHeartbeat();
  }

  accept(deviceId: string, tokenHash: string): Response {
    const session: SocketSession = { deviceId, sessionId: crypto.randomUUID(), tokenHash, hello: false };
    const response = upgradeSocket(this.ctx, session);
    this.updateAutoHeartbeat();
    return response;
  }

  get online(): boolean {
    return this.onlineSockets().length > 0;
  }

  async message(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
    const session = this.session(ws);
    if (!session || !this.matchesTokenHash(session.tokenHash)) {
      return this.reject(ws, "TOKEN_INVALID", "Device token is invalid", 1008);
    }
    const parsed = parseFrame(raw);
    if (!parsed.ok) return this.reject(ws, "SIGNAL_REJECTED", parsed.error, parsed.closeCode);

    const { message } = parsed;
    if (!session.hello && message.type !== "hello") {
      return this.reject(ws, "SIGNAL_REJECTED", "Send hello before signaling", 1008);
    }

    switch (message.type) {
      case "hello":
        return this.hello(ws, session, message.proto);
      case "signal":
        return this.forwardSignal(ws, session.deviceId, message);
      case "ping":
        if (typeof message.t === "number" && Number.isInteger(message.t)) {
          this.send(ws, { type: "pong", t: message.t });
        } else {
          this.send(ws, protocolError("SIGNAL_REJECTED", "Invalid ping timestamp"));
        }
        return;
      default:
        // Unknown frame types are ignored. There is deliberately no per-type
        // counter in storage: a client could make every unknown type cost a
        // KV read-modify-write on every frame, and nothing ever reads it.
        return;
    }
  }

  /**
   * Delivers one relayed signal to the online sockets and subscribes `from`
   * for this device's presence. Returns "limited" when this device's receive
   * budget or the presence new-subscription budget refuses the delivery.
   */
  deliverSignal(from: string, relay: string): SignalReceipt {
    const online = this.onlineSockets();
    if (online.length === 0) return { status: "offline", evicted: [] };
    const now = Date.now();
    if (!this.signals.take({ buckets: [{ scope: "signal-recv", limit: SIGNALS_RECEIVED_PER_MINUTE }] }, now).allowed) {
      return { status: "limited", evicted: [] };
    }
    if (!this.presence.canTrack(from, now)) return { status: "limited", evicted: [] };
    let delivered = false;
    for (const ws of online) {
      if (this.send(ws, relay)) delivered = true;
    }
    if (!delivered) return { status: "offline", evicted: [] };
    // track() was pre-checked above in the same synchronous turn, so it cannot
    // be refused here.
    return { status: "delivered", evicted: this.presence.track(from) ?? [] };
  }

  receivePresence(deviceId: string, online: boolean): void {
    for (const ws of this.onlineSockets()) this.send(ws, { type: "peer_online", device_id: deviceId, online });
  }

  /** Alarm-driven cleanup of expired presence subscriptions (S-N6/S-N9). */
  async sweepPresence(deviceId: string): Promise<void> {
    await this.presence.sweep(deviceId);
  }

  async disconnect(ws: WebSocket, code: number, reason: string): Promise<void> {
    const session = this.session(ws);
    if (session?.hello) ws.serializeAttachment({ ...session, hello: false });
    closeSocket(ws, code, reason);
    this.updateAutoHeartbeat(ws);
    if (session?.hello && !this.online) await this.presence.broadcast(session.deviceId, false);
  }

  async closeSessions(deviceId: string): Promise<void> {
    this.ctx.setWebSocketAutoResponse(undefined);
    let wasOnline = false;
    for (const ws of this.ctx.getWebSockets()) {
      const session = this.session(ws);
      if (session?.hello) {
        wasOnline = true;
        ws.serializeAttachment({ ...session, hello: false });
      }
      closeSocket(ws, 1008, "Device token changed");
    }
    if (wasOnline) await this.presence.broadcast(deviceId, false);
  }

  private session(ws: WebSocket): SocketSession | null {
    const attachment: unknown = ws.deserializeAttachment();
    return isSocketSession(attachment) ? attachment : null;
  }

  private onlineSockets(): WebSocket[] {
    return this.ctx.getWebSockets().filter((ws) => ws.readyState === WebSocket.OPEN && this.session(ws)?.hello);
  }

  private updateAutoHeartbeat(excluded?: WebSocket): void {
    // The runtime applies auto responses to every socket on this DO.
    const open = this.ctx.getWebSockets().filter((ws) => ws !== excluded && ws.readyState === WebSocket.OPEN);
    const pair = open.length > 0 && open.every((ws) => this.session(ws)?.hello)
      ? new WebSocketRequestResponsePair(HEARTBEAT_REQUEST, HEARTBEAT_RESPONSE)
      : undefined;
    this.ctx.setWebSocketAutoResponse(pair);
  }

  private async hello(ws: WebSocket, session: SocketSession, proto: unknown): Promise<void> {
    if (proto !== PROTOCOL_VERSION) {
      return this.reject(ws, "PROTO_UNSUPPORTED", "Unsupported protocol version", 1008);
    }
    const wasOnline = this.online;
    if (!this.send(ws, { type: "hello_ok", device_id: session.deviceId, proto: PROTOCOL_VERSION })) return;
    ws.serializeAttachment({ ...session, hello: true });
    this.updateAutoHeartbeat();
    if (!wasOnline) await this.presence.broadcast(session.deviceId, true);
  }

  private async forwardSignal(ws: WebSocket, from: string, { to, payload }: SignalMessage): Promise<void> {
    if (!isDeviceId(to) || to === from || !isSignalPayload(payload)) {
      this.send(ws, protocolError("SIGNAL_REJECTED", "Invalid signal destination or payload"));
      return;
    }
    if (!this.signals.take({ buckets: [{ scope: "signal-send", limit: SIGNALS_SENT_PER_MINUTE }] }, Date.now()).allowed) {
      this.send(ws, protocolError("RATE_LIMITED", "Too many signaling messages"));
      return;
    }

    const relay = JSON.stringify({ type: "signal", from, payload });
    if (isOversized(relay)) return this.reject(ws, "SIGNAL_REJECTED", "Relayed message exceeds 64 KiB", 1009);
    let delivery: SignalDelivery;
    try {
      delivery = await this.devices.getByName(to).deliverSignal(from, relay);
    } catch {
      this.send(ws, protocolError("SIGNAL_REJECTED", "Signaling delivery failed"));
      return;
    }
    if (delivery === "limited") {
      this.send(ws, protocolError("RATE_LIMITED", "Too many signaling messages"));
      return;
    }
    if (delivery !== "delivered") {
      this.send(ws, protocolError("DEVICE_OFFLINE", "Target device is offline"));
      return;
    }
    const evicted = this.presence.track(to);
    if (evicted === null) {
      this.send(ws, protocolError("RATE_LIMITED", "Too many signaling messages"));
      return;
    }
    if (evicted.length > 0) {
      // These peers were dropped from this device's subscriber table to make
      // room for the current target; tell them this device is offline now
      // instead of leaving them with a stale "online" state.
      await Promise.allSettled(evicted.map((peer) =>
        this.devices.getByName(peer).receivePresence(from, false)));
    }
    // The socket may close while the relay RPC is in flight.
    if (!this.online) await this.presence.broadcast(from, false, [to]);
  }

  private async reject(ws: WebSocket, code: ErrorCode, message: string, closeCode: number): Promise<void> {
    this.send(ws, protocolError(code, message));
    await this.disconnect(ws, closeCode, message);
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
}
