import type { DeviceDO } from "./device_do";
import type { PairingDO } from "./pairing_do";
import type { RelayDO } from "./relay_do";

export interface Env {
  DEVICE_DO: DurableObjectNamespace<DeviceDO>;
  PAIRING_DO: DurableObjectNamespace<PairingDO>;
  RELAY_DO?: DurableObjectNamespace<RelayDO>;
  // Optional Wrangler variable for local expiry tests; defaults to five minutes.
  PAIRING_TTL_MS?: string;
  // Set to "false" to disable symmetric-NAT QUIC WebSocket relay fallback.
  RELAY_ENABLED?: string;
}

export const PROTOCOL_VERSION = 1;
export const MAX_MESSAGE_BYTES = 64 * 1024;
export const FIVE_MINUTES_MS = 5 * 60_000;

export type JsonObject = Record<string, unknown>;

export function isObject(value: unknown): value is JsonObject {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export interface DeviceRecord {
  device_id: string;
  pubkey_b64: string;
  fingerprint: string;
  name: string;
  platform: string;
  tokenHash?: string;
}

export interface DeviceStatus {
  device_id: string;
  fingerprint: string;
  online: boolean;
}

export interface SocketSession {
  deviceId: string;
  sessionId: string;
  tokenHash: string;
  hello: boolean;
}

export type ErrorCode =
  | "AUTH_FAILED" | "TOKEN_INVALID" | "PAIR_CODE_INVALID" | "PAIR_CODE_EXPIRED" | "PAIR_CODE_TAKEN"
  | "DEVICE_OFFLINE" | "SIGNAL_REJECTED" | "RATE_LIMITED" | "PROTO_UNSUPPORTED"
  | "RELAY_UNAVAILABLE";

export interface ProtocolError {
  type: "error";
  code: ErrorCode;
  message: string;
}

export function protocolError(code: ErrorCode, message: string): ProtocolError {
  return { type: "error", code, message };
}

export type Result<T> = { ok: true; value: T }
  | { ok: false; error: ProtocolError; status: number };

export function ok<T>(value: T): Result<T> {
  return { ok: true, value };
}

export function fail(code: ErrorCode, message: string, status: number): Result<never> & { ok: false } {
  return { ok: false, error: protocolError(code, message), status };
}
