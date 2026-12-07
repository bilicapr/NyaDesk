import { DurableObject } from "cloudflare:workers";
import { fail, FIVE_MINUTES_MS, ok, type DeviceStatus, type Env, type Result } from "./types";

const LIMIT_WINDOW_MS = 60_000;
const DEVICE_LIMIT = 10;
const IP_LIMIT = 30;
const CODE_SPACE = 1_000_000;
const CODE_PATTERN = /^\d{6}$/;

// A code must outlive the refresh interval the client picked, otherwise it
// expires before the next rotation and the user is left with a dead code.
// Clients ask for at most 24h and add a five-minute grace period on top, so
// that is the ceiling. The five-minute default still applies when the request
// carries no ttl_ms at all.
const MIN_TTL_MS = 60_000;
const MAX_TTL_MS = 24 * 60 * 60_000 + FIVE_MINUTES_MS;

function clampTtl(requested: unknown, fallback: number): number {
  if (typeof requested !== "number" || !Number.isFinite(requested)) return fallback;
  return Math.min(MAX_TTL_MS, Math.max(MIN_TTL_MS, Math.round(requested)));
}

function randomCode(shardPrefix?: string): string {
  const random = new Uint32Array(1);
  if (shardPrefix && /^\d$/.test(shardPrefix)) {
    const subSpace = CODE_SPACE / 10;
    const limit = Math.floor(2 ** 32 / subSpace) * subSpace;
    do {
      crypto.getRandomValues(random);
    } while (random[0] >= limit);
    return shardPrefix + String(random[0] % subSpace).padStart(5, "0");
  }
  const limit = Math.floor(2 ** 32 / CODE_SPACE) * CODE_SPACE;
  do {
    crypto.getRandomValues(random);
  } while (random[0] >= limit);
  return String(random[0] % CODE_SPACE).padStart(6, "0");
}

export class PairingDO extends DurableObject<Env> {
  private readonly ttlMs: number;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    const localTtl = Number(env.PAIRING_TTL_MS);
    // The environment value comes from whoever deploys the worker, so it is
    // trusted to be short for local expiry tests; only per-request ttl_ms is
    // clamped to [1 minute, 24 hours] by clampTtl below.
    this.ttlMs = Number.isSafeInteger(localTtl) && localTtl > 0 && localTtl <= MAX_TTL_MS ? localTtl : FIVE_MINUTES_MS;
    ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS codes (
        code TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        reusable INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS codes_expiry ON codes(expires_at);
      CREATE TABLE IF NOT EXISTS rate_events (scope TEXT NOT NULL, at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS rate_events_scope ON rate_events(scope, at);
      CREATE INDEX IF NOT EXISTS rate_events_cleanup ON rate_events(at);
    `);
    // Databases created before custom codes existed lack the reusable flag;
    // their rows keep the old consume-on-lookup behaviour (default 0).
    const columns = new Set(
      ctx.storage.sql.exec<{ name: string }>("PRAGMA table_info(codes)").toArray().map((column) => column.name),
    );
    if (!columns.has("reusable")) {
      ctx.storage.sql.exec("ALTER TABLE codes ADD COLUMN reusable INTEGER NOT NULL DEFAULT 0");
    }
  }

  /**
   * Rate limits live in a single Durable Object named `rate` (see index.ts) so the
   * per-device and per-IP quotas are not divided by the pairing shard count.
   */
  async guard(deviceId: string, ip: string): Promise<Result<null>> {
    const now = Date.now();
    const allowed = this.ctx.storage.transactionSync(() => this.takeRateSlot(deviceId, ip, now));
    await this.scheduleCleanup();
    return allowed ? ok(null) : fail("RATE_LIMITED", "Too many pairing requests", 429);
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
    ip: string,
    shardPrefix?: string,
    options?: { ttlMs?: number; code?: string; renew?: boolean },
  ): Promise<Result<{ code: string; expires_at: number }>> {
    const expires_at = Date.now() + clampTtl(options?.ttlMs, this.ttlMs);
    const fixed = options?.code;
    if (fixed !== undefined && !CODE_PATTERN.test(fixed)) {
      return fail("PAIR_CODE_INVALID", "Custom pairing code must be six digits", 400);
    }
    const result = this.ctx.storage.transactionSync(() => {
      if (fixed !== undefined) {
        // Never let one device overwrite another device's code. DO storage is
        // single-threaded, so this read-then-write cannot race.
        const [owner] = this.ctx.storage.sql.exec<{ device_id: string; reusable: number }>(
          "SELECT device_id, reusable FROM codes WHERE code = ?", fixed,
        ).toArray();
        if (owner && owner.device_id !== deviceId) {
          return fail("PAIR_CODE_TAKEN", "That pairing code is already in use", 409);
        }
        // Renewing an already-consumed one-time code must not resurrect it;
        // the caller then mints a fresh one instead.
        if (!owner && options?.renew) {
          return fail("PAIR_CODE_INVALID", "Pairing code is no longer valid", 404);
        }
        const reusable = owner ? owner.reusable : 1;
        this.ctx.storage.sql.exec(
          "INSERT OR REPLACE INTO codes (code, device_id, expires_at, reusable) VALUES (?, ?, ?, ?)",
          fixed, deviceId, expires_at, reusable,
        );
        return ok({ code: fixed, expires_at });
      }
      for (let attempts = 0; attempts < 16; attempts++) {
        const code = randomCode(shardPrefix);
        const [inserted] = this.ctx.storage.sql.exec(
          "INSERT OR IGNORE INTO codes (code, device_id, expires_at, reusable) VALUES (?, ?, ?, 0) RETURNING code",
          code, deviceId, expires_at,
        ).toArray();
        if (inserted) return ok({ code, expires_at });
      }
      return fail("RATE_LIMITED", "Pairing code capacity reached", 503);
    });
    await this.scheduleCleanup();
    return result;
  }

  async lookup(requesterId: string, ip: string, code: unknown): Promise<Result<DeviceStatus>> {
    const now = Date.now();
    const target = this.ctx.storage.transactionSync(() => {
      if (typeof code !== "string" || code.length !== 6 || !CODE_PATTERN.test(code)) {
        return fail("PAIR_CODE_INVALID", "Invalid pairing code", 404);
      }
      const [pairing] = this.ctx.storage.sql.exec<{ device_id: string; expires_at: number; reusable: number }>(
        "SELECT device_id, expires_at, reusable FROM codes WHERE code = ?", code,
      ).toArray();
      if (!pairing) return fail("PAIR_CODE_INVALID", "Invalid or consumed pairing code", 404);
      if (pairing.expires_at <= now) {
        this.ctx.storage.sql.exec("DELETE FROM codes WHERE code = ?", code);
        return fail("PAIR_CODE_EXPIRED", "Pairing code expired", 410);
      }
      // One-time codes burn on first use; a custom code the owner published
      // has to keep working for everyone they hand it to.
      if (!pairing.reusable) this.ctx.storage.sql.exec("DELETE FROM codes WHERE code = ?", code);
      return ok(pairing.device_id);
    });
    await this.scheduleCleanup();
    if (!target.ok) return target;

    const device = await this.env.DEVICE_DO.getByName(target.value).status();
    return device ? ok(device) : fail("PAIR_CODE_INVALID", "Pairing device is unavailable", 404);
  }

  async alarm(): Promise<void> {
    const now = Date.now();
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM rate_events WHERE at <= ?", now - LIMIT_WINDOW_MS);
    // Keep expired codes briefly so lookups can distinguish expiry from an unknown code.
    sql.exec("DELETE FROM codes WHERE expires_at <= ?", now - FIVE_MINUTES_MS);
    await this.scheduleCleanup();
  }

  private takeRateSlot(deviceId: string, ip: string, now: number): boolean {
    const sql = this.ctx.storage.sql;
    const buckets = [[`device:${deviceId}`, DEVICE_LIMIT], [`ip:${ip}`, IP_LIMIT]] as const;
    for (const [scope, limit] of buckets) {
      const { count } = sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM rate_events WHERE scope = ? AND at > ?", scope, now - LIMIT_WINDOW_MS,
      ).one();
      if (count >= limit) return false;
    }
    for (const [scope] of buckets) sql.exec("INSERT INTO rate_events VALUES (?, ?)", scope, now);
    return true;
  }

  private async scheduleCleanup(): Promise<void> {
    const sql = this.ctx.storage.sql;
    const { next } = sql.exec<{ next: number | null }>(`
      SELECT MIN(deadline) AS next FROM (
        SELECT MIN(at) + ? AS deadline FROM rate_events
        UNION ALL
        SELECT MIN(expires_at) + ? AS deadline FROM codes
      )
    `, LIMIT_WINDOW_MS, FIVE_MINUTES_MS).one();
    if (next !== null) {
      const current = await this.ctx.storage.getAlarm();
      if (current === null || next < current) await this.ctx.storage.setAlarm(next);
    }
  }
}
