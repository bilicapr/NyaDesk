// Negotiated per WebSocket, never inferred from opaque QUIC bytes. Each
// datagram is prefixed by its unsigned big-endian 16-bit length, even alone.
export const BATCH_PROTOCOL = "nyadesk.relay.batch.v1";
const MAX_PACKET = 4096;
const MAX_COUNT = 16;

export function validRelayFrame(frame: ArrayBuffer, batched: boolean): boolean {
  if (!batched) return frame.byteLength > 0 && frame.byteLength <= MAX_PACKET;
  if (!frame.byteLength || frame.byteLength > MAX_COUNT * (MAX_PACKET + 2)) return false;
  const data = new DataView(frame);
  let count = 0;
  for (let pos = 0; pos < data.byteLength;) {
    if (++count > MAX_COUNT || pos + 2 > data.byteLength) return false;
    const size = data.getUint16(pos);
    pos += 2 + size;
    if (!size || size > MAX_PACKET || pos > data.byteLength) return false;
  }
  return true;
}

// Call only after validating the entire frame, including any trailing record.
export function sendRelayFrame(socket: WebSocket, frame: ArrayBuffer, fromBatch: boolean, toBatch: boolean): void {
  if (fromBatch === toBatch) {
    socket.send(frame);
  } else if (toBatch) {
    const single = new Uint8Array(frame.byteLength + 2);
    new DataView(single.buffer).setUint16(0, frame.byteLength);
    single.set(new Uint8Array(frame), 2);
    socket.send(single);
  } else {
    const data = new DataView(frame);
    for (let pos = 0; pos < data.byteLength;) {
      const size = data.getUint16(pos);
      socket.send(new Uint8Array(frame, pos + 2, size));
      pos += 2 + size;
    }
  }
}
