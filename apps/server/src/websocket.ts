export function isWebSocketUpgrade(request: Request): boolean {
  return request.method === "GET" && request.headers.get("Upgrade")?.toLowerCase() === "websocket";
}

export function upgradeSocket(ctx: DurableObjectState, attachment: object, protocol?: string): Response {
  const [client, server] = Object.values(new WebSocketPair());
  ctx.acceptWebSocket(server);
  server.serializeAttachment(attachment);
  const headers = protocol ? { "Sec-WebSocket-Protocol": protocol } : undefined;
  return new Response(null, { status: 101, webSocket: client, headers });
}

export function closeSocket(ws: WebSocket, code: number, reason: string): void {
  try {
    // 1005 (no code) and 1006 (abnormal closure) cannot be sent on the wire.
    ws.close(code === 1005 ? 1000 : code === 1006 ? 1011 : code, reason);
  } catch {
    // The transport may already have closed.
  }
}
