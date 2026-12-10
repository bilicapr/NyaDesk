import { auditLog, devicePrefix } from "../audit";
import { invalidDeviceToken } from "../auth";
import { isPairingCode, pickPairingShard } from "../pairing/codes";
import { fail, type Env, type JsonObject } from "../types";
import { trustedClientIp } from "./client_ip";
import { respond } from "./protocol";
import { bearerJsonRoute } from "./route";

type PairingHandler = (
  env: Env, deviceId: string, body: JsonObject, ip: string | null,
) => Promise<Response>;

function pairingRoute(event: "pairing_create" | "pairing_lookup", handle: PairingHandler) {
  return bearerJsonRoute(async ({ request, env, bearer, body }) => {
    const ip = trustedClientIp(request, env);
    if (!(await env.DEVICE_DO.getByName(bearer.deviceId).authorize(bearer.token))) {
      auditLog(event, "fail", { device: bearer.deviceId, ip, reason: "TOKEN_INVALID" });
      return respond(invalidDeviceToken());
    }

    // Quotas must be shared across all code shards, hence the dedicated `rate` object.
    const guard = await env.PAIRING_DO.getByName("rate").guard(bearer.deviceId, ip);
    if (!guard.ok) {
      auditLog(event, "fail", { device: bearer.deviceId, ip, reason: guard.error.code });
      return respond(guard);
    }
    return handle(env, bearer.deviceId, body, ip);
  });
}

export const createPairing = pairingRoute("pairing_create", async (env, deviceId, { code, ttl_ms: ttlMs, renew }, ip) => {
  const mode = code === undefined ? "generated" : "custom";
  if ((code !== undefined && !isPairingCode(code)) || (renew === true && code === undefined)) {
    auditLog("pairing_create", "fail", { device: deviceId, ip, mode, reason: "PAIR_CODE_INVALID" });
    return respond(fail("PAIR_CODE_INVALID", "Custom pairing code must contain six ASCII letters or digits", 400));
  }
  if ((ttlMs !== undefined && (typeof ttlMs !== "number" || !Number.isFinite(ttlMs))) ||
      (renew !== undefined && typeof renew !== "boolean")) {
    auditLog("pairing_create", "fail", { device: deviceId, ip, mode, reason: "SIGNAL_REJECTED" });
    return respond(fail("SIGNAL_REJECTED", "Invalid pairing options", 400));
  }

  // Both operations use the code's first character. Numeric codes keep their existing shards.
  const shard = code?.[0] ?? pickPairingShard();
  const result = await env.PAIRING_DO.getByName(`shard-${shard}`).create(deviceId, shard, { code, ttlMs, renew });
  auditLog("pairing_create", result.ok ? "ok" : "fail", result.ok
    ? { device: deviceId, ip, mode }
    : { device: deviceId, ip, mode, reason: result.error.code });
  return respond(result);
});

export const lookupPairing = pairingRoute("pairing_lookup", async (env, deviceId, { code }, ip) => {
  if (!isPairingCode(code)) {
    auditLog("pairing_lookup", "fail", { device: deviceId, ip, reason: "PAIR_CODE_INVALID" });
    return respond(fail("PAIR_CODE_INVALID", "Invalid pairing code", 404));
  }
  const result = await env.PAIRING_DO.getByName(`shard-${code[0]}`).lookup(code);
  auditLog("pairing_lookup", result.ok ? "ok" : "fail", result.ok
    ? { device: deviceId, ip, target: devicePrefix(result.value.device_id) }
    : { device: deviceId, ip, reason: result.error.code });
  return respond(result);
});
