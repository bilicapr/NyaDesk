import { auditLog, devicePrefix } from "../audit";
import { invalidDeviceToken } from "../auth";
import { readRelayTarget } from "../relay/protocol";
import { relayLeaseMs, relayRoomName } from "../relay_do";
import { fail } from "../types";
import { trustedClientIp } from "./client_ip";
import { respond } from "./protocol";
import { webSocketRoute } from "./route";

export const signalingSocket = webSocketRoute(({ request, env, bearer }) =>
  env.DEVICE_DO.getByName(bearer.deviceId).fetch(request));

export const relaySocket = webSocketRoute(async ({ request, env, url, bearer }) => {
  const ip = trustedClientIp(request, env);
  if (!env.RELAY_DO || env.RELAY_ENABLED === "false") {
    auditLog("relay_join", "fail", { device: bearer.deviceId, ip, reason: "RELAY_UNAVAILABLE" });
    return respond(fail("RELAY_UNAVAILABLE", "Relay transport is disabled", 503));
  }
  const target = readRelayTarget(url.searchParams, bearer.deviceId);
  if (!target) {
    auditLog("relay_join", "fail", { device: bearer.deviceId, ip, reason: "SIGNAL_REJECTED" });
    return respond(fail("SIGNAL_REJECTED", "Invalid relay session parameters", 400));
  }

  // Authenticate before letting a caller address a relay room at all.
  if (!(await env.DEVICE_DO.getByName(bearer.deviceId).authorize(bearer.token))) {
    auditLog("relay_join", "fail", { device: bearer.deviceId, ip, reason: "TOKEN_INVALID" });
    return respond(invalidDeviceToken());
  }
  // Address the room by session and the sorted device pair so a session ID alone
  // cannot pick a room another pair already owns.
  const room = relayRoomName(target.sessionId, bearer.deviceId, target.peerId);
  // Quota every admitted join before the room is touched: a device can only
  // hold a bounded number of active rooms and join at a bounded rate, whatever
  // u64 session ID it chooses.
  if (!(await env.DEVICE_DO.getByName(bearer.deviceId).reserveRelay(room, relayLeaseMs(env)))) {
    auditLog("relay_join", "fail", {
      device: bearer.deviceId, ip, peer: devicePrefix(target.peerId), role: target.role, reason: "RATE_LIMITED",
    });
    return respond(fail("RATE_LIMITED", "Too many relay rooms or join attempts", 429));
  }
  const response = await env.RELAY_DO.getByName(room).fetch(request);
  // The room accepts the complementary pair only; any other answer is a refusal.
  auditLog("relay_join", response.status === 101 ? "ok" : "fail", response.status === 101
    ? { device: bearer.deviceId, ip, peer: devicePrefix(target.peerId), role: target.role }
    : { device: bearer.deviceId, ip, peer: devicePrefix(target.peerId), role: target.role, reason: `room_${response.status}` });
  return response;
});
