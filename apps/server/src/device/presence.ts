import type { AlarmScheduler } from "../alarm";
import { RateLimit } from "../rate_limit";
import { FIVE_MINUTES_MS, type Env } from "../types";

const PEERS_KEY = "peers";
// The table lives in one device's DO, so this is the per-device subscription
// cap. Entries are always refreshed (never accumulated) per peer ID.
const MAX_ACTIVE_PEERS = 32;
const REFRESH_WINDOW_MS = 1000;
// A peer becomes a subscriber by sending a signal to this device. Only new
// subscriptions spend this budget; refreshing an existing one is free. The
// budget is twice the table size, so filling the table is possible but churn
// stays bounded, and every eviction (at capacity) tells the evicted peer that
// this device is offline instead of silently leaving a stale online state.
const NEW_SUBSCRIPTIONS_PER_MINUTE = 64;

/**
 * Tracks which devices must hear about this device's online state.
 *
 * A subscription is created by signaling and refreshed by later signals. It
 * expires after the five-minute presence TTL; expired entries are removed from
 * storage (not just filtered on read) and their subscriber is told the device
 * is offline once, so a silent subscription cannot keep the table occupied or
 * leave the peer with a stuck "online" state.
 */
export class DevicePresence {
  private peers?: Record<string, number>;
  private flushTimer?: ReturnType<typeof setTimeout>;
  private readonly subscriptions: RateLimit;

  constructor(
    private readonly storage: DurableObjectStorage,
    private readonly devices: Env["DEVICE_DO"],
    private readonly alarms: AlarmScheduler,
  ) {
    this.subscriptions = new RateLimit(storage);
  }

  /** Whether `track(peerId)` would be accepted now; records nothing. */
  canTrack(peerId: string, now: number): boolean {
    if ((this.readPeers()[peerId] ?? 0) > now) return true;
    return this.subscriptions.wouldAllow([{ scope: "presence-new", limit: NEW_SUBSCRIPTIONS_PER_MINUTE }], now);
  }

  /**
   * Subscribes `peerId` for this device's online state. Returns the peers
   * evicted to make room (empty when an existing subscription was refreshed),
   * or null when the new-subscription budget is exhausted. Evicted peers are
   * no longer stored, so the caller must tell each one the device is offline.
   */
  track(peerId: string): string[] | null {
    const now = Date.now();
    const peers = this.readPeers();
    const expiry = now + FIVE_MINUTES_MS;
    if (peers[peerId] > now) {
      // Update the exact TTL immediately, but share one trailing write across
      // a burst. A crash before it runs loses only the latest refresh window.
      const elapsed = expiry - peers[peerId];
      if (elapsed !== 0) {
        peers[peerId] = expiry;
        if (elapsed >= REFRESH_WINDOW_MS) this.writeEntries(peers);
        else this.flushTimer ??= setTimeout(() => this.writeEntries(this.readPeers()), REFRESH_WINDOW_MS);
      }
      void this.alarms.schedule(expiry).catch(() => {});
      return [];
    }
    const verdict = this.subscriptions.take(
      { buckets: [{ scope: "presence-new", limit: NEW_SUBSCRIPTIONS_PER_MINUTE }] }, now,
    );
    if (!verdict.allowed) return null;
    // Persist new subscriptions and evictions immediately. Only sort when full.
    const active = this.activePeers(now);
    const evicted: string[] = [];
    if (active.length >= MAX_ACTIVE_PEERS) {
      // Keep the entries with the latest expiry; the dropped one is the oldest.
      active.sort((a, b) => b[1] - a[1]);
      for (const [peer] of active.splice(MAX_ACTIVE_PEERS - 1)) evicted.push(peer);
    }
    active.unshift([peerId, expiry]);
    this.writeEntries(Object.fromEntries(active));
    void this.alarms.schedule(expiry).catch(() => {});
    return evicted;
  }

  async broadcast(deviceId: string, online: boolean, peers = this.activePeers(Date.now()).map(([peer]) => peer)): Promise<void> {
    await Promise.allSettled(peers.map(async (peer) => {
      await this.devices.getByName(peer).receivePresence(deviceId, online);
    }));
  }

  /**
   * Expiry sweep, run from the device alarm. Every expired subscription is
   * removed from storage first and then told the device is offline exactly
   * once; a repeated alarm finds no expired entries and sends nothing.
   */
  async sweep(deviceId: string): Promise<void> {
    const now = Date.now();
    const peers = this.readPeers();
    const expired = Object.keys(peers).filter((peer) => peers[peer] <= now);
    if (expired.length > 0) {
      const remaining = Object.fromEntries(Object.entries(peers).filter(([, expiresAt]) => expiresAt > now));
      this.writeEntries(remaining);
      await Promise.allSettled(expired.map(async (peer) => {
        await this.devices.getByName(peer).receivePresence(deviceId, false);
      }));
    }
    this.scheduleNext();
  }

  private activePeers(now: number): [string, number][] {
    return Object.entries(this.readPeers()).filter(([, expiresAt]) => expiresAt > now);
  }

  private readPeers(): Record<string, number> {
    return this.peers ??= this.storage.kv.get<Record<string, number>>(PEERS_KEY) ?? {};
  }

  private writeEntries(peers: Record<string, number>): void {
    this.storage.kv.put(PEERS_KEY, peers);
    this.peers = peers;
    if (this.flushTimer !== undefined) {
      clearTimeout(this.flushTimer);
      this.flushTimer = undefined;
    }
  }

  /** Arms the next sweep for the earliest remaining subscription. */
  private scheduleNext(): void {
    const next = this.activePeers(Date.now()).reduce<number | null>(
      (earliest, [, expiresAt]) => (earliest === null || expiresAt < earliest ? expiresAt : earliest), null,
    );
    if (next !== null) void this.alarms.schedule(next).catch(() => {});
  }
}
