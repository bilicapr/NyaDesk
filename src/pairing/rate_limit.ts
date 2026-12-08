const LIMIT_WINDOW_MS = 60_000;
const DEVICE_LIMIT = 10;
const IP_LIMIT = 30;

export class PairingRateLimit {
  constructor(private readonly storage: DurableObjectStorage) {
    storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS rate_events (scope TEXT NOT NULL, at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS rate_events_scope ON rate_events(scope, at);
      CREATE INDEX IF NOT EXISTS rate_events_cleanup ON rate_events(at);
    `);
  }

  takeSlot(deviceId: string, ip: string, now: number): boolean {
    const sql = this.storage.sql;
    const buckets = [[`device:${deviceId}`, DEVICE_LIMIT], [`ip:${ip}`, IP_LIMIT]] as const;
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
