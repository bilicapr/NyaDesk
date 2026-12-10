import { DurableObject } from "cloudflare:workers";
import { defaultPairingTtl, isPairingCode, pairingTtl, randomCode, type PairingOptions } from "./pairing/codes";
import { PairingRateLimit } from "./pairing/rate_limit";
import { fail, FIVE_MINUTES_MS, ok, type DeviceStatus, type Env, type Result } from "./types";

type PairingRow = { device_id: string; expires_at: number; reusable: number };

export class PairingDO extends DurableObject<Env> {
  private readonly ttlMs: number;
  private readonly rateLimit: PairingRateLimit;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.ttlMs = defaultPairingTtl(env.PAIRING_TTL_MS);
    this.rateLimit = new PairingRateLimit(ctx.storage);
    ctx.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS codes (
        code TEXT PRIMARY KEY,
        device_id TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        reusable INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS codes_expiry ON codes(expires_at);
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
   * The HTTP handlers use one Durable Object named `rate` so the per-device and
   * per-source quotas are not divided by the pairing shard count. `source` is
   * `null` when the deployment did not vouch for any address header, which
   * leaves only the device bucket.
   */
  async guard(deviceId: string, source: string | null): Promise<Result<null>> {
    const allowed = this.rateLimit.takeSlot(deviceId, source, Date.now());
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
    shard: string,
    options: PairingOptions,
  ): Promise<Result<{ code: string; expires_at: number }>> {
    const expires_at = Date.now() + pairingTtl(options.ttlMs, this.ttlMs);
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
        const [owner] = this.ctx.storage.sql.exec<{ device_id: string; reusable: number }>(
          "SELECT device_id, reusable FROM codes WHERE code = ?", fixed,
        ).toArray();
        if (owner && owner.device_id !== deviceId) {
          return fail("PAIR_CODE_TAKEN", "That pairing code is already in use", 409);
        }
        // Renewing an already-consumed one-time code must not resurrect it;
        // the caller then mints a fresh one instead.
        if (!owner && options.renew) {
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
        const code = randomCode(shard);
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

  async lookup(code: string): Promise<Result<DeviceStatus>> {
    if (!isPairingCode(code)) return fail("PAIR_CODE_INVALID", "Invalid pairing code", 404);
    try {
      const [pairing] = this.ctx.storage.sql.exec<PairingRow>(
        "SELECT device_id, expires_at, reusable FROM codes WHERE code = ?", code,
      ).toArray();
      if (!pairing) return fail("PAIR_CODE_INVALID", "Invalid or consumed pairing code", 404);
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
   */
  private consume(code: string, pairing: PairingRow): boolean {
    const now = Date.now();
    const [winner] = this.ctx.storage.transactionSync(() => this.ctx.storage.sql.exec(
      "DELETE FROM codes WHERE code = ? AND device_id = ? AND expires_at = ? AND expires_at > ? RETURNING code",
      code, pairing.device_id, pairing.expires_at, now,
    ).toArray());
    if (winner) return true;
    // Losing the race may leave a row that expired meanwhile; lookups must not
    // keep reporting it as valid. A renewed or replaced row is left alone.
    this.ctx.storage.sql.exec("DELETE FROM codes WHERE code = ? AND expires_at <= ?", code, now);
    return false;
  }

  async alarm(): Promise<void> {
    const now = Date.now();
    this.rateLimit.prune(now);
    // Keep expired codes briefly so lookups can distinguish expiry from an unknown code.
    this.ctx.storage.sql.exec("DELETE FROM codes WHERE expires_at <= ?", now - FIVE_MINUTES_MS);
    await this.scheduleCleanup();
  }

  private async scheduleCleanup(): Promise<void> {
    const codeExpiry = this.ctx.storage.sql.exec<{ next: number | null }>(
      "SELECT MIN(expires_at) + ? AS next FROM codes", FIVE_MINUTES_MS,
    ).one().next;
    const next = Math.min(codeExpiry ?? Infinity, this.rateLimit.nextExpiry() ?? Infinity);
    if (Number.isFinite(next)) {
      const current = await this.ctx.storage.getAlarm();
      if (current === null || next < current) await this.ctx.storage.setAlarm(next);
    }
  }
}
