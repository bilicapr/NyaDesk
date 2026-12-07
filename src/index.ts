import { isDeviceId, readBearer } from "./auth";
import {
  fail, isObject, MAX_MESSAGE_BYTES, ok, protocolError,
  type Env, type JsonObject, type Result,
} from "./types";

export { DeviceDO } from "./device_do";
export { PairingDO } from "./pairing_do";
export { RelayDO } from "./relay_do";

const VERSION = "0.2.0";
const RATE_SINGLETON = "rate";
const SESSION_ID_PATTERN = /^[1-9]\d{0,19}$/;

function pickPairingShard(): string {
  const b = new Uint8Array(1);
  let v: number;
  do {
    crypto.getRandomValues(b);
    v = b[0];
  } while (v >= 250);
  return String(v % 10);
}

function respond(result: Result<unknown>): Response {
  return result.ok ? Response.json(result.value) : Response.json(result.error, { status: result.status });
}

async function jsonBody(request: Request): Promise<Result<JsonObject>> {
  const invalid = fail("SIGNAL_REJECTED", "Expected an application/json object", 400);
  const mediaType = request.headers.get("Content-Type")?.split(";", 1)[0].trim().toLowerCase();
  if (mediaType !== "application/json" || !request.body) return invalid;

  const reader = request.body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });
  let size = 0;
  let text = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_MESSAGE_BYTES) {
        await reader.cancel();
        return fail("SIGNAL_REJECTED", "Request exceeds 64 KiB", 413);
      }
      text += decoder.decode(value, { stream: true });
    }
    const parsed: unknown = JSON.parse(text + decoder.decode());
    return isObject(parsed) ? ok(parsed) : invalid;
  } catch {
    return invalid;
  } finally {
    reader.releaseLock();
  }
}

async function route(request: Request, env: Env): Promise<Response> {
  const { pathname } = new URL(request.url);
  const tokenError = fail("TOKEN_INVALID", "Missing or invalid device token", 401);
  switch (`${request.method} ${pathname}`) {
    case "GET /v1/health":
      return Response.json({ ok: true, version: VERSION });
    case "POST /v1/devices/begin":
    case "POST /v1/devices/complete": {
      const body = await jsonBody(request);
      if (!body.ok) return respond(body);
      const { device_id, pubkey_b64 } = body.value;
      if (!isDeviceId(device_id)) return respond(fail("AUTH_FAILED", "Invalid device ID", 400));
      const device = env.DEVICE_DO.getByName(device_id);
      return pathname.endsWith("/begin")
        ? respond(await device.begin(device_id, pubkey_b64))
        : respond(await device.complete(device_id, body.value));
    }
    case "GET /v1/ws": {
      const bearer = readBearer(request);
      if (!bearer) return respond(tokenError);
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
        return respond(fail("SIGNAL_REJECTED", "Expected a WebSocket upgrade", 426));
      }
      return env.DEVICE_DO.getByName(bearer.deviceId).fetch(request);
    }
    case "GET /v1/relay": {
      const bearer = readBearer(request);
      if (!bearer) return respond(tokenError);
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
        return respond(fail("SIGNAL_REJECTED", "Expected a WebSocket upgrade", 426));
      }
      if (!env.RELAY_DO || env.RELAY_ENABLED === "false") {
        return respond(fail("RELAY_UNAVAILABLE", "Relay transport is disabled", 503));
      }
      const url = new URL(request.url);
      const sessionId = url.searchParams.get("session_id") ?? "";
      const role = url.searchParams.get("role") ?? "";
      const peer = url.searchParams.get("peer") ?? "";
      if (!SESSION_ID_PATTERN.test(sessionId) || (role !== "client" && role !== "host") ||
          !isDeviceId(peer) || peer === bearer.deviceId) {
        return respond(fail("SIGNAL_REJECTED", "Invalid relay session parameters", 400));
      }
      if (!(await env.DEVICE_DO.getByName(bearer.deviceId).authorize(bearer.token))) {
        return respond(tokenError);
      }
      return env.RELAY_DO.getByName(sessionId).fetch(request);
    }
    case "POST /v1/token/revoke":
    case "POST /v1/pairings":
    case "POST /v1/pairings/lookup": {
      const bearer = readBearer(request);
      if (!bearer) return respond(tokenError);
      const body = await jsonBody(request);
      if (!body.ok) return respond(body);
      const device = env.DEVICE_DO.getByName(bearer.deviceId);
      if (pathname === "/v1/token/revoke") return respond(await device.revoke(bearer.token));
      if (!(await device.authorize(bearer.token))) return respond(tokenError);

      // Cloudflare sets this header at the edge. Keep a shared fallback for local requests.
      const ip = request.headers.get("CF-Connecting-IP") || "local";
      // Pairing codes are sharded for code-space headroom, but the rate limiter must
      // see every request: a per-shard counter would divide each quota by ten.
      const guard = await env.PAIRING_DO.getByName(RATE_SINGLETON).guard(bearer.deviceId, ip);
      if (!guard.ok) return respond(guard);

      if (pathname === "/v1/pairings") {
        const customCode = body.value.code;
        if (customCode !== undefined && (typeof customCode !== "string" || !/^\d{6}$/.test(customCode))) {
          return respond(fail("PAIR_CODE_INVALID", "Custom pairing code must be six digits", 400));
        }
        // A custom code lives in the shard named by its own first digit, so
        // lookup() reaches it without consulting another shard.
        const shard = customCode !== undefined ? customCode[0] : pickPairingShard();
        const rawTtl = body.value.ttl_ms;
        const ttlMs = typeof rawTtl === "number" && Number.isFinite(rawTtl) ? rawTtl : undefined;
        const pairings = env.PAIRING_DO.getByName(`shard-${shard}`);
        return respond(await pairings.create(bearer.deviceId, ip, shard, {
          ttlMs, code: customCode, renew: body.value.renew === true,
        }));
      }
      const rawCode = body.value.code;
      const shard = typeof rawCode === "string" && /^\d{6}$/.test(rawCode) ? rawCode[0] : "0";
      const pairings = env.PAIRING_DO.getByName(`shard-${shard}`);
      return respond(await pairings.lookup(bearer.deviceId, ip, rawCode));
    }
    default:
      return respond(fail("SIGNAL_REJECTED", "Route not found", 404));
  }
}

export default {
  async fetch(request, env): Promise<Response> {
    try {
      return await route(request, env);
    } catch (error) {
      console.error("Signaling request failed", error instanceof Error ? error.message : "Unexpected exception");
      return Response.json(protocolError("SIGNAL_REJECTED", "Internal signaling error"), { status: 500 });
    }
  },
} satisfies ExportedHandler<Env>;
