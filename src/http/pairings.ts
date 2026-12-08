import { invalidDeviceToken } from "../auth";
import { isPairingCode, pickPairingShard } from "../pairing/codes";
import { fail, type Env, type JsonObject } from "../types";
import { respond } from "./protocol";
import { bearerJsonRoute } from "./route";

function pairingRoute(handle: (env: Env, deviceId: string, body: JsonObject) => Promise<Response>) {
  return bearerJsonRoute(async ({ request, env, bearer, body }) => {
    if (!(await env.DEVICE_DO.getByName(bearer.deviceId).authorize(bearer.token))) {
      return respond(invalidDeviceToken());
    }

    // The edge/trusted proxy supplies this header. Quotas must be shared across all code shards.
    const ip = request.headers.get("CF-Connecting-IP") || "local";
    const guard = await env.PAIRING_DO.getByName("rate").guard(bearer.deviceId, ip);
    return guard.ok ? handle(env, bearer.deviceId, body) : respond(guard);
  });
}

export const createPairing = pairingRoute(async (env, deviceId, { code, ttl_ms: ttlMs, renew }) => {
  if ((code !== undefined && !isPairingCode(code)) || (renew === true && code === undefined)) {
    return respond(fail("PAIR_CODE_INVALID", "Custom pairing code must contain six ASCII letters or digits", 400));
  }
  if ((ttlMs !== undefined && (typeof ttlMs !== "number" || !Number.isFinite(ttlMs))) ||
      (renew !== undefined && typeof renew !== "boolean")) {
    return respond(fail("SIGNAL_REJECTED", "Invalid pairing options", 400));
  }

  // Both operations use the code's first character. Numeric codes keep their existing shards.
  const shard = code?.[0] ?? pickPairingShard();
  return respond(await env.PAIRING_DO.getByName(`shard-${shard}`).create(deviceId, shard, { code, ttlMs, renew }));
});

export const lookupPairing = pairingRoute(async (env, _deviceId, { code }) => {
  if (!isPairingCode(code)) return respond(fail("PAIR_CODE_INVALID", "Invalid pairing code", 404));
  return respond(await env.PAIRING_DO.getByName(`shard-${code[0]}`).lookup(code));
});
