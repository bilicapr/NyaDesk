import { DurableObject } from "cloudflare:workers";
import { AlarmScheduler } from "./alarm";
import { hashToken, invalidDeviceToken, readBearer, tokenMatches } from "./auth";
import { DeviceCredentials } from "./device/credentials";
import { DeviceSockets, type SignalDelivery } from "./device/sockets";
import { respond, upgradeRequired } from "./http/protocol";
import { RelayQuota } from "./relay/quota";
import type { DeviceStatus, Env, JsonObject } from "./types";
import { isWebSocketUpgrade } from "./websocket";

export class DeviceDO extends DurableObject<Env> {
  private readonly credentials: DeviceCredentials;
  private readonly sockets: DeviceSockets;
  private readonly alarms: AlarmScheduler;
  private readonly relayQuota: RelayQuota;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // One scheduler per DO: challenge expiry and presence expiry share the
    // single alarm and must never overwrite each other's sooner target.
    this.alarms = new AlarmScheduler(ctx.storage);
    this.relayQuota = new RelayQuota(ctx.storage);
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

  /**
   * Reserves one relay room slot for this device at a join admitted by the
   * Worker. False means the device holds its room budget or joined too often.
   */
  reserveRelay(room: string, leaseMs: number): boolean {
    return this.relayQuota.reserve(room, Date.now(), leaseMs);
  }

  /** Renews a live room reservation while relay traffic renews its lease. */
  extendRelay(room: string, at: number, leaseMs: number): void {
    this.relayQuota.extend(room, at, leaseMs);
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

  async deliverSignal(from: string, relay: string): Promise<SignalDelivery> {
    const receipt = this.sockets.deliverSignal(from, relay);
    if (receipt.evicted.length > 0) {
      const deviceId = this.credentials.record()?.device_id;
      if (deviceId) {
        // A peer removed to make room must hear that this device is offline;
        // otherwise it keeps showing a stale online state until its TTL lapses.
        await Promise.allSettled(receipt.evicted.map((peer) =>
          this.env.DEVICE_DO.getByName(peer).receivePresence(deviceId, false)));
      }
    }
    return receipt.status;
  }

  receivePresence(deviceId: string, online: boolean): void {
    this.sockets.receivePresence(deviceId, online);
  }
}
