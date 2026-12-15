import assert from "node:assert/strict";
import { webcrypto } from "node:crypto";
import { api, success } from "./http.mjs";

const alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";

export async function identity() {
  const { publicKey, privateKey } = await webcrypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  const bytes = Buffer.from(await webcrypto.subtle.exportKey("raw", publicKey));
  const digest = Buffer.from(await webcrypto.subtle.digest("SHA-256", bytes));
  const bits = [...digest].map((byte) => byte.toString(2).padStart(8, "0")).join("");
  const device_id = Array.from({ length: 9 }, (_, i) => alphabet[Number.parseInt(bits.slice(i * 5, i * 5 + 5), 2)]).join("");
  assert.match(device_id, /^[2-9A-HJ-NP-Z]{9}$/);
  return { privateKey, device_id, pubkey_b64: bytes.toString("base64"), fingerprint: digest.toString("hex") };
}

export function begin(device, device_id = device.device_id, ip) {
  return api("/v1/devices/begin", { device_id, pubkey_b64: device.pubkey_b64 }, undefined, ip);
}

export async function completion(device, challenge_b64, name, signingKey = device.privateKey) {
  const message = new TextEncoder().encode(`NyaDesk-register:${device.device_id}:${challenge_b64}`);
  const signature_b64 = Buffer.from(await webcrypto.subtle.sign("Ed25519", signingKey, message)).toString("base64");
  return { device_id: device.device_id, challenge_b64, signature_b64, name, platform: "windows" };
}

export async function register(device, name, ip) {
  const started = Date.now();
  const { challenge_b64, expires_at } = success(await begin(device, device.device_id, ip));
  assert.equal(Buffer.from(challenge_b64, "base64").length, 32);
  assert.ok(expires_at >= started + 300_000 && expires_at <= Date.now() + 300_000);
  const proof = await completion(device, challenge_b64, name);
  const result = success(await api("/v1/devices/complete", proof, undefined, ip));
  assert.equal(result.device_id, device.device_id);
  assert.equal(typeof result.device_token, "string");
  return { token: result.device_token, proof };
}
