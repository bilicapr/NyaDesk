import { isDeviceId } from "../auth";
import type { AlarmScheduler } from "../alarm";
import { isObject, PROTOCOL_VERSION, protocolError, type Env, type ErrorCode } from "../types";
import { closeSocket, upgradeSocket } from "../websocket";
import { DevicePresence } from "./presence";
import { isOversized, isSignalPayload, parseFrame, type SignalMessage } from "./signaling";

const HEARTBEAT_REQUEST = '{"type":"ping","t":0}';
const HEARTBEAT_RESPONSE = '{"type":"pong","t":0}';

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

  constructor(
    private readonly ctx: DurableObjectState,
    private readonly devices: Env["DEVICE_DO"],
    private readonly matchesTokenHash: (tokenHash: string) => boolean,
    alarms: AlarmScheduler,
  ) {
    this.presence = new DevicePresence(ctx.storage.kv, devices, alarms);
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
    if (delivered) this.presence.track(from);
    return delivered;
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

    const relay = JSON.stringify({ type: "signal", from, payload });
    if (isOversized(relay)) return this.reject(ws, "SIGNAL_REJECTED", "Relayed message exceeds 64 KiB", 1009);
    let delivered: boolean;
    try {
      delivered = await this.devices.getByName(to).deliverSignal(from, relay);
    } catch {
      this.send(ws, protocolError("SIGNAL_REJECTED", "Signaling delivery failed"));
      return;
    }
    if (!delivered) {
      this.send(ws, protocolError("DEVICE_OFFLINE", "Target device is offline"));
      return;
    }
    this.presence.track(to);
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
