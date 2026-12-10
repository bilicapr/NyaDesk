import { fail } from "./types";

const BASE32 = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const DEVICE_ID = new RegExp(`^[${BASE32}]{9}$`);
const TOKEN = new RegExp(`^Bearer ([${BASE32}]{9})\\.([A-Za-z0-9_-]{43})$`, "i");
const encoder = new TextEncoder();

export function isDeviceId(value: unknown): value is string {
  return typeof value === "string" && DEVICE_ID.test(value) && value.length === 9;
}

export interface DeviceBearer {
  deviceId: string;
  token: string;
}

export function readBearer(request: Request): DeviceBearer | null {
  const match = TOKEN.exec(request.headers.get("Authorization") ?? "");
  if (!match || !isDeviceId(match[1])) return null;
  return { deviceId: match[1], token: `${match[1]}.${match[2]}` };
}

export function invalidDeviceToken() {
  return fail("TOKEN_INVALID", "Missing or invalid device token", 401);
}

export function decodeBase64(value: unknown, size: number): Uint8Array<ArrayBuffer> | null {
  if (typeof value !== "string" || value.length !== 4 * Math.ceil(size / 3)) return null;
  try {
    const bytes = atob(value);
    if (bytes.length !== size || btoa(bytes) !== value) return null;
    return Uint8Array.from(bytes, (character) => character.charCodeAt(0));
  } catch {
    return null;
  }
}

function randomBase64(): string {
  return btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32))));
}

export function makeChallenge(): string {
  return randomBase64();
}

export function makeToken(deviceId: string): string {
  const secret = randomBase64().replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  return `${deviceId}.${secret}`;
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export async function hashToken(token: string): Promise<string> {
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(token))));
}

export function tokenMatches(expected: unknown, actual: string): boolean {
  if (typeof expected !== "string" || expected.length !== actual.length) return false;
  const stored = encoder.encode(expected);
  const presented = encoder.encode(actual);
  return stored.byteLength === presented.byteLength && crypto.subtle.timingSafeEqual(stored, presented);
}

export async function publicKeyIdentity(publicKey: Uint8Array<ArrayBuffer>): Promise<{
  deviceId: string;
  fingerprint: string;
}> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", publicKey));
  let deviceId = "";
  for (let offset = 0; offset < 45; offset += 5) {
    const byte = offset >> 3;
    const shift = 11 - (offset & 7);
    const slot = ((digest[byte] << 8) | digest[byte + 1]) >> shift;
    deviceId += BASE32[slot & 31];
  }
  return { deviceId, fingerprint: hex(digest) };
}

export async function verifyRegistration(
  pubkeyB64: string,
  deviceId: string,
  challengeB64: string,
  signature: Uint8Array<ArrayBuffer>,
): Promise<boolean> {
  const publicKey = decodeBase64(pubkeyB64, 32);
  if (!publicKey) return false;
  try {
    const key = await crypto.subtle.importKey("raw", publicKey, "Ed25519", false, ["verify"]);
    const message = encoder.encode(`NyaDesk-register:${deviceId}:${challengeB64}`);
    return await crypto.subtle.verify("Ed25519", key, signature, message);
  } catch {
    return false;
  }
}
