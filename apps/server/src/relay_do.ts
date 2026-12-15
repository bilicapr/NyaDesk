import { DurableObject } from "cloudflare:workers";
import { hashToken, invalidDeviceToken, isDeviceId, readBearer } from "./auth";
import { respond, upgradeRequired } from "./http/protocol";
import { BATCH_PROTOCOL, sendRelayFrame, validRelayFrame } from "./relay/batch";
import { isRelayRole, readRelayTarget, type RelayTarget } from "./relay/protocol";
import { MAX_ROOM_PARTICIPANTS } from "./relay/quota";
import { fail, isObject, type Env } from "./types";
import { closeSocket, isWebSocketUpgrade, upgradeSocket } from "./websocket";

// A live tunnel keeps forwarding QUIC traffic (the shipping clients keepalive
// every 8s), so traffic renews the lease long before it lapses. A lease that
// does lapse means the peer is gone and the room must not linger.
const DEFAULT_LEASE_MS = 60_000;
// Token generations are revalidated on this cadence rather than per packet, so
// a rotated or revoked token converges within one interval.
const DEFAULT_TOKEN_CHECK_MS = 10_000;
const MIN_INTERVAL_MS = 1_000;

type RelayEnv = Env & {
  RELAY_LEASE_MS?: string;
  RELAY_TOKEN_CHECK_MS?: string;
};

interface RelayAttachment {
  deviceId: string;
  peerId: string;
  role: RelayTarget["role"];
  /** Device token generation captured at admission; a later change closes the tunnel. */
  tokenHash: string;
  /** Epoch ms after which the tunnel no longer relays. */
  leaseUntil: number;
  batched?: boolean;
  retired?: true;
}

interface Participant {
  socket: WebSocket;
  member: RelayAttachment;
}

/** Rooms are addressed by the negotiated session and the sorted device pair. */
export function relayRoomName(sessionId: string, deviceId: string, peerId: string): string {
  const [first, second] = deviceId < peerId ? [deviceId, peerId] : [peerId, deviceId];
  return `relay/${sessionId}/${first}/${second}`;
}

function readInterval(value: unknown, fallback: number): number {
  const parsed = typeof value === "string" ? Number(value) : Number.NaN;
  return Number.isFinite(parsed) && parsed >= MIN_INTERVAL_MS ? Math.floor(parsed) : fallback;
}

/** The relay lease configured for this deployment; shared with the Worker's admission quota. */
export function relayLeaseMs(env: Env & { RELAY_LEASE_MS?: string }): number {
  return readInterval(env.RELAY_LEASE_MS, DEFAULT_LEASE_MS);
}

function sameEndpoint(a: RelayAttachment, b: RelayAttachment): boolean {
  return a.role === b.role && a.deviceId === b.deviceId && a.peerId === b.peerId;
}

function arePeers(a: RelayAttachment, b: RelayAttachment): boolean {
  return a.role !== b.role && a.deviceId === b.peerId && a.peerId === b.deviceId;
}

/** Forwards opaque QUIC datagrams for one authenticated device pair without durable writes. */
export class RelayDO extends DurableObject<RelayEnv> {
  /** Last time each device's token generation was confirmed; timers never hit device storage per packet. */
  private readonly checkedAt = new Map<string, number>();

  // Rebuilt from hibernation attachments on first use. Membership changes
  // only on admission and retirement; lease updates below are write-through.
  private participants?: Participant[];

  async fetch(request: Request): Promise<Response> {
    // The Worker authenticates the token before forwarding to this room.
    const bearer = readBearer(request);
    if (!bearer) return respond(invalidDeviceToken());
    if (!isWebSocketUpgrade(request)) return upgradeRequired();
    const target = readRelayTarget(new URL(request.url).searchParams, bearer.deviceId);
    if (!target) return respond(fail("SIGNAL_REJECTED", "Invalid relay session parameters", 400));

    // The pair is part of the room address, so a room only ever holds the two
    // devices that named each other. Anything else is a different room.
    if (this.ctx.id.name !== relayRoomName(target.sessionId, bearer.deviceId, target.peerId)) {
      return respond(fail("AUTH_FAILED", "Relay room does not match the session device pair", 403));
    }

    const now = Date.now();
    const batched = request.headers.get("Sec-WebSocket-Protocol")?.split(",")
      .some((name) => name.trim() === BATCH_PROTOCOL) ?? false;
    const member: RelayAttachment = {
      batched,
      deviceId: bearer.deviceId,
      peerId: target.peerId,
      role: target.role,
      tokenHash: await hashToken(bearer.token),
      leaseUntil: now + this.leaseMs,
    };
    // A connection may be closing before its close event has run.
    this.participants = undefined;
    const active = this.activeParticipants();
    // The first member declares role and peer; every later member must be the
    // complementary side of that same declaration.
    for (const participant of active) {
      if (sameEndpoint(participant.member, member)) continue;
      if (!arePeers(participant.member, member)) {
        return respond(fail("AUTH_FAILED", "Relay peer mismatch", 403));
      }
    }
    // A room is a two-endpoint tunnel; a third distinct endpoint is refused
    // rather than admitted alongside the pair.
    const others = active.filter((participant) => !sameEndpoint(participant.member, member));
    if (others.length >= MAX_ROOM_PARTICIPANTS) {
      return respond(fail("RATE_LIMITED", "Relay room is full", 429));
    }

    // Confirm ownership of the room before changing any existing socket.
    const response = upgradeSocket(this.ctx, member, batched ? BATCH_PROTOCOL : undefined);
    this.participants = undefined;
    this.checkedAt.set(member.deviceId, now);
    await this.extendReservations([member.deviceId], now, this.leaseMs);
    for (const participant of active) {
      if (sameEndpoint(participant.member, member)) {
        this.retire(participant.socket, participant.member, 1000, "Replaced by newer relay socket");
      }
    }
    await this.schedule();
    return response;
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message === "string" || ws.readyState !== WebSocket.OPEN) return;
    const sender = this.activeParticipants().find((p) => p.socket === ws)?.member;
    if (!sender) {
      closeSocket(ws, 1008, "Missing relay attachment");
      return;
    }
    if (sender.retired) return;
    if (!validRelayFrame(message, !!sender.batched)) {
      this.disconnect(ws, 1009, sender.batched ? "Invalid relay batch" : "Relay packet must be 1 to 4096 bytes");
      return;
    }

    let now = Date.now();
    if (now >= sender.leaseUntil) {
      this.disconnect(ws, 1008, "Relay lease expired");
      return;
    }
    if (this.tokenCheckDue(sender, now)) {
      // Fail closed: an unverifiable generation must not keep relaying.
      const valid = await this.tokenGenerationValid(sender);
      // A replacement or close may have arrived during the RPC.
      if (ws.readyState !== WebSocket.OPEN || sender.retired) return;
      now = Date.now();
      if (!valid || now >= sender.leaseUntil) {
        this.disconnect(ws, 1008, valid ? "Relay lease expired" : "Device token changed");
        return;
      }
      this.checkedAt.set(sender.deviceId, now);
    }

    // The lease tracks the tunnel, not one direction: either side's traffic
    // proves the session is alive, so every member is renewed on any packet.
    const leaseMs = this.leaseMs;
    const renewedUntil = now + leaseMs;
    const renewBelow = leaseMs / 2;
    let extended = false;
    const extendedDevices = new Set<string>();
    for (const { socket, member } of this.activeParticipants()) {
      if (socket.readyState !== WebSocket.OPEN || member.retired) continue;
      if (member.leaseUntil - now < renewBelow) {
        member.leaseUntil = renewedUntil;
        socket.serializeAttachment(member);
        extended = true;
        extendedDevices.add(member.deviceId);
      }
      if (!arePeers(sender, member)) continue;
      try {
        sendRelayFrame(socket, message, !!sender.batched, !!member.batched);
      } catch {
        this.disconnect(socket, 1011, "Relay send failed");
      }
    }
    if (extended) {
      await this.extendReservations([...extendedDevices], now, leaseMs);
      await this.schedule();
    }
  }

  webSocketClose(ws: WebSocket, code: number, reason: string): void {
    this.disconnect(ws, code, reason);
  }

  webSocketError(ws: WebSocket): void {
    this.disconnect(ws, 1011, "Relay socket error");
  }

  /** Enforces lease expiry and token generations for idle tunnels; traffic alone cannot be trusted. */
  async alarm(): Promise<void> {
    const now = Date.now();
    this.participants = undefined;
    for (const { socket, member } of this.activeParticipants()) {
      if (now >= member.leaseUntil) {
        this.disconnect(socket, 1008, "Relay lease expired");
        continue;
      }
      if (!this.tokenCheckDue(member, now)) continue;
      const valid = await this.tokenGenerationValid(member);
      if (member.retired || socket.readyState !== WebSocket.OPEN) continue;
      if (!valid) {
        this.disconnect(socket, 1008, "Device token changed");
        continue;
      }
      this.checkedAt.set(member.deviceId, Date.now());
    }
    await this.schedule();
  }

  private get leaseMs(): number {
    return relayLeaseMs(this.env);
  }

  /**
   * Keeps each device's room reservation in step with its renewed lease. A
   * failed extension is not fatal: the reservation still has a multi-lease
   * grace period and the next lease renewal tries again.
   */
  private async extendReservations(deviceIds: string[], now: number, leaseMs: number): Promise<void> {
    const room = this.ctx.id.name;
    if (!room) return;
    await Promise.allSettled(deviceIds.map((deviceId) =>
      this.env.DEVICE_DO.getByName(deviceId).extendRelay(room, now, leaseMs)));
  }

  private tokenCheckDue(member: RelayAttachment, now: number): boolean {
    const checked = this.checkedAt.get(member.deviceId);
    return checked === undefined || now - checked >= this.checkMs;
  }

  private get checkMs(): number {
    return readInterval(this.env.RELAY_TOKEN_CHECK_MS, DEFAULT_TOKEN_CHECK_MS);
  }

  private async tokenGenerationValid(member: RelayAttachment): Promise<boolean> {
    try {
      return await this.env.DEVICE_DO.getByName(member.deviceId).matchesTokenHash(member.tokenHash);
    } catch {
      return false;
    }
  }

  /** Arms one timer for the earliest lease expiry or generation recheck. */
  private async schedule(): Promise<void> {
    const now = Date.now();
    const checkMs = this.checkMs;
    let next: number | null = null;
    for (const { member } of this.activeParticipants()) {
      const check = (this.checkedAt.get(member.deviceId) ?? now) + checkMs;
      const candidate = Math.min(member.leaseUntil, check);
      next = next === null ? candidate : Math.min(next, candidate);
    }
    if (next === null) return;
    await this.ctx.storage.setAlarm(Math.max(next, now + 250));
  }

  private disconnect(ws: WebSocket, code: number, reason: string): void {
    const member = this.participants?.find((p) => p.socket === ws)?.member ?? this.attachment(ws);
    const alreadyRetired = member?.retired;
    this.retire(ws, member, code, reason);
    if (!member || alreadyRetired) return;

    const active = this.activeParticipants();
    // A closing socket may already have been replaced before the close event was delivered.
    if (active.some((participant) => sameEndpoint(participant.member, member))) return;
    for (const participant of active) {
      if (arePeers(participant.member, member)) {
        this.retire(participant.socket, participant.member, 1000, "Peer disconnected from relay");
      }
    }
  }

  private retire(ws: WebSocket, member: RelayAttachment | null, code: number, reason: string): void {
    // The replacement flag must survive hibernation and be visible to later close/error events.
    this.participants = undefined;
    if (member && !member.retired) {
      member.retired = true;
      ws.serializeAttachment(member);
    }
    closeSocket(ws, code, reason);
  }

  private activeParticipants(): Participant[] {
    if (this.participants) return this.participants;
    const participants: Participant[] = [];
    for (const socket of this.ctx.getWebSockets()) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      const member = this.attachment(socket);
      if (member && !member.retired) participants.push({ socket, member });
    }
    this.participants = participants;
    return participants;
  }

  private attachment(ws: WebSocket): RelayAttachment | null {
    const value: unknown = ws.deserializeAttachment();
    if (!isObject(value) || !isDeviceId(value.deviceId) || !isDeviceId(value.peerId) ||
        value.deviceId === value.peerId || !isRelayRole(value.role) ||
        typeof value.tokenHash !== "string" || value.tokenHash.length === 0 ||
        typeof value.leaseUntil !== "number" || !Number.isFinite(value.leaseUntil)) return null;
    return {
      deviceId: value.deviceId, peerId: value.peerId, role: value.role,
      tokenHash: value.tokenHash, leaseUntil: value.leaseUntil,
      batched: value.batched === true,
      retired: value.retired === true ? true : undefined,
    };
  }
}
