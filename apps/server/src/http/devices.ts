import { isDeviceId } from "../auth";
import type { DeviceDO } from "../device_do";
import { fail, type JsonObject, type Result } from "../types";
import { respond } from "./protocol";
import { bearerJsonRoute, jsonRoute } from "./route";

function registrationRoute(
  run: (device: DurableObjectStub<DeviceDO>, deviceId: string, body: JsonObject) => Promise<Result<unknown>>,
) {
  return jsonRoute(async ({ env, body }) => {
    const { device_id } = body;
    if (!isDeviceId(device_id)) return respond(fail("AUTH_FAILED", "Invalid device ID", 400));
    return respond(await run(env.DEVICE_DO.getByName(device_id), device_id, body));
  });
}

export const beginRegistration = registrationRoute((device, id, body) => device.begin(id, body.pubkey_b64));
export const completeRegistration = registrationRoute((device, id, body) => device.complete(id, body));
export const revokeToken = bearerJsonRoute(async ({ env, bearer }) =>
  respond(await env.DEVICE_DO.getByName(bearer.deviceId).revoke(bearer.token)));
