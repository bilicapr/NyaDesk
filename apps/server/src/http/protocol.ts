import { fail, isObject, MAX_MESSAGE_BYTES, ok, type JsonObject, type Result } from "../types";

export function respond(result: Result<unknown>, headers?: HeadersInit): Response {
  return result.ok
    ? Response.json(result.value, { headers })
    : Response.json(result.error, { status: result.status, headers });
}

export function upgradeRequired(): Response {
  return respond(fail("SIGNAL_REJECTED", "Expected a WebSocket upgrade", 426), { Upgrade: "websocket" });
}

export async function readJson(request: Request): Promise<Result<JsonObject>> {
  const invalid = fail("SIGNAL_REJECTED", "Expected an application/json object", 400);
  const mediaType = request.headers.get("Content-Type")?.split(";", 1)[0].trim().toLowerCase();
  const { body } = request;
  if (mediaType !== "application/json" || !body || body.locked) return invalid;

  const tooLarge = fail("SIGNAL_REJECTED", "Request exceeds 64 KiB", 413);
  const length = request.headers.get("Content-Length");
  if (length !== null && /^\d+$/.test(length) && Number(length) > MAX_MESSAGE_BYTES) {
    void body.cancel().catch(() => {});
    return tooLarge;
  }

  const reader = body.getReader();
  const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });
  let size = 0;
  let text = "";
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_MESSAGE_BYTES) {
        // Do not let a transport cancellation failure override the 413 response.
        void reader.cancel().catch(() => {});
        return tooLarge;
      }
      text += decoder.decode(value, { stream: true });
    }
    const parsed: unknown = JSON.parse(text + decoder.decode());
    return isObject(parsed) ? ok(parsed) : invalid;
  } catch {
    void reader.cancel().catch(() => {});
    return invalid;
  } finally {
    reader.releaseLock();
  }
}
