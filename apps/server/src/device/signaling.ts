import { isObject, MAX_MESSAGE_BYTES, type JsonObject } from "../types";

const encoder = new TextEncoder();
export type SignalMessage = JsonObject & { type: string };

type ParsedFrame = { ok: true; message: SignalMessage }
  | { ok: false; error: string; closeCode: number };

export function isOversized(text: string): boolean {
  // UTF-8 needs at most three bytes per UTF-16 code unit, including lone surrogates.
  if (text.length * 3 <= MAX_MESSAGE_BYTES) return false;
  return text.length > MAX_MESSAGE_BYTES || encoder.encode(text).byteLength > MAX_MESSAGE_BYTES;
}

export function parseFrame(raw: string | ArrayBuffer): ParsedFrame {
  if (typeof raw !== "string") return { ok: false, error: "Expected JSON text", closeCode: 1003 };
  if (isOversized(raw)) return { ok: false, error: "Message exceeds 64 KiB", closeCode: 1009 };

  let message: unknown;
  try {
    message = JSON.parse(raw);
  } catch {
    return { ok: false, error: "Invalid JSON message", closeCode: 1007 };
  }
  if (!isSignalMessage(message)) {
    return { ok: false, error: "Expected a JSON message with a type", closeCode: 1007 };
  }
  return { ok: true, message };
}

function isSignalMessage(value: unknown): value is SignalMessage {
  return isObject(value) && typeof value.type === "string";
}

function isCandidate(value: unknown): boolean {
  return isObject(value) && typeof value.addr === "string" && value.addr.length > 0 &&
    (value.family === "ipv4" || value.family === "ipv6") &&
    (value.type === "srflx" || value.type === "host");
}

export function isSignalPayload(value: unknown): value is JsonObject {
  if (!isObject(value) || typeof value.session_id !== "string" || value.session_id.length === 0) return false;
  switch (value.kind) {
    case "offer":
    case "answer":
      return Array.isArray(value.candidates) && value.candidates.every(isCandidate) &&
        typeof value.cert_fingerprint === "string" &&
        (value.kind === "answer" || typeof value.password_required === "boolean");
    case "candidate":
      return isCandidate(value.candidate);
    case "relay":
      return true;
    case "reject":
      return typeof value.reason === "string";
    default:
      return false;
  }
}
