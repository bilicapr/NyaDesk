import { DurableObject } from "cloudflare:workers";
import { AlarmScheduler } from "./alarm";
import {
  CODE_COUNT_PER_SHARD, defaultPairingTtl, isPairingCode, pairingTtl, randomCode, type PairingOptions,
} from "./pairing/codes";
import { RateLimit, type RateBucket } from "./rate_limit";
import { fail, FIVE_MINUTES_MS, ok, type DeviceStatus, type Env, type Result } from "./types";

type PairingRow = { device_id: string; expires_at: number; reusable: number; consumed: number };

// Custom codes share the six-character namespace (and therefore the shard) of
// generated codes. Without a ceiling, authenticated devices can fill a numeric
// shard with reusable custom codes and starve generated codes (16 collisions
// in a row -> 503) for up to the maximum custom TTL.
const MAX_ACTIVE_CUSTOM_CODES_PER_DEVICE = 8;
const MAX_ACTIVE_CUSTOM_CODES_PER_SHARD = Math.floor(CODE_COUNT_PER_SHARD * 0.8);

// Pairing lookups are an authenticated guessing surface: a registered device
// can try ten codes a minute, so the code space must also survive an attacker
// registering many devices. Registration itself is unauthenticated, so it gets
// a per-address budget for each step and one global budget shared by all
// callers (at most REGISTRATION_GLOBAL_LIMIT registration writes a minute).
const PAIRING_DEVICE_LIMIT = 10;
const PAIRING_SOURCE_LIMIT = 30;
const REGISTRATION_GLOBAL_LIMIT = 600;
const REGISTRATION_SOURCE_LIMIT = 20;
// Failed guesses start backing off after a few misses, then double from one
// second up to five minutes. Legitimate callers rarely miss more than a couple
// of times, while an enumerator is slowed to a crawl. A success clears the
// device-scoped level; a pause longer than the RateLimit decay window resets it.
const FAILURE_BASE_MS = 1_000;
const FAILURE_MAX_MS = 300_000;
const PAIRING_DEVICE_FAILURE_THRESHOLD = 8;
const PAIRING_SOURCE_FAILURE_THRESHOLD = 20;
const REGISTRATION_FAILURE_THRESHOLD = 10;

export class PairingDO extends DurableObject<Env> {
  private readonly ttlMs: number;
  private readonly rateLimit: RateLimit;
  private readonly alarms: AlarmScheduler;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.ttlMs = defaultPairingTtl(env.PAIRING_TTL_MS);
    this.rateLimit = new RateLimit(ctx.storage);
    this.alarms = new AlarmScheduler(ctx.storage);
    ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS codes (
        code TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        reusable INTEGER NOT NULL DEFAULT 0,
        consumed INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS codes_expiry ON codes(expires_at);
    `);
    // Databases created before these columns existed need them added. Rows of
    // the old schema keep the old consume-on-lookup behaviour (consumed 0).
    const columns = new Set(
      ctx.storage.sql.exec<{ name: string }>("PRAGMA table_info(codes)").toArray().map((column) => column.name),
    );
    if (!columns.has("reusable")) {
      ctx.storage.sql.exec("ALTER TABLE codes ADD COLUMN reusable INTEGER NOT NULL DEFAULT 0");
    }
    if (!columns.has("consumed")) {
      ctx.storage.sql.exec("ALTER TABLE codes ADD COLUMN consumed INTEGER NOT NULL DEFAULT 0");
    }
  }

  /**
   * The HTTP handlers use one Durable Object named `rate` so the per-device and
   * per-source quotas are not divided by the pairing shard count. `source` is
   * `null` when the deployment did not vouch for any address header, which
   * leaves only the device bucket.
   */
  async guard(deviceId: string, source: string | null): Promise<Result<null>> {
    const buckets: RateBucket[] = [{ scope: `pair-device:${deviceId}`, limit: PAIRING_DEVICE_LIMIT }];
    const penaltyScopes = [`pair-fail-device:${deviceId}`];
    if (source !== null) {
      buckets.push({ scope: `pair-source:${source}`, limit: PAIRING_SOURCE_LIMIT });
      penaltyScopes.push(`pair-fail-source:${source}`);
    }
    const verdict = this.rateLimit.take({ buckets, penaltyScopes }, Date.now());
    await this.scheduleCleanup();
    return verdict.allowed ? ok(null) : fail("RATE_LIMITED", "Too many pairing requests", 429);
  }

  /** Records a failed guess against the requesting device and source address. */
  async recordPairingFailure(deviceId: string, source: string | null): Promise<void> {
    const now = Date.now();
    this.rateLimit.penalize(`pair-fail-device:${deviceId}`, now, {
      threshold: PAIRING_DEVICE_FAILURE_THRESHOLD, baseMs: FAILURE_BASE_MS, maxMs: FAILURE_MAX_MS,
    });
    if (source !== null) {
      this.rateLimit.penalize(`pair-fail-source:${source}`, now, {
        threshold: PAIRING_SOURCE_FAILURE_THRESHOLD, baseMs: FAILURE_BASE_MS, maxMs: FAILURE_MAX_MS,
      });
    }
    await this.scheduleCleanup();
  }

  /** A resolved lookup/create clears the device's failure streak, never the address-wide one. */
  async recordPairingSuccess(deviceId: string): Promise<void> {
    this.rateLimit.clearPenalty(`pair-fail-device:${deviceId}`);
    await this.scheduleCleanup();
  }

  /**
   * Unauthenticated registration budget. `operation` splits the per-address
   * bucket between begin and complete; the global bucket is shared by both so
   * the total rate of new device/challenge writes stays bounded even when an
   * attacker rotates addresses. `source` is null when the deployment did not
   * name a trusted address header, which leaves only the global bucket.
   */
  async guardRegistration(operation: "begin" | "complete", source: string | null): Promise<Result<null>> {
    const buckets: RateBucket[] = [{ scope: "register-global", limit: REGISTRATION_GLOBAL_LIMIT }];
    const penaltyScopes: string[] = [];
    if (source !== null) {
      buckets.push({ scope: `register-source:${operation}:${source}`, limit: REGISTRATION_SOURCE_LIMIT });
      penaltyScopes.push(`register-fail-source:${source}`);
    }
    const verdict = this.rateLimit.take({ buckets, penaltyScopes }, Date.now());
    await this.scheduleCleanup();
    return verdict.allowed ? ok(null) : fail("RATE_LIMITED", "Too many registration requests", 429);
  }

  /** Records a rejected registration attempt and escalates the address backoff. */
  async registrationFailed(source: string | null): Promise<void> {
    if (source !== null) {
      this.rateLimit.penalize(`register-fail-source:${source}`, Date.now(), {
        threshold: REGISTRATION_FAILURE_THRESHOLD, baseMs: FAILURE_BASE_MS, maxMs: FAILURE_MAX_MS,
      });
    }
    await this.scheduleCleanup();
  }

  /**
   * Registers a pairing code for `deviceId`. Without `options.code` a random
   * one-time code is generated. With it, the caller supplied a fixed custom
   * code, which stays reusable until it expires so the owner can hand it to
   * more than one person. `options.ttlMs` is clamped to what the refresh
   * policy can actually use.
   */
  async create(
    deviceId: string,
    shard: string,
    options: PairingOptions,
  ): Promise<Result<{ code: string; expires_at: number }>> {
    const now = Date.now();
    const expires_at = now + pairingTtl(options.ttlMs, this.ttlMs);
    const fixed = options.code;
    // Generated codes still use the original numeric shards. Fixed codes can
    // also use letter shards; their exact case is part of the SQLite key.
    if (fixed === undefined ? !/^[0-9]$/.test(shard) : !isPairingCode(fixed) || fixed[0] !== shard) {
      return fail("PAIR_CODE_INVALID", "Invalid pairing code or shard", 400);
    }
    const result = this.ctx.storage.transactionSync(() => {
      if (fixed !== undefined) {
        // Never let one device overwrite another device's code. DO storage is
        // single-threaded, so this read-then-write cannot race.
        const [owner] = this.ctx.storage.sql.exec<{ device_id: string; reusable: number; consumed: number }>(
          "SELECT device_id, reusable, consumed FROM codes WHERE code = ?", fixed,
        ).toArray();
        if (owner && owner.device_id !== deviceId) {
          return fail("PAIR_CODE_TAKEN", "That pairing code is already in use", 409);
        }
        // Consumed one-time codes keep a row until the expiry grace passes, so
        // renewing (or plainly re-creating) the same string is refused instead
        // of silently resurrecting a code a successful pairing already burned.
        if (owner?.consumed) {
          return fail("PAIR_CODE_EXPIRED", "Pairing code is no longer valid", 410);
        }
        // Renewing an already-consumed one-time code must not resurrect it;
        // the caller then mints a fresh one instead.
        if (!owner && options.renew) {
          return fail("PAIR_CODE_INVALID", "Pairing code is no longer valid", 404);
        }
        // Every custom-code write, including renewing an existing code, is
        // budgeted per device and per shard. The row being renewed is excluded
        // from the counts so refreshing it does not need a free slot, while an
        // expired-but-uncleaned owner row can no longer be used to bypass the
        // quota. The generated path is never limited.
        if (this.customCodeQuotaExceeded(deviceId, fixed, now)) {
          return fail("RATE_LIMITED", "Custom pairing code capacity reached", 429);
        }
        const reusable = owner ? owner.reusable : 1;
        this.ctx.storage.sql.exec(
          "INSERT OR REPLACE INTO codes (code, device_id, expires_at, reusable, consumed) VALUES (?, ?, ?, ?, 0)",
          fixed, deviceId, expires_at, reusable,
        );
        return ok({ code: fixed, expires_at });
      }
      for (let attempts = 0; attempts < 16; attempts++) {
        const code = randomCode(shard);
        const [inserted] = this.ctx.storage.sql.exec(
          "INSERT OR IGNORE INTO codes (code, device_id, expires_at, reusable, consumed) VALUES (?, ?, ?, 0, 0) RETURNING code",
          code, deviceId, expires_at,
        ).toArray();
        if (inserted) return ok({ code, expires_at });
      }
      return fail("RATE_LIMITED", "Pairing code capacity reached", 503);
    });
    await this.scheduleCleanup();
    return result;
  }

  /** Counts active custom codes per device and per shard before a new row is minted. */
  private customCodeQuotaExceeded(deviceId: string, code: string, now: number): boolean {
    const sql = this.ctx.storage.sql;
    const perDevice = sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM codes WHERE device_id = ? AND reusable = 1 AND expires_at > ? AND code <> ?",
      deviceId, now, code,
    ).one().count;
    if (perDevice >= MAX_ACTIVE_CUSTOM_CODES_PER_DEVICE) return true;
    const perShard = sql.exec<{ count: number }>(
      "SELECT COUNT(*) AS count FROM codes WHERE reusable = 1 AND expires_at > ? AND substr(code, 1, 1) = ? AND code <> ?",
      now, code[0], code,
    ).one().count;
    return perShard >= MAX_ACTIVE_CUSTOM_CODES_PER_SHARD;
  }

  async lookup(code: string): Promise<Result<DeviceStatus>> {
    if (!isPairingCode(code)) return fail("PAIR_CODE_INVALID", "Invalid pairing code", 404);
    try {
      const [pairing] = this.ctx.storage.sql.exec<PairingRow>(
        "SELECT device_id, expires_at, reusable, consumed FROM codes WHERE code = ?", code,
      ).toArray();
      // A consumed one-time code is spent for good; its row only survives so a
      // renewal can be refused explicitly.
      if (!pairing || pairing.consumed) {
        return fail("PAIR_CODE_INVALID", "Invalid or consumed pairing code", 404);
      }
      if (pairing.expires_at <= Date.now()) {
        this.ctx.storage.sql.exec("DELETE FROM codes WHERE code = ?", code);
        return fail("PAIR_CODE_EXPIRED", "Pairing code expired", 410);
      }

      // Read the device first: consuming before this await burned the code even
      // when the status read failed, forcing the owner to mint a new one.
      const device = await this.env.DEVICE_DO.getByName(pairing.device_id).status();
      if (!device) return fail("PAIR_CODE_INVALID", "Pairing device is unavailable", 404);

      // One-time codes burn on first successful use; a custom code the owner
      // published has to keep working for everyone they hand it to.
      if (!pairing.reusable && !this.consume(code, pairing)) {
        // A concurrent lookup or a renewal changed the row while the status was
        // being read, so only the request that saw it unchanged may report it.
        return fail("PAIR_CODE_INVALID", "Invalid or consumed pairing code", 404);
      }
      return ok(device);
    } finally {
      await this.scheduleCleanup();
    }
  }

  /**
   * Conditional consumption: the row must still be exactly the record that was
   * read and unexpired when the transaction runs, so concurrent lookups keep
   * exactly one winner. No `RETURNING` row means another request won the race.
   * The row is marked instead of deleted so a later renewal of the same string
   * is rejected with an explicit error.
   */
  private consume(code: string, pairing: PairingRow): boolean {
    const now = Date.now();
    const [winner] = this.ctx.storage.transactionSync(() => this.ctx.storage.sql.exec(
      "UPDATE codes SET consumed = 1 WHERE code = ? AND device_id = ? AND expires_at = ? " +
        "AND consumed = 0 AND expires_at > ? RETURNING code",
      code, pairing.device_id, pairing.expires_at, now,
    ).toArray());
    if (winner) return true;
    // Losing the race may leave a row that expired meanwhile; lookups must not
    // keep reporting it as valid. A renewed, replaced or consumed row is left alone.
    this.ctx.storage.sql.exec(
      "DELETE FROM codes WHERE code = ? AND consumed = 0 AND expires_at <= ?", code, now,
    );
    return false;
  }

  async alarm(): Promise<void> {
    // A repeated alarm is harmless: every step is keyed by time and deletes
    // only rows that are still expired, so nothing is applied twice.
    this.alarms.fired();
    const now = Date.now();
    this.rateLimit.prune(now);
    // Keep expired codes briefly so lookups can distinguish expiry from an
    // unknown code and renewals can refuse a consumed string.
    this.ctx.storage.sql.exec("DELETE FROM codes WHERE expires_at <= ?", now - FIVE_MINUTES_MS);
    await this.scheduleCleanup();
  }

  private async scheduleCleanup(): Promise<void> {
    const codeExpiry = this.ctx.storage.sql.exec<{ next: number | null }>(
      "SELECT MIN(expires_at) + ? AS next FROM codes", FIVE_MINUTES_MS,
    ).one().next;
    const next = Math.min(codeExpiry ?? Infinity, this.rateLimit.nextExpiry() ?? Infinity);
    if (Number.isFinite(next)) await this.alarms.schedule(next);
  }
}
