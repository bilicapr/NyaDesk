import {
  decodeBase64, hashToken, invalidDeviceToken, makeChallenge, makeToken, publicKeyIdentity,
  tokenMatches, verifyRegistration,
} from "../auth";
import type { AlarmScheduler } from "../alarm";
import { fail, FIVE_MINUTES_MS, ok, type DeviceRecord, type JsonObject, type Result } from "../types";

const DEVICE_KEY = "device";
// Token checks run on every WebSocket frame. Keeping the hash under its own key
// means such a check reads 64 bytes instead of the whole device record (whose
// `name` can approach the 64 KiB request limit). Records written before this
// key existed are migrated on first use.
const TOKEN_HASH_KEY = "token_hash";
const MAX_PENDING_CHALLENGES = 32;

type PendingChallenge = {
  device_id: string;
  pubkey_b64: string;
  fingerprint: string;
  expires_at: number;
};

export class DeviceCredentials {
  // Only this DO mutates its token. Update the cache synchronously before
  // closing sessions; a new instance reads storage again after hibernation.
  private currentHash?: string;

  constructor(
    private readonly storage: DurableObjectStorage,
    private readonly onTokenChanged: (deviceId: string) => Promise<void>,
    private readonly alarms: AlarmScheduler,
  ) {
    storage.sql.exec(`CREATE TABLE IF NOT EXISTS challenges (
      challenge_b64 TEXT PRIMARY KEY,
      device_id TEXT NOT NULL,
      pubkey_b64 TEXT NOT NULL,
      fingerprint TEXT NOT NULL,
      expires_at INTEGER NOT NULL
    )`);
    // Challenges issued before rows carried a device ID keep working until
    // their five-minute expiry; only new rows are isolated by (device, key).
    const columns = new Set(
      storage.sql.exec<{ name: string }>("PRAGMA table_info(challenges)").toArray().map((column) => column.name),
    );
    if (!columns.has("device_id")) {
      storage.sql.exec("ALTER TABLE challenges ADD COLUMN device_id TEXT NOT NULL DEFAULT ''");
    }
  }

  record(): DeviceRecord | undefined {
    return this.storage.kv.get<DeviceRecord>(DEVICE_KEY);
  }

  matchesTokenHash(tokenHash: string): boolean {
    return tokenMatches(this.tokenHash(), tokenHash);
  }

  private tokenHash(): string | undefined {
    if (this.currentHash !== undefined) return this.currentHash;
    const stored = this.storage.kv.get<string>(TOKEN_HASH_KEY);
    if (stored !== undefined) {
      this.currentHash = stored;
      return stored;
    }
    const legacy = this.record()?.tokenHash;
    // One-time migration: after this write, frame checks stop loading the record.
    if (legacy !== undefined) this.storage.kv.put(TOKEN_HASH_KEY, legacy);
    this.currentHash = legacy;
    return legacy;
  }

  async authorize(token: string): Promise<boolean> {
    return this.matchesTokenHash(await hashToken(token));
  }

  async begin(deviceId: string, pubkeyB64: unknown): Promise<Result<{ challenge_b64: string; expires_at: number }>> {
    const pubkey = decodeBase64(pubkeyB64, 32);
    if (!pubkey || typeof pubkeyB64 !== "string") return fail("AUTH_FAILED", "Invalid Ed25519 public key", 400);
    const identity = await publicKeyIdentity(pubkey);
    if (deviceId !== identity.deviceId || !this.keyBelongsToDevice(pubkeyB64)) {
      return fail("AUTH_FAILED", "Public key does not match device ID", 400);
    }

    const now = Date.now();
    const sql = this.storage.sql;
    sql.exec("DELETE FROM challenges WHERE expires_at <= ?", now);
    if (sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM challenges").one().count >= MAX_PENDING_CHALLENGES) {
      // The cap bounds stored rows; it is not meant to lock a key out of its own
      // retries. A caller asking for another challenge for the same device and
      // public key evicts its own oldest pending one, so it can never exhaust
      // itself and then wait for expiry. Another device's rows (even ones that
      // somehow present the same key) are never touched, so challenges cannot
      // be evicted cross-device.
      const evicted = sql.exec(
        `DELETE FROM challenges WHERE challenge_b64 = (
           SELECT challenge_b64 FROM challenges WHERE device_id = ? AND pubkey_b64 = ?
           ORDER BY expires_at, rowid LIMIT 1
         ) AND device_id = ? RETURNING challenge_b64`, deviceId, pubkeyB64, deviceId,
      ).toArray().length > 0;
      if (!evicted) return fail("RATE_LIMITED", "Too many pending registration challenges", 429);
    }
    const challenge = { challenge_b64: makeChallenge(), expires_at: now + FIVE_MINUTES_MS };
    sql.exec("INSERT INTO challenges (challenge_b64, device_id, pubkey_b64, fingerprint, expires_at) VALUES (?, ?, ?, ?, ?)",
      challenge.challenge_b64, deviceId, pubkeyB64, identity.fingerprint, challenge.expires_at);
    await this.scheduleCleanup();
    return ok(challenge);
  }

  async complete(deviceId: string, input: JsonObject): Promise<Result<{ device_token: string; device_id: string }>> {
    const { challenge_b64, name, platform } = input;
    const signature = decodeBase64(input.signature_b64, 64);
    if (typeof challenge_b64 !== "string" || !decodeBase64(challenge_b64, 32) || !signature ||
        typeof name !== "string" || typeof platform !== "string") {
      return fail("AUTH_FAILED", "Invalid registration response", 400);
    }

    // Claim the nonce before awaiting crypto so concurrent completions cannot reuse it.
    // The row is deleted only when it belongs to this device (legacy rows carry
    // an empty device ID), so one caller cannot destroy another device's
    // pending challenge just by presenting its nonce.
    const [challenge] = this.storage.sql.exec<PendingChallenge>(
      "DELETE FROM challenges WHERE challenge_b64 = ? AND (device_id = ? OR device_id = '') " +
        "RETURNING device_id, pubkey_b64, fingerprint, expires_at", challenge_b64, deviceId,
    ).toArray();
    if (!challenge || (challenge.device_id !== "" && challenge.device_id !== deviceId) ||
        challenge.expires_at <= Date.now() ||
        !(await verifyRegistration(challenge.pubkey_b64, deviceId, challenge_b64, signature))) {
      return fail("AUTH_FAILED", "Invalid or expired registration challenge or signature", 401);
    }

    const device_token = makeToken(deviceId);
    const tokenHash = await hashToken(device_token);
    if (!this.keyBelongsToDevice(challenge.pubkey_b64)) {
      return fail("AUTH_FAILED", "Public key does not match existing device", 401);
    }
    this.storage.kv.put<DeviceRecord>(DEVICE_KEY, {
      device_id: deviceId, pubkey_b64: challenge.pubkey_b64, fingerprint: challenge.fingerprint,
      name, platform, tokenHash,
    });
    // Keep a compact key for the first check after hibernation; the copy in
    // the record stays for compatibility with the record-based checks.
    this.storage.kv.put(TOKEN_HASH_KEY, tokenHash);
    this.currentHash = tokenHash;
    await this.onTokenChanged(deviceId);
    return ok({ device_token, device_id: deviceId });
  }

  async revoke(token: string): Promise<Result<{ ok: true }>> {
    const tokenHash = await hashToken(token);
    const device = this.record();
    if (!device || !tokenMatches(device.tokenHash, tokenHash)) return invalidDeviceToken();

    delete device.tokenHash;
    this.storage.kv.put(DEVICE_KEY, device);
    this.storage.kv.delete(TOKEN_HASH_KEY);
    this.currentHash = undefined;
    await this.onTokenChanged(device.device_id);
    return ok({ ok: true });
  }

  async alarm(): Promise<void> {
    // Idempotent by construction: only rows already expired at this instant are
    // removed, so a repeated trigger performs no additional work.
    this.storage.sql.exec("DELETE FROM challenges WHERE expires_at <= ?", Date.now());
    await this.scheduleCleanup();
  }

  private keyBelongsToDevice(pubkeyB64: string): boolean {
    const device = this.record();
    return device === undefined || device.pubkey_b64 === pubkeyB64;
  }

  private async scheduleCleanup(): Promise<void> {
    const { next } = this.storage.sql.exec<{ next: number | null }>(
      "SELECT MIN(expires_at) AS next FROM challenges",
    ).one();
    if (next !== null) await this.alarms.schedule(next);
  }
}
