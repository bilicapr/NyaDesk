import { normalizeSource } from "../pairing/rate_limit";
import type { Env } from "../types";

/**
 * Deployment knob that is not part of the shared `Env` surface: the name of the
 * client-address header this deployment's own entry point (TLS terminator or
 * edge) overwrites, e.g. `CF-Connecting-IP`. Unset means no header is trusted.
 */
type ClientAddressEnv = Env & { TRUSTED_CLIENT_IP_HEADER?: string };

/**
 * Resolves the quota/audit source address.
 *
 * A direct caller can send every address header itself, so trusting one by
 * default would let anyone spread requests over unlimited buckets. Only the
 * header the deployment explicitly names is read; everything else is ignored.
 * The Workers API exposes no peer address, so an untrusted deployment has no
 * connection-layer address to fall back on and gets `null`.
 */
export function trustedClientIp(request: Request, env: Env): string | null {
  const header = (env as ClientAddressEnv).TRUSTED_CLIENT_IP_HEADER;
  if (typeof header !== "string") return null;
  const name = header.trim();
  // `none` lets a compose/CLI default stay explicit without enabling trust.
  if (!name || /^(none|false|off)$/i.test(name) || !/^[A-Za-z0-9-]{1,64}$/.test(name)) return null;
  return normalizeSource(request.headers.get(name));
}
