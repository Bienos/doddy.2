// When a fare is a deal worth a message (owner, 1 Dec 2026): "only when a fare is clearly a deal". Code, no model.
//  - The user gave a price limit: the cheapest fare is at or below it. Only the limit counts.
//  - No limit: the watch has seen the route at least MIN_OBSERVATIONS times before, and the cheapest fare now is at least
//    BELOW_TYPICAL_SHARE under the median of those earlier prices (its own observations, not anyone else's).
//  - Never the same deal twice: after a deal was found for a watch, another one within REPEAT_WINDOW_MS counts only when
//    it is at least REPEAT_DROP_SHARE cheaper than the cheapest deal already found in that window. (The same dates at the
//    same price are also kept once by the database: fare_deals is unique on its key.)

/** Earlier checks a watch needs before "below typical" can be said (twice a day: three days). */
export const MIN_OBSERVATIONS = 6;
/** "Clearly below typical": at least 25% under the median. */
export const BELOW_TYPICAL_SHARE = 0.25;
/** A later deal within a week must be at least 10% cheaper than the one already found. */
export const REPEAT_WINDOW_MS = 7 * 86_400_000;
export const REPEAT_DROP_SHARE = 0.1;
/** Only the newest observations count for "typical": about a month at twice a day. */
export const TYPICAL_WINDOW = 60;

export type FareVerdict =
  | { deal: true; reason: "limit"; limitMinor: number }
  | { deal: true; reason: "below_typical"; typicalMinor: number }
  | { deal: false; why: "over_limit" | "too_few_observations" | "not_below_typical" | "repeat" };

/** The median of whole numbers; the lower of the two middle ones for an even count, so "typical" never rounds up. */
export function median(values: readonly number[]): number | undefined {
  if (values.length === 0) return undefined;
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[mid]! : Math.round((sorted[mid - 1]! + sorted[mid]!) / 2);
}

/**
 * `priceMinor`: the cheapest fare now, in grosze. `earlierMinor`: the watch's earlier observations, newest first (only the
 * first TYPICAL_WINDOW count). `recentDealsMinor`: deals already found for this watch within REPEAT_WINDOW_MS.
 */
export function judgeFare(input: {
  priceMinor: number;
  limitMinor?: number | null;
  earlierMinor: readonly number[];
  recentDealsMinor: readonly number[];
}): FareVerdict {
  const { priceMinor, limitMinor } = input;
  let verdict: FareVerdict;
  if (limitMinor !== undefined && limitMinor !== null) {
    if (priceMinor > limitMinor) return { deal: false, why: "over_limit" };
    verdict = { deal: true, reason: "limit", limitMinor };
  } else {
    const earlier = input.earlierMinor.slice(0, TYPICAL_WINDOW);
    if (earlier.length < MIN_OBSERVATIONS) return { deal: false, why: "too_few_observations" };
    const typical = median(earlier)!;
    if (priceMinor > typical * (1 - BELOW_TYPICAL_SHARE)) return { deal: false, why: "not_below_typical" };
    verdict = { deal: true, reason: "below_typical", typicalMinor: typical };
  }
  if (input.recentDealsMinor.length > 0) {
    const best = Math.min(...input.recentDealsMinor);
    if (priceMinor > best * (1 - REPEAT_DROP_SHARE)) return { deal: false, why: "repeat" };
  }
  return verdict;
}
