/**
 * Structured security audit log.
 *
 * One JSON object per line with the event, a device prefix, a client address
 * prefix, the outcome and a timestamp. Callers must never pass tokens, pairing
 * codes, full addresses or other secrets here; `devicePrefix`/`ipPrefix` keep
 * identifiers short enough to be useful without being directly replayable.
 */
export interface AuditDetails {
  device?: string | null;
  ip?: string | null;
  reason?: string;
  [key: string]: unknown;
}

/** First characters of a device ID: enough to correlate, not to authenticate. */
export function devicePrefix(deviceId: string | null | undefined): string | undefined {
  if (typeof deviceId !== "string" || deviceId.length === 0) return undefined;
  return deviceId.slice(0, 4);
}

/** Truncates IPv4 to /24 and IPv6 to its first three groups (a /48). */
export function ipPrefix(address: string | null | undefined): string | undefined {
  if (typeof address !== "string" || address.length === 0) return undefined;
  if (address.includes(":")) {
    // Only the groups before `::` are guaranteed to be network prefix; the
    // groups after it are host bits and must not be logged.
    const head = address.includes("::") ? address.split("::")[0] : address;
    const groups = head.split(":").filter((group) => group.length > 0).slice(0, 3);
    return groups.length > 0 ? `${groups.join(":")}::/48` : undefined;
  }
  const octets = address.split(".");
  return octets.length === 4 ? `${octets[0]}.${octets[1]}.${octets[2]}.0/24` : undefined;
}

export function auditLog(event: string, result: "ok" | "fail", details: AuditDetails = {}): void {
  const entry: Record<string, unknown> = { event, result, timestamp: new Date().toISOString() };
  const device = devicePrefix(details.device);
  const ip = ipPrefix(details.ip);
  if (device !== undefined) entry.device = device;
  if (ip !== undefined) entry.ip = ip;
  if (details.reason !== undefined) entry.reason = details.reason;
  for (const [key, value] of Object.entries(details)) {
    if (key !== "device" && key !== "ip" && key !== "reason" && value !== undefined) entry[key] = value;
  }
  console.log(JSON.stringify(entry));
}
