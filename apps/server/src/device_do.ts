import { DurableObject } from "cloudflare:workers";
import { AlarmScheduler } from "./alarm";
import { hashToken, invalidDeviceToken, readBearer, tokenMatches } from "./auth";
import { DeviceCredentials } from "./device/credentials";
import { DeviceSockets } from "./device/sockets";
import { respond, upgradeRequired } from "./http/protocol";
import type { DeviceStatus, Env, JsonObject } from "./types";
import { isWebSocketUpgrade } from "./websocket";

export class DeviceDO extends DurableObject<Env> {
  private readonly credentials: DeviceCredentials;
  private readonly sockets: DeviceSockets;
  private readonly alarms: AlarmScheduler;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // One scheduler per DO: challenge expiry and presence expiry share the
    // single alarm and must never overwrite each other's sooner target.
    this.alarms = new AlarmScheduler(ctx.storage);
    this.credentials = new DeviceCredentials(
      ctx.storage, (deviceId) => this.sockets.closeSessions(deviceId), this.alarms,
    );
    this.sockets = new DeviceSockets(
      ctx, env.DEVICE_DO, (tokenHash) => this.credentials.matchesTokenHash(tokenHash), this.alarms,
    );
  }

  begin(deviceId: string, pubkeyB64: unknown) {
    return this.credentials.begin(deviceId, pubkeyB64);
  }

  complete(deviceId: string, input: JsonObject) {
    return this.credentials.complete(deviceId, input);
  }

  authorize(token: string) {
    return this.credentials.authorize(token);
  }

  revoke(token: string) {
    return this.credentials.revoke(token);
  }

  /** Token generation probe for relay rooms; callers amortize it instead of checking per packet. */
  matchesTokenHash(tokenHash: string): boolean {
    return this.credentials.matchesTokenHash(tokenHash);
  }

  status(): DeviceStatus | null {
    const device = this.credentials.record();
    return device ? { device_id: device.device_id, fingerprint: device.fingerprint, online: this.sockets.online } : null;
  }

  async fetch(request: Request): Promise<Response> {
    const bearer = readBearer(request);
    if (!bearer) return respond(invalidDeviceToken());
    if (!isWebSocketUpgrade(request)) return upgradeRequired();

    const tokenHash = await hashToken(bearer.token);
    const device = this.credentials.record();
    if (!device || bearer.deviceId !== device.device_id || !tokenMatches(device.tokenHash, tokenHash)) {
      return respond(invalidDeviceToken());
    }
    return this.sockets.accept(device.device_id, tokenHash);
  }

  async alarm(): Promise<void> {
    // Both cleanup passes are idempotent; the shared scheduler is re-armed by
    // each of them for whatever expiry remains.
    this.alarms.fired();
    await this.credentials.alarm();
    const device = this.credentials.record();
    if (device) await this.sockets.sweepPresence(device.device_id);
  }

  webSocketMessage(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
    return this.sockets.message(ws, raw);
  }

  webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    return this.sockets.disconnect(ws, code, reason);
  }

  webSocketError(ws: WebSocket): Promise<void> {
    return this.sockets.disconnect(ws, 1011, "WebSocket error");
  }

  deliverSignal(from: string, relay: string): boolean {
    return this.sockets.deliverSignal(from, relay);
  }

  receivePresence(deviceId: string, online: boolean): void {
    this.sockets.receivePresence(deviceId, online);
  }
}
