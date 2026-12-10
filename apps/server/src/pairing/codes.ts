import { FIVE_MINUTES_MS } from "../types";

export const CODE_COUNT_PER_SHARD = 100_000;
const MIN_TTL_MS = 60_000;
// Clients may request up to a day plus a five-minute refresh grace period.
const MAX_TTL_MS = 24 * 60 * 60_000 + FIVE_MINUTES_MS;

export interface PairingOptions {
  code?: string;
  ttlMs?: number;
  renew?: boolean;
}

export function isPairingCode(value: unknown): value is string {
  return typeof value === "string" && value.length === 6 && /^[A-Za-z0-9]{6}$/.test(value);
}

export function defaultPairingTtl(config: string | undefined): number {
  const localTtl = Number(config);
  // The deployer can set a shorter default (e.g. for local expiry tests).
  return Number.isSafeInteger(localTtl) && localTtl > 0 && localTtl <= MAX_TTL_MS ? localTtl : FIVE_MINUTES_MS;
}

export function pairingTtl(requested: number | undefined, fallback: number): number {
  if (requested === undefined || !Number.isFinite(requested)) return fallback;
  return Math.min(MAX_TTL_MS, Math.max(MIN_TTL_MS, Math.round(requested)));
}

function randomBelow(size: number): number {
  const random = new Uint32Array(1);
  const limit = Math.floor(2 ** 32 / size) * size;
  do {
    crypto.getRandomValues(random);
  } while (random[0] >= limit);
  return random[0] % size;
}

export function pickPairingShard(): string {
  return String(randomBelow(10));
}

export function randomCode(shard: string): string {
  return shard + String(randomBelow(CODE_COUNT_PER_SHARD)).padStart(5, "0");
}
