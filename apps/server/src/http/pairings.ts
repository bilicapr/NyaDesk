import { invalidDeviceToken } from "../auth";
import { isPairingCode, pickPairingShard } from "../pairing/codes";
import { normalizeSource } from "../pairing/rate_limit";
import { fail, type Env, type JsonObject } from "../types";
import { respond } from "./protocol";
import { bearerJsonRoute } from "./route";

/**
 * Deployment knob that is not part of the shared `Env` surface: the name of the
 * client-address header this deployment's own entry point (TLS terminator or
 * edge) overwrites, e.g. `CF-Connecting-IP`. Unset means no header is trusted.
 */
type PairingEnv = Env & { TRUSTED_CLIENT_IP_HEADER?: string };

/**
 * Resolves the quota source address.
 *
 * A direct caller can send every address header itself, so trusting one by
 * default would let anyone spread pairing attempts over unlimited buckets.
 * Only the header the deployment explicitly names is read; everything else is
 * ignored. The Workers API exposes no peer address, so an untrusted deployment
 * has no connection-layer address to fall back on and gets a `null` source:
 * the quota then stays device-scoped instead of collapsing into one shared
 * bucket that a single caller could exhaust.
 */
function trustedSource(request: Request, env: Env): string | null {
  const header = (env as PairingEnv).TRUSTED_CLIENT_IP_HEADER;
  if (typeof header !== "string") return null;
  const name = header.trim();
  // `none` lets a compose/CLI default stay explicit without enabling trust.
  if (!name || /^(none|false|off)$/i.test(name) || !/^[A-Za-z0-9-]{1,64}$/.test(name)) return null;
  return normalizeSource(request.headers.get(name));
}

function pairingRoute(handle: (env: Env, deviceId: string, body: JsonObject) => Promise<Response>) {
  return bearerJsonRoute(async ({ request, env, bearer, body }) => {
    if (!(await env.DEVICE_DO.getByName(bearer.deviceId).authorize(bearer.token))) {
      return respond(invalidDeviceToken());
    }

    // Quotas must be shared across all code shards, hence the dedicated `rate` object.
    const guard = await env.PAIRING_DO.getByName("rate").guard(bearer.deviceId, trustedSource(request, env));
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
