import { DurableObject } from "cloudflare:workers";
import { isDeviceId, readBearer } from "./auth";
import { protocolError, type Env } from "./types";

const MAX_RELAY_PACKET_BYTES = 4096;

interface RelayAttachment {
  deviceId: string;
  peerId: string;
  role: "client" | "host";
}

/**
 * RelayDO transparently forwards opaque, end-to-end TLS 1.3 encrypted QUIC
 * datagrams (as binary WebSocket frames) between a single authenticated
 * client/host pair when direct UDP hole punching fails (e.g. symmetric NAT).
 * Zero durable storage writes are performed.
 */
export class RelayDO extends DurableObject<Env> {
  async fetch(request: Request): Promise<Response> {
    const bearer = readBearer(request);
    if (!bearer) {
      return Response.json(protocolError("TOKEN_INVALID", "Missing or invalid device token"), { status: 401 });
    }
    const url = new URL(request.url);
    const role = url.searchParams.get("role");
    const peerId = url.searchParams.get("peer");
    if ((role !== "client" && role !== "host") || !isDeviceId(peerId) || peerId === bearer.deviceId) {
      return Response.json(protocolError("SIGNAL_REJECTED", "Invalid relay role or peer"), { status: 400 });
    }

    const existing = this.ctx.getWebSockets();
    for (const ws of existing) {
      const att = this.attachment(ws);
      if (!att) continue;
      if (att.role === role) {
        this.closeSocket(ws, 1000, "Replaced by newer relay socket");
      } else if (att.deviceId !== peerId || att.peerId !== bearer.deviceId) {
        return Response.json(protocolError("AUTH_FAILED", "Relay peer mismatch"), { status: 403 });
      }
    }

    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server);
    const att: RelayAttachment = { deviceId: bearer.deviceId, peerId, role };
    server.serializeAttachment(att);
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message === "string") {
      // Ignore unexpected text frames on binary QUIC relay tunnel.
      return;
    }
    if (message.byteLength === 0 || message.byteLength > MAX_RELAY_PACKET_BYTES) {
      this.closeSocket(ws, 1009, "Relay packet exceeds 4 KiB limit");
      return;
    }
    const sender = this.attachment(ws);
    if (!sender) {
      this.closeSocket(ws, 1008, "Missing relay attachment");
      return;
    }
    for (const peer of this.ctx.getWebSockets()) {
      if (peer === ws || peer.readyState !== WebSocket.OPEN) continue;
      const att = this.attachment(peer);
      if (att && att.role !== sender.role && att.deviceId === sender.peerId && att.peerId === sender.deviceId) {
        try {
          peer.send(message);
        } catch {
          this.closeSocket(peer, 1011, "Relay send failed");
        }
      }
    }
  }

  async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    this.teardown(ws, code === 1005 ? 1000 : code, reason);
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    this.teardown(ws, 1011, "Relay socket error");
  }

  private teardown(closedWs: WebSocket, code: number, reason: string): void {
    this.closeSocket(closedWs, code, reason);
    for (const other of this.ctx.getWebSockets()) {
      if (other !== closedWs) {
        this.closeSocket(other, 1000, "Peer disconnected from relay");
      }
    }
  }

  private attachment(ws: WebSocket): RelayAttachment | null {
    return (ws.deserializeAttachment() as RelayAttachment | null) ?? null;
  }

  private closeSocket(ws: WebSocket, code: number, reason?: string): void {
    try {
      ws.close(code, reason);
    } catch {
      // Already closed.
    }
  }
}
