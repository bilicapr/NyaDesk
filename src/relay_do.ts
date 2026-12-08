import { DurableObject } from "cloudflare:workers";
import { invalidDeviceToken, isDeviceId, readBearer } from "./auth";
import { respond, upgradeRequired } from "./http/protocol";
import { isRelayRole, readRelayTarget, type RelayTarget } from "./relay/protocol";
import { fail, isObject, type Env } from "./types";
import { closeSocket, isWebSocketUpgrade, upgradeSocket } from "./websocket";

const MAX_RELAY_PACKET_BYTES = 4096;

interface RelayAttachment {
  deviceId: string;
  peerId: string;
  role: RelayTarget["role"];
  retired?: true;
}

interface Participant {
  socket: WebSocket;
  member: RelayAttachment;
}

function sameEndpoint(a: RelayAttachment, b: RelayAttachment): boolean {
  return a.role === b.role && a.deviceId === b.deviceId && a.peerId === b.peerId;
}

function arePeers(a: RelayAttachment, b: RelayAttachment): boolean {
  return a.role !== b.role && a.deviceId === b.peerId && a.peerId === b.deviceId;
}

/** Forwards opaque QUIC datagrams for one authenticated device pair without durable writes. */
export class RelayDO extends DurableObject<Env> {
  fetch(request: Request): Response {
    // The Worker authenticates the token before forwarding to this room.
    const bearer = readBearer(request);
    if (!bearer) return respond(invalidDeviceToken());
    if (!isWebSocketUpgrade(request)) return upgradeRequired();
    const target = readRelayTarget(new URL(request.url).searchParams, bearer.deviceId);
    if (!target) return respond(fail("SIGNAL_REJECTED", "Invalid relay session parameters", 400));

    const member: RelayAttachment = { deviceId: bearer.deviceId, peerId: target.peerId, role: target.role };
    const active = this.activeParticipants();
    if (active.some((participant) => !sameEndpoint(participant.member, member) && !arePeers(participant.member, member))) {
      return respond(fail("AUTH_FAILED", "Relay peer mismatch", 403));
    }

    // Confirm ownership of the room before changing any existing socket.
    const response = upgradeSocket(this.ctx, member);
    for (const participant of active) {
      if (sameEndpoint(participant.member, member)) {
        this.retire(participant.socket, participant.member, 1000, "Replaced by newer relay socket");
      }
    }
    return response;
  }

  webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): void {
    if (typeof message === "string" || ws.readyState !== WebSocket.OPEN) return;
    const sender = this.attachment(ws);
    if (!sender) {
      closeSocket(ws, 1008, "Missing relay attachment");
      return;
    }
    if (sender.retired) return;
    if (message.byteLength === 0 || message.byteLength > MAX_RELAY_PACKET_BYTES) {
      this.disconnect(ws, 1009, "Relay packet must be 1 to 4096 bytes");
      return;
    }

    for (const { socket, member } of this.activeParticipants()) {
      if (!arePeers(sender, member)) continue;
      try {
        socket.send(message);
      } catch {
        this.disconnect(socket, 1011, "Relay send failed");
      }
    }
  }

  webSocketClose(ws: WebSocket, code: number, reason: string): void {
    this.disconnect(ws, code, reason);
  }

  webSocketError(ws: WebSocket): void {
    this.disconnect(ws, 1011, "Relay socket error");
  }

  private disconnect(ws: WebSocket, code: number, reason: string): void {
    const member = this.attachment(ws);
    this.retire(ws, member, code, reason);
    if (!member || member.retired) return;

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
    if (member && !member.retired) ws.serializeAttachment({ ...member, retired: true });
    closeSocket(ws, code, reason);
  }

  private activeParticipants(): Participant[] {
    const participants: Participant[] = [];
    for (const socket of this.ctx.getWebSockets()) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      const member = this.attachment(socket);
      if (member && !member.retired) participants.push({ socket, member });
    }
    return participants;
  }

  private attachment(ws: WebSocket): RelayAttachment | null {
    const value: unknown = ws.deserializeAttachment();
    if (!isObject(value) || !isDeviceId(value.deviceId) || !isDeviceId(value.peerId) ||
        value.deviceId === value.peerId || !isRelayRole(value.role)) return null;
    return { deviceId: value.deviceId, peerId: value.peerId, role: value.role, retired: value.retired === true ? true : undefined };
  }
}
