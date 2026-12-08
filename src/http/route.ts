import { invalidDeviceToken, readBearer, type DeviceBearer } from "../auth";
import type { Env, JsonObject } from "../types";
import { isWebSocketUpgrade } from "../websocket";
import { readJson, respond, upgradeRequired } from "./protocol";

interface RequestContext {
  request: Request;
  url: URL;
  env: Env;
}

type WithBody = { body: JsonObject };
type WithBearer = { bearer: DeviceBearer };
type Handler<Context extends RequestContext = RequestContext> = (context: Context) => Response | Promise<Response>;

export interface Route {
  method: "GET" | "POST";
  handle: Handler;
}

function withJson<Context extends RequestContext>(handle: Handler<Context & WithBody>): Handler<Context> {
  return async (context) => {
    const result = await readJson(context.request);
    return result.ok ? handle({ ...context, body: result.value }) : respond(result);
  };
}

// This validates the header format only. The domain handler/DO authenticates the token.
function withBearer(handle: Handler<RequestContext & WithBearer>): Handler {
  return (context) => {
    const bearer = readBearer(context.request);
    return bearer ? handle({ ...context, bearer }) : respond(invalidDeviceToken());
  };
}

export function jsonRoute(handle: Handler<RequestContext & WithBody>): Route {
  return { method: "POST", handle: withJson(handle) };
}

export function bearerJsonRoute(handle: Handler<RequestContext & WithBearer & WithBody>): Route {
  return { method: "POST", handle: withBearer(withJson(handle)) };
}

export function webSocketRoute(handle: Handler<RequestContext & WithBearer>): Route {
  return {
    method: "GET",
    handle: withBearer((context) => isWebSocketUpgrade(context.request) ? handle(context) : upgradeRequired()),
  };
}
