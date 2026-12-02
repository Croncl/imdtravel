import { Injectable } from '@nestjs/common';

const PRICE_MAX_AGE_MS = Number(
  process.env.PRICE_CACHE_MAX_AGE_MS ?? 3_600_000,
);
const RATE_MAX_AGE_MS = Number(process.env.RATE_CACHE_MAX_AGE_MS ?? 60_000);

interface Entry<T> {
  value: T;
  savedAt: number;
}

@Injectable()
export class QuoteCacheService {
  private readonly prices = new Map<string, Entry<number>>();
  private rate?: Entry<{ rate: number; asOf: string }>;

  savePrice(flight: string, day: string, priceUSD: number): void {
    this.prices.set(`${flight}\0${day}`, {
      value: priceUSD,
      savedAt: Date.now(),
    });
  }

  getPrice(
    flight: string,
    day: string,
  ): { value: number; ageMs: number } | null {
    return this.fresh(this.prices.get(`${flight}\0${day}`), PRICE_MAX_AGE_MS);
  }

  saveRate(rate: number, asOf: string): void {
    this.rate = { value: { rate, asOf }, savedAt: Date.now() };
  }

  getRate(): { value: { rate: number; asOf: string }; ageMs: number } | null {
    return this.fresh(this.rate, RATE_MAX_AGE_MS);
  }

  private fresh<T>(
    entry: Entry<T> | undefined,
    maxAgeMs: number,
  ): { value: T; ageMs: number } | null {
    if (!entry) return null;
    const ageMs = Date.now() - entry.savedAt;
    return ageMs >= 0 && ageMs <= maxAgeMs
      ? { value: entry.value, ageMs }
      : null;
  }
}
