import { fail, type Env } from "../types";
import { beginRegistration, completeRegistration, revokeToken } from "./devices";
import { createPairing, lookupPairing } from "./pairings";
import { respond } from "./protocol";
import type { Route } from "./route";
import { relaySocket, signalingSocket } from "./sockets";

const VERSION = "0.2.0";
const routes: ReadonlyMap<string, Route> = new Map([
  ["/v1/health", { method: "GET", handle: () => Response.json({ ok: true, version: VERSION }) }],
  ["/v1/devices/begin", beginRegistration],
  ["/v1/devices/complete", completeRegistration],
  ["/v1/token/revoke", revokeToken],
  ["/v1/pairings", createPairing],
  ["/v1/pairings/lookup", lookupPairing],
  ["/v1/ws", signalingSocket],
  ["/v1/relay", relaySocket],
]);

export async function fetchRequest(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const route = routes.get(url.pathname);
  if (!route) return respond(fail("SIGNAL_REJECTED", "Route not found", 404));
  if (request.method !== route.method) {
    return respond(fail("SIGNAL_REJECTED", "Method not allowed", 405), { Allow: route.method });
  }

  try {
    // Preserve upgrade responses as-is; the await also catches an async DO/RPC failure.
    return await route.handle({ request, env, url });
  } catch {
    // Use the known route only. The URL query, credentials and exception may contain client data.
    console.error("Signaling route failed", route.method, url.pathname);
    return respond(fail("SIGNAL_REJECTED", "Internal signaling error", 500));
  }
}
