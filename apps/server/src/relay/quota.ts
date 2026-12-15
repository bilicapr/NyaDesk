import { RateLimit } from "../rate_limit";

// relay rooms are cheap to create but not free: every authenticated device may
// hold at most this many active rooms, join at most this many rooms a minute,
// and a room never holds more than one client and one host endpoint.
export const MAX_ACTIVE_RELAY_ROOMS_PER_DEVICE = 16;
export const RELAY_JOINS_PER_MINUTE = 30;
export const MAX_ROOM_PARTICIPANTS = 2;
// A reservation outlives the lease it stands for, so a live tunnel renewed by
// traffic always has a reservation waiting to be extended.
const MIN_RESERVATION_MS = 180_000;

function reservationTtl(leaseMs: number): number {
  return Math.max(MIN_RESERVATION_MS, leaseMs * 3);
}

/**
 * Per-device relay room budget, stored in the device's own Durable Object.
 *
 * A reservation is created when the Worker admits a relay join and extended
 * while traffic keeps the tunnel's lease alive. Rooms whose reservation lapsed
 * are pruned by the next join, so a device that disconnects is not stuck with
 * its slots forever.
 */
export class RelayQuota {
  private readonly joins: RateLimit;

  constructor(private readonly storage: DurableObjectStorage) {
    this.joins = new RateLimit(storage);
    storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS relay_rooms (room TEXT PRIMARY KEY, expires_at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS relay_rooms_expiry ON relay_rooms(expires_at);
    `);
  }

  /** Spends one join and reserves a slot for `room`; re-joining a live room needs no new slot. */
  reserve(room: string, now: number, leaseMs: number): boolean {
    const verdict = this.joins.take(
      { buckets: [{ scope: "relay-join", limit: RELAY_JOINS_PER_MINUTE }] }, now,
    );
    if (!verdict.allowed) return false;
    const sql = this.storage.sql;
    const expiresAt = now + reservationTtl(leaseMs);
    return this.storage.transactionSync(() => {
      sql.exec("DELETE FROM relay_rooms WHERE expires_at <= ?", now);
      const [existing] = sql.exec<{ expires_at: number }>(
        "SELECT expires_at FROM relay_rooms WHERE room = ?", room,
      ).toArray();
      if (existing) {
        sql.exec("UPDATE relay_rooms SET expires_at = MAX(expires_at, ?) WHERE room = ?", expiresAt, room);
        return true;
      }
      const { count } = sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM relay_rooms").one();
      if (count >= MAX_ACTIVE_RELAY_ROOMS_PER_DEVICE) return false;
      sql.exec("INSERT INTO relay_rooms (room, expires_at) VALUES (?, ?)", room, expiresAt);
      return true;
    });
  }

  /**
   * Extends a reservation that is still live. Never creates one: only a join
   * admitted by the Worker may occupy a slot.
   */
  extend(room: string, now: number, leaseMs: number): void {
    this.storage.sql.exec(
      "UPDATE relay_rooms SET expires_at = MAX(expires_at, ?) WHERE room = ? AND expires_at > ?",
      now + reservationTtl(leaseMs), room, now,
    );
  }
}
