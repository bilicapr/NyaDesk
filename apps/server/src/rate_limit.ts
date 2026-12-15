const RATE_WINDOW_MS = 60_000;
const MAX_SOURCE_LENGTH = 64;
// A scope that stops failing is forgotten after this long, so a device or
// address that made one typo an hour ago does not carry a level forever.
const PENALTY_DECAY_MS = 10 * 60_000;

/**
 * Address headers (`CF-Connecting-IP`, `X-Real-IP`, …) are only worth anything
 * when a proxy in front of this service overwrites them; a direct caller can
 * send any value and opt out of the per-source quota. The HTTP layer therefore
 * only passes an address here after the deployment named the header its own
 * entry point owns, and it passes `null` otherwise.
 *
 * `null` means "no address we can trust": only the device and global quotas
 * apply. Filling one shared bucket for every untrusted caller instead would let
 * a single caller exhaust it and lock everyone else out.
 */
export function normalizeSource(value: string | null | undefined): string | null {
  // Proxies append their own hops; the first entry is the client they saw.
  const address = value?.split(",")[0]?.trim() ?? "";
  if (!address || address.length > MAX_SOURCE_LENGTH || !/^[A-Za-z0-9.:_\-[\]]+$/.test(address)) return null;
  // IPv6 literals arrive in mixed case; one bucket per address must not depend on it.
  return address.toLowerCase();
}

export interface RateBucket {
  /** Bucket name; each bucket has its own sliding one-minute window. */
  scope: string;
  limit: number;
}

export interface RateLimits {
  buckets: RateBucket[];
  /**
   * Backoff scopes checked before the buckets. A scope listed here is refused
   * while its penalty window is still open, without consuming any bucket.
   */
  penaltyScopes?: string[];
}

export type RateVerdict =
  | { allowed: true }
  | { allowed: false; retryAfterMs?: number };

export interface PenaltyOptions {
  /** Consecutive failures needed before the first backoff applies. */
  threshold: number;
  /** First backoff step; doubles with every further consecutive failure. */
  baseMs: number;
  maxMs: number;
}

/**
 * Shared sliding-window quota plus exponential backoff for unauthenticated
 * guessing surfaces. Backoff state is keyed by scope so a caller cannot reset
 * its level by changing what it guesses, while a successful request can clear
 * the device-level scope.
 */
export class RateLimit {
  constructor(private readonly storage: DurableObjectStorage) {
    storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS rate_events (scope TEXT NOT NULL, at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS rate_events_scope ON rate_events(scope, at);
      CREATE INDEX IF NOT EXISTS rate_events_cleanup ON rate_events(at);
      CREATE TABLE IF NOT EXISTS rate_penalties (
        scope TEXT PRIMARY KEY,
        level INTEGER NOT NULL,
        until INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
    `);
  }

  /** Checks the backoff scopes and every bucket; records one event per bucket on allow. */
  take(limits: RateLimits, now: number): RateVerdict {
    const sql = this.storage.sql;
    return this.storage.transactionSync((): RateVerdict => {
      sql.exec("DELETE FROM rate_events WHERE at <= ?", now - RATE_WINDOW_MS);
      for (const scope of limits.penaltyScopes ?? []) {
        const [penalty] = sql.exec<{ until: number }>(
          "SELECT until FROM rate_penalties WHERE scope = ?", scope,
        ).toArray();
        if (penalty && penalty.until > now) {
          return { allowed: false, retryAfterMs: penalty.until - now };
        }
      }
      for (const { scope, limit } of limits.buckets) {
        const { count } = sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM rate_events WHERE scope = ? AND at > ?", scope, now - RATE_WINDOW_MS,
        ).one();
        if (count >= limit) return { allowed: false };
      }
      for (const { scope } of limits.buckets) sql.exec("INSERT INTO rate_events VALUES (?, ?)", scope, now);
      return { allowed: true };
    });
  }

  /** Count-only check for a bucket; records nothing. */
  wouldAllow(buckets: RateBucket[], now: number): boolean {
    const sql = this.storage.sql;
    for (const { scope, limit } of buckets) {
      const { count } = sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM rate_events WHERE scope = ? AND at > ?", scope, now - RATE_WINDOW_MS,
      ).one();
      if (count >= limit) return false;
    }
    return true;
  }

  /**
   * Records one failure for `scope`. Once `threshold` consecutive failures are
   * reached every further failure doubles the backoff from `baseMs`, capped at
   * `maxMs`. A pause longer than the decay window starts the count over.
   */
  penalize(scope: string, now: number, options: PenaltyOptions): void {
    const sql = this.storage.sql;
    this.storage.transactionSync(() => {
      const [row] = sql.exec<{ level: number; until: number; updated_at: number }>(
        "SELECT level, until, updated_at FROM rate_penalties WHERE scope = ?", scope,
      ).toArray();
      const level = row && now - row.updated_at <= PENALTY_DECAY_MS ? row.level + 1 : 1;
      let until = row?.until ?? 0;
      if (level >= options.threshold) {
        const steps = Math.min(level - options.threshold, 16);
        until = Math.max(until, now + Math.min(options.maxMs, options.baseMs * 2 ** steps));
      }
      sql.exec(
        "INSERT INTO rate_penalties (scope, level, until, updated_at) VALUES (?, ?, ?, ?) " +
          "ON CONFLICT(scope) DO UPDATE SET level = excluded.level, until = excluded.until, updated_at = excluded.updated_at",
        scope, level, until, now,
      );
    });
  }

  /** Clears one backoff scope, e.g. after a successful request from the same device. */
  clearPenalty(scope: string): void {
    this.storage.sql.exec("DELETE FROM rate_penalties WHERE scope = ?", scope);
  }

  prune(now: number): void {
    const sql = this.storage.sql;
    sql.exec("DELETE FROM rate_events WHERE at <= ?", now - RATE_WINDOW_MS);
    sql.exec("DELETE FROM rate_penalties WHERE MAX(until, updated_at + ?) <= ?", PENALTY_DECAY_MS, now);
  }

  nextExpiry(): number | null {
    const sql = this.storage.sql;
    const events = sql.exec<{ next: number | null }>(
      "SELECT MIN(at) + ? AS next FROM rate_events", RATE_WINDOW_MS,
    ).one().next;
    const penalties = sql.exec<{ next: number | null }>(
      "SELECT MIN(MAX(until, updated_at + ?)) + 1 AS next FROM rate_penalties", PENALTY_DECAY_MS,
    ).one().next;
    const next = Math.min(events ?? Infinity, penalties ?? Infinity);
    return Number.isFinite(next) ? next : null;
  }
}
