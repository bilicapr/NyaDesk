import { auditLog } from "../audit";
import { decodeBase64, isDeviceId, publicKeyIdentity } from "../auth";
import { fail } from "../types";
import { trustedClientIp } from "./client_ip";
import { respond } from "./protocol";
import { bearerJsonRoute, jsonRoute } from "./route";

// Registration is unauthenticated, so every check that does not need device
// storage runs here, before `env.DEVICE_DO.get` instantiates a device object
// and its SQLite database. The DO repeats the checks for its own callers.

export const beginRegistration = jsonRoute(async ({ request, env, body }) => {
  const ip = trustedClientIp(request, env);
  // Registration is unauthenticated: every request spends the shared global
  // budget and, when the deployment vouches for an address header, that
  // address's per-step budget before any device storage is touched.
  const rate = env.PAIRING_DO.getByName("rate");
  const guard = await rate.guardRegistration("begin", ip);
  if (!guard.ok) {
    auditLog("register_begin", "fail", { ip, reason: guard.error.code });
    return respond(guard);
  }
  const { device_id } = body;
  const claimed = typeof device_id === "string" ? device_id : undefined;
  if (!isDeviceId(device_id)) {
    auditLog("register_begin", "fail", { device: claimed, ip, reason: "AUTH_FAILED" });
    return respond(fail("AUTH_FAILED", "Invalid device ID", 400));
  }
  // Derive the ID from the presented key: a caller without a key hash matching
  // the claimed device ID cannot make this ID exist on the storage layer.
  const pubkey = decodeBase64(body.pubkey_b64, 32);
  if (!pubkey) {
    auditLog("register_begin", "fail", { device: device_id, ip, reason: "AUTH_FAILED" });
    return respond(fail("AUTH_FAILED", "Invalid Ed25519 public key", 400));
  }
  if ((await publicKeyIdentity(pubkey)).deviceId !== device_id) {
    auditLog("register_begin", "fail", { device: device_id, ip, reason: "AUTH_FAILED" });
    return respond(fail("AUTH_FAILED", "Public key does not match device ID", 400));
  }
  const result = await env.DEVICE_DO.getByName(device_id).begin(device_id, body.pubkey_b64);
  if (!result.ok) {
    auditLog("register_begin", "fail", { device: device_id, ip, reason: result.error.code });
    // A capacity refusal is ours, not the caller's fault; only rejected
    // attempts feed the address backoff.
    if (result.error.code !== "RATE_LIMITED") await rate.registrationFailed(ip);
  }
  return respond(result);
});

export const completeRegistration = jsonRoute(async ({ request, env, body }) => {
  const ip = trustedClientIp(request, env);
  const rate = env.PAIRING_DO.getByName("rate");
  const guard = await rate.guardRegistration("complete", ip);
  if (!guard.ok) {
    auditLog("register_complete", "fail", { ip, reason: guard.error.code });
    return respond(guard);
  }
  const { device_id, challenge_b64, signature_b64, name, platform } = body;
  const claimed = typeof device_id === "string" ? device_id : undefined;
  if (!isDeviceId(device_id)) {
    auditLog("register_complete", "fail", { device: claimed, ip, reason: "AUTH_FAILED" });
    return respond(fail("AUTH_FAILED", "Invalid device ID", 400));
  }
  // Mirrors DeviceCredentials.complete so a malformed completion is rejected
  // without instantiating the DO.
  if (!decodeBase64(challenge_b64, 32) || !decodeBase64(signature_b64, 64) ||
      typeof name !== "string" || typeof platform !== "string") {
    auditLog("register_complete", "fail", { device: device_id, ip, reason: "AUTH_FAILED" });
    return respond(fail("AUTH_FAILED", "Invalid registration response", 400));
  }
  const result = await env.DEVICE_DO.getByName(device_id).complete(device_id, body);
  if (!result.ok) {
    auditLog("register_complete", "fail", { device: device_id, ip, reason: result.error.code });
    await rate.registrationFailed(ip);
  }
  return respond(result);
});

export const revokeToken = bearerJsonRoute(async ({ request, env, bearer }) => {
  const ip = trustedClientIp(request, env);
  const result = await env.DEVICE_DO.getByName(bearer.deviceId).revoke(bearer.token);
  auditLog("token_revoke", result.ok ? "ok" : "fail", result.ok
    ? { device: bearer.deviceId, ip }
    : { device: bearer.deviceId, ip, reason: result.error.code });
  return respond(result);
});
