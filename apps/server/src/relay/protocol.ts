import { isDeviceId } from "../auth";

type Role = "client" | "host";
const SESSION_ID = /^[1-9][0-9]{0,19}$/;
const MAX_SESSION_ID = (1n << 64n) - 1n;

export interface RelayTarget {
  sessionId: string;
  role: Role;
  peerId: string;
}

export function isRelayRole(value: unknown): value is Role {
  return value === "client" || value === "host";
}

function singleParam(params: URLSearchParams, key: string): string | undefined {
  const values = params.getAll(key);
  return values.length === 1 ? values[0] : undefined;
}

export function readRelayTarget(params: URLSearchParams, deviceId: string): RelayTarget | null {
  const sessionId = singleParam(params, "session_id");
  const role = singleParam(params, "role");
  const peerId = singleParam(params, "peer");
  if (!sessionId || !SESSION_ID.test(sessionId) || BigInt(sessionId) > MAX_SESSION_ID ||
      !isRelayRole(role) || !isDeviceId(peerId) || peerId === deviceId) {
    return null;
  }
  return { sessionId, role, peerId };
}
