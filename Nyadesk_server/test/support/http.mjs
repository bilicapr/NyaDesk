import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import http from "node:http";
import https from "node:https";

export const base = new URL(process.env.SIGNAL_URL ?? "http://127.0.0.1:8787");

export function webSocketUrl(path) {
  const url = new URL(path, base);
  url.protocol = base.protocol === "https:" ? "wss:" : "ws:";
  return url;
}

export async function requestJson(path, options) {
  const response = await fetch(new URL(path, base), { signal: AbortSignal.timeout(10_000), ...options });
  assert.match(response.headers.get("Content-Type") ?? "", /^application\/json\b/);
  return { status: response.status, headers: response.headers, body: await response.json() };
}

export function api(path, body, token, ip) {
  const headers = {};
  if (body !== undefined) headers["Content-Type"] = "application/json";
  if (token) headers.Authorization = `Bearer ${token}`;
  // Tests that would otherwise exhaust the shared IP quota can use their own address.
  if (ip) headers["CF-Connecting-IP"] = ip;
  return requestJson(path, {
    method: body === undefined ? "GET" : "POST", headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

export function success(result) {
  assert.equal(result.status, 200, result.body.message);
  return result.body;
}

export function failure(result, status, code) {
  assert.equal(result.status, status, result.body.message);
  assert.equal(result.body.type, "error");
  assert.equal(result.body.code, code);
}

export function rejectedUpgrade(path, token) {
  return new Promise((resolve, reject) => {
    const client = base.protocol === "https:" ? https : http;
    const headers = {
      Connection: "Upgrade", Upgrade: "websocket", "Sec-WebSocket-Version": "13",
      "Sec-WebSocket-Key": randomBytes(16).toString("base64"),
    };
    if (token) headers.Authorization = `Bearer ${token}`;
    const request = client.get(new URL(path, base), { headers, signal: AbortSignal.timeout(5000) }, async (response) => {
      try {
        assert.match(response.headers["content-type"] ?? "", /^application\/json\b/);
        let text = "";
        for await (const chunk of response.setEncoding("utf8")) text += chunk;
        resolve({ status: response.statusCode, body: JSON.parse(text) });
      } catch (error) {
        reject(error);
      }
    });
    request.on("error", reject);
    request.on("upgrade", (_response, socket) => {
      socket.destroy();
      reject(new Error("WebSocket unexpectedly upgraded"));
    });
  });
}
