const LIMIT_WINDOW_MS = 60_000;
const DEVICE_LIMIT = 10;
const SOURCE_LIMIT = 30;
const MAX_SOURCE_LENGTH = 64;

/**
 * Address headers (`CF-Connecting-IP`, `X-Real-IP`, …) are only worth anything
 * when a proxy in front of this service overwrites them; a direct caller can
 * send any value and opt out of the per-source quota. The HTTP layer therefore
 * only passes an address here after the deployment named the header its own
 * entry point owns, and it passes `null` otherwise.
 *
 * `null` means "no address we can trust": the quota then stays device-scoped.
 * Filling one shared bucket for every untrusted caller instead would let a
 * single caller exhaust it and lock everyone else out.
 */
export function normalizeSource(value: string | null | undefined): string | null {
  // Proxies append their own hops; the first entry is the client they saw.
  const address = value?.split(",")[0]?.trim() ?? "";
  if (!address || address.length > MAX_SOURCE_LENGTH || !/^[A-Za-z0-9.:_\-[\]]+$/.test(address)) return null;
  // IPv6 literals arrive in mixed case; one bucket per address must not depend on it.
  return address.toLowerCase();
}

export class PairingRateLimit {
  constructor(private readonly storage: DurableObjectStorage) {
    storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS rate_events (scope TEXT NOT NULL, at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS rate_events_scope ON rate_events(scope, at);
      CREATE INDEX IF NOT EXISTS rate_events_cleanup ON rate_events(at);
    `);
  }

  takeSlot(deviceId: string, source: string | null, now: number): boolean {
    const sql = this.storage.sql;
    const buckets: [string, number][] = [[`device:${deviceId}`, DEVICE_LIMIT]];
    if (source !== null) buckets.push([`source:${source}`, SOURCE_LIMIT]);
    return this.storage.transactionSync(() => {
      for (const [scope, limit] of buckets) {
        const { count } = sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM rate_events WHERE scope = ? AND at > ?", scope, now - LIMIT_WINDOW_MS,
        ).one();
        if (count >= limit) return false;
      }
      for (const [scope] of buckets) sql.exec("INSERT INTO rate_events VALUES (?, ?)", scope, now);
      return true;
    });
  }

  prune(now: number): void {
    this.storage.sql.exec("DELETE FROM rate_events WHERE at <= ?", now - LIMIT_WINDOW_MS);
  }

  nextExpiry(): number | null {
    return this.storage.sql.exec<{ next: number | null }>(
      "SELECT MIN(at) + ? AS next FROM rate_events", LIMIT_WINDOW_MS,
    ).one().next;
  }
}
