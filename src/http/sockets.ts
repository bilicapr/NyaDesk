import { invalidDeviceToken } from "../auth";
import { readRelayTarget } from "../relay/protocol";
import { fail } from "../types";
import { respond } from "./protocol";
import { webSocketRoute } from "./route";

export const signalingSocket = webSocketRoute(({ request, env, bearer }) =>
  env.DEVICE_DO.getByName(bearer.deviceId).fetch(request));

export const relaySocket = webSocketRoute(async ({ request, env, url, bearer }) => {
  if (!env.RELAY_DO || env.RELAY_ENABLED === "false") {
    return respond(fail("RELAY_UNAVAILABLE", "Relay transport is disabled", 503));
  }
  const target = readRelayTarget(url.searchParams, bearer.deviceId);
  if (!target) return respond(fail("SIGNAL_REJECTED", "Invalid relay session parameters", 400));

  // Authenticate before letting a caller address a relay room at all.
  if (!(await env.DEVICE_DO.getByName(bearer.deviceId).authorize(bearer.token))) {
    return respond(invalidDeviceToken());
  }
  return env.RELAY_DO.getByName(target.sessionId).fetch(request);
});
