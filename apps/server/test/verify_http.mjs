import assert from "node:assert/strict";
import { failure, requestJson } from "./support/http.mjs";

export async function verifyHttp() {
  failure(await requestJson("/v1/unknown"), 404, "SIGNAL_REJECTED");
  const wrongMethod = await requestJson("/v1/devices/begin");
  failure(wrongMethod, 405, "SIGNAL_REJECTED");
  assert.equal(wrongMethod.headers.get("Allow"), "POST");

  const auth = { Authorization: `Bearer 23456789A.${"A".repeat(43)}` };
  for (const path of ["/v1/ws", "/v1/relay"]) {
    failure(await requestJson(path), 401, "TOKEN_INVALID");
    // workerd strips the hop-by-hop Upgrade header on a non-101 response.
    failure(await requestJson(path, { headers: auth }), 426, "SIGNAL_REJECTED");
  }

  const headers = { "Content-Type": "Application/JSON; charset=UTF-8" };
  const post = (body, options) => requestJson("/v1/devices/begin", { method: "POST", headers, body, ...options });
  failure(await requestJson("/v1/pairings", { method: "POST", headers, body: "{" }), 401, "TOKEN_INVALID");
  failure(await post("{}", { headers: { "Content-Type": "text/plain" } }), 400, "SIGNAL_REJECTED");
  for (const body of [undefined, "null", "[]", "{", Buffer.from([0x7b, 0xff, 0x7d])]) {
    failure(await post(body), 400, "SIGNAL_REJECTED");
  }

  const empty = '{"pad":"🍃"}';
  const exactLimit = `{"pad":"${"a".repeat(65_536 - Buffer.byteLength(empty))}🍃"}`;
  const buffer = Buffer.from(exactLimit);
  assert.equal(buffer.byteLength, 65_536);
  // The body reaches device validation, rather than being rejected as too large or malformed.
  failure(await post(buffer), 400, "AUTH_FAILED");
  failure(await post(`${exactLimit} `), 413, "SIGNAL_REJECTED");

  // Async iterables are sent without Content-Length; count bytes while reading the stream.
  async function* chunks(extraByte) {
    // Split the final UTF-8 code point between chunks.
    yield buffer.subarray(0, -4);
    yield buffer.subarray(-4);
    if (extraByte) yield Buffer.from(" ");
  }
  failure(await post(chunks(false), { duplex: "half" }), 400, "AUTH_FAILED");
  failure(await post(chunks(true), { duplex: "half" }), 413, "SIGNAL_REJECTED");
  console.log("PASS HTTP route/method separation, auth/upgrade checks, JSON shape, UTF-8 and 64 KiB streaming limit");
}
