// Fare watches (owner, 1 Dec 2026: "znajdź mi tanie loty z Warszawy na weekend w lutym"; "daj znać, jak lot
// Warszawa–Lizbona w marcu spadnie poniżej 300 zł"). Doddy finds the deals himself instead of copying deal sites.
//
// The user asks once (the voice tool watch_fares, or the app). The watch is a route, a departure window, optional nights
// for a return trip, adults, "direct only" and an optional price limit. The worker searches Kiwi.com for it every
// FARE_WATCHES_CHECK_HOURS (twice a day by default; src/fares/kiwi.ts, one fixed tool), keeps the cheapest price of every
// check, and when that price is clearly a deal (src/fares/rule.ts) records it once and tells the user: a notification,
// or a text when a notification can't reach them (reachOut.ts). The message names the route, the dates, the price, the
// airline and stops, that the price is Kiwi.com's from <time> and may change; the app shows the deal with its kiwi.com
// link (GET /v1/fare-watches). Nothing is ever booked or paid.
//
// What is kept: the route and dates, encrypted (associated data "{account}:fare-watch:{id}"); the limit, language and
// time zone in plain; each check's cheapest price (grosze) and time; each deal's price and its itinerary, encrypted
// ("{account}:fare-deal:{id}"). Deleted on DELETE, with the account, and the day after the window's last departure day.
// Logs carry ids and counts, never places or prices.
//
// No approval digest, like deal watches and radar alerts: nothing is bought, booked or sent to anyone else; the one
// effect is a message to the person's own device or number, which they turn on by making the watch.
import { randomUUID } from "node:crypto";
import type pg from "pg";
import { z } from "zod";
import { DEFAULT_FARE_WATCH_SETTINGS, type FareWatchSettings } from "../config.js";
import { hmacSha256, type TextCipher } from "../crypto.js";
import { inTransaction, type Db } from "../db.js";
import type { PushSender } from "../providers/types.js";
import { inQuietHours, isValidTimeZone, localClock, QUIET_HOURS_DEFAULT, type QuietHours } from "../quietHours.js";
import { asText, reachOut } from "../reachOut.js";
import { type FareOption, type FareQuery, type FareSearch, FareSearchError, KIWI_TIMEOUT_MS, KiwiFareSearch } from "./kiwi.js";
import { judgeFare, REPEAT_WINDOW_MS, TYPICAL_WINDOW } from "./rule.js";

/** A watch's departure window is at most this long. */
export const MAX_WINDOW_DAYS = 62;
/** A watch's first departure day is at most this far ahead (airlines sell about a year out). */
export const MAX_AHEAD_DAYS = 330;
/** A deal found more than this long ago is shown in the app only (quiet hours held it too long). */
export const TELL_WITHIN_MS = 24 * 3_600_000;
/** Observations older than this are deleted; "typical" only reads the newest TYPICAL_WINDOW anyway. */
export const KEEP_OBSERVATIONS_DAYS = 45;
/** Watches checked per claim; a pass claims again until nothing is due. */
const BATCH = 10;
const DAY_MS = 86_400_000;

const isoDay = z.string().regex(/^\d{4}-\d{2}-\d{2}$/).refine((s) => {
  const d = new Date(`${s}T00:00:00Z`);
  return !Number.isNaN(d.getTime()) && d.toISOString().slice(0, 10) === s;
}, "not_a_date");
/** A city, an airport or an IATA code as the user said it: letters, spaces, dots, apostrophes and hyphens only, so it can
 * be named in a message as it is. */
const place = z.string().trim().min(2).max(40).regex(/^\p{L}[\p{L}\p{M} .'-]*$/u, "letters_only");

export const createBody = z.strictObject({
  from: place,
  to: place,
  departFrom: isoDay,
  departTo: isoDay,
  nightsMin: z.number().int().min(1).max(30).optional(),
  nightsMax: z.number().int().min(1).max(30).optional(),
  maxPricePln: z.number().int().min(1).max(100_000).optional(),
  adults: z.number().int().min(1).max(9).optional(),
  directOnly: z.boolean().optional(),
  language: z.enum(["pl", "en"]),
  timeZone: z.string().refine(isValidTimeZone, "unknown_time_zone"),
});
export type FareWatchBody = z.infer<typeof createBody>;

/** The route as stored (encrypted) and searched. */
const StoredRoute = z.strictObject({
  from: z.string(), to: z.string(), departFrom: isoDay, departTo: isoDay,
  nightsMin: z.number().int().optional(), nightsMax: z.number().int().optional(), adults: z.number().int(), directOnly: z.boolean(),
});
type StoredRoute = z.infer<typeof StoredRoute>;

/** A deal's itinerary as stored (encrypted) and shown. */
const StoredDeal = z.strictObject({
  airlines: z.array(z.string()), from: z.string(), to: z.string(), departs: z.string(), arrives: z.string(), stops: z.number().int(),
  returnDeparts: z.string().nullable(), returnStops: z.number().int().nullable(), bookingUrl: z.string(),
});

export const routeAad = (accountId: string, watchId: string) => `${accountId}:fare-watch:${watchId}`;
export const dealAad = (accountId: string, dealId: string) => `${accountId}:fare-deal:${dealId}`;

export interface FareWatchContext {
  db: Db;
  cipher: TextCipher;
  settings: FareWatchSettings;
  /** Kiwi.com; undefined in a context that only tidies. */
  search?: FareSearch;
  push?: PushSender;
  quietHours: QuietHours;
  /** The switch is on: routes answer and checks run. */
  enabled: boolean;
  now: () => Date;
  log: (msg: string, extra?: object) => void;
}

/** Built whenever MEMORY_ENCRYPTION_KEY is set, so ended watches are still tidied away; on only with FARE_WATCHES_ENABLED=1. */
export function fareWatchContext(db: Db, opts: {
  settings?: FareWatchSettings; cipher?: TextCipher; push?: PushSender; search?: FareSearch; quietHours?: QuietHours;
  now?: () => Date; log: (msg: string, extra?: object) => void;
}): FareWatchContext | undefined {
  if (!opts.cipher) return undefined;
  const settings = opts.settings ?? { ...DEFAULT_FARE_WATCH_SETTINGS, enabled: false };
  return {
    db, cipher: opts.cipher, settings, search: opts.search ?? (settings.enabled ? new KiwiFareSearch(settings.kiwiUrl) : undefined),
    push: opts.push, quietHours: opts.quietHours ?? QUIET_HOURS_DEFAULT, enabled: settings.enabled, now: opts.now ?? (() => new Date()), log: opts.log,
  };
}

export type Refusal =
  | { status: 400; error: "invalid_request"; fields: string[] }
  | { status: 404; error: "not_found" }
  | { status: 409; error: "too_many_watches" | "server_full" | "already_watching" }
  | { status: 503; error: "fare_watches_disabled" };

const refuse = (r: Refusal) => ({ refusal: r });

export interface FareDealView {
  id: string;
  pricePln: number;
  /** "limit": at or below the user's limit; "below_typical": clearly under the median this watch saw. */
  reason: "limit" | "below_typical";
  /** The limit, or the median it was measured against. */
  comparedPln: number;
  /** When Kiwi.com was asked: the price is from then and may have changed. */
  checkedAt: string;
  source: "Kiwi.com";
  airlines: string[];
  from: string; to: string; departs: string; arrives: string; stops: number;
  returnDeparts?: string; returnStops?: number;
  /** Kiwi.com's page for this itinerary, for the app's button. Nothing is booked. */
  bookingUrl: string;
}

export interface FareWatchSummary {
  id: string;
  from: string; to: string; departFrom: string; departTo: string;
  nightsMin?: number; nightsMax?: number; adults: number; directOnly: boolean;
  maxPricePln?: number;
  language: "pl" | "en";
  createdAt: string; endsAt: string; lastCheckedAt?: string;
  /** Checks that got a price, and the lowest price they saw. */
  checks: number;
  lowestSeenPln?: number;
  /** Checks in a row Kiwi.com didn't answer. */
  failedChecks: number;
  /** The newest deal found, if any. */
  latestDeal?: FareDealView;
}

interface WatchRow {
  id: string; account_id: string; key_version: number; route_ciphertext: Buffer; max_price_minor: number | null;
  language: "pl" | "en"; time_zone: string; created_at: Date; ends_at: Date; next_check_at: Date; last_checked_at: Date | null;
  consecutive_failures: number;
}

function openRoute(ctx: Pick<FareWatchContext, "cipher">, r: Pick<WatchRow, "id" | "account_id" | "key_version" | "route_ciphertext">): StoredRoute | undefined {
  try {
    return StoredRoute.parse(JSON.parse(ctx.cipher.decrypt(r.route_ciphertext, routeAad(r.account_id, r.id), r.key_version)));
  } catch {
    return undefined;
  }
}

function openDeal(ctx: Pick<FareWatchContext, "cipher">, accountId: string, d: { id: string; key_version: number; details_ciphertext: Buffer }) {
  try {
    return StoredDeal.parse(JSON.parse(ctx.cipher.decrypt(d.details_ciphertext, dealAad(accountId, d.id), d.key_version)));
  } catch {
    return undefined;
  }
}

/** Same route and dates, same key: one watch per route an account. Case and spacing don't make a second one. */
export function routeKey(cipher: TextCipher, r: StoredRoute): Buffer {
  const identity = JSON.stringify([r.from.toLowerCase().replace(/\s+/g, " "), r.to.toLowerCase().replace(/\s+/g, " "), r.departFrom, r.departTo,
    r.nightsMin ?? null, r.nightsMax ?? null, r.adults, r.directOnly]);
  return hmacSha256(cipher.derivedKey("fare-watch-route"), identity).subarray(0, 16);
}

/** One deal's key for one watch: the itinerary's days and the price. The same deal found again is the same row. */
export function dealKey(cipher: TextCipher, watchId: string, o: Pick<FareOption, "departs" | "returnDeparts" | "pricePln">): Buffer {
  const identity = [watchId, o.departs.slice(0, 10), o.returnDeparts?.slice(0, 10) ?? "", o.pricePln].join("|");
  return hmacSha256(cipher.derivedKey("fare-deal"), identity).subarray(0, 16);
}

/** The body's own date rules, as field names the app can show. */
function dateIssues(b: FareWatchBody, now: Date): string[] {
  const out: string[] = [];
  const day = (s: string) => new Date(`${s}T00:00:00Z`).getTime();
  // A day of slack for zones ahead of UTC: "today" in Warsaw can still be yesterday in UTC.
  const today = day(now.toISOString().slice(0, 10)) - DAY_MS;
  if (day(b.departFrom) < today || day(b.departFrom) > today + (MAX_AHEAD_DAYS + 1) * DAY_MS) out.push("departFrom");
  if (day(b.departTo) < day(b.departFrom) || day(b.departTo) - day(b.departFrom) > MAX_WINDOW_DAYS * DAY_MS) out.push("departTo");
  if ((b.nightsMin === undefined) !== (b.nightsMax === undefined)) out.push(b.nightsMin === undefined ? "nightsMin" : "nightsMax");
  else if (b.nightsMin !== undefined && b.nightsMax !== undefined && b.nightsMin > b.nightsMax) out.push("nightsMax");
  if (b.from.toLowerCase() === b.to.toLowerCase()) out.push("to");
  return out;
}

// ---------- the app's side ----------

export async function createFareWatch(ctx: FareWatchContext, accountId: string, body: unknown) {
  if (!ctx.enabled) return refuse({ status: 503, error: "fare_watches_disabled" });
  const parsed = createBody.safeParse(body);
  if (!parsed.success) return refuse({ status: 400, error: "invalid_request", fields: [...new Set(parsed.error.issues.map((i) => i.path.join(".")))] });
  const b = parsed.data;
  const now = ctx.now();
  const issues = dateIssues(b, now);
  if (issues.length) return refuse({ status: 400, error: "invalid_request", fields: issues });
  const route: StoredRoute = {
    from: b.from, to: b.to, departFrom: b.departFrom, departTo: b.departTo,
    ...(b.nightsMin !== undefined ? { nightsMin: b.nightsMin, nightsMax: b.nightsMax } : {}),
    adults: b.adults ?? 1, directOnly: b.directOnly ?? false,
  };
  const id = randomUUID();
  const endsAt = new Date(new Date(`${b.departTo}T00:00:00Z`).getTime() + DAY_MS);
  const key = routeKey(ctx.cipher, route);
  const r = await inTransaction(ctx.db, async (c) => {
    await c.query("SELECT pg_advisory_xact_lock(hashtext('fare-watches'))");
    const { rows: [n] } = await c.query<{ mine: number; all: number; same: number }>(
      `SELECT count(*) FILTER (WHERE account_id = $1)::int AS mine, count(*)::int AS all,
              count(*) FILTER (WHERE account_id = $1 AND route_key = $2)::int AS same FROM fare_watches`, [accountId, key]);
    if ((n?.same ?? 0) > 0) return refuse({ status: 409, error: "already_watching" });
    if ((n?.mine ?? 0) >= ctx.settings.maxPerAccount) return refuse({ status: 409, error: "too_many_watches" });
    if ((n?.all ?? 0) >= ctx.settings.maxPerServer) return refuse({ status: 409, error: "server_full" });
    await c.query(
      `INSERT INTO fare_watches (id, account_id, key_version, route_ciphertext, route_key, max_price_minor, language, time_zone,
         created_at, ends_at, next_check_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $9)`,
      [id, accountId, ctx.cipher.keyVersion, ctx.cipher.encrypt(JSON.stringify(route), routeAad(accountId, id)), key,
        b.maxPricePln !== undefined ? b.maxPricePln * 100 : null, b.language, b.timeZone, now, endsAt]);
    return { ok: true as const };
  });
  if ("refusal" in r) {
    ctx.log("fare watch not made", { reason: r.refusal.error });
    return r;
  }
  ctx.log("fare watch made", { watchId: id });
  return {
    watch: {
      id, ...route, ...(b.maxPricePln !== undefined ? { maxPricePln: b.maxPricePln } : {}), language: b.language,
      createdAt: now.toISOString(), endsAt: endsAt.toISOString(), checks: 0, failedChecks: 0,
    } satisfies FareWatchSummary,
  };
}

/** Newest first. A row whose route can't be opened is left out (and logged by id). */
export async function listFareWatches(ctx: FareWatchContext, accountId: string): Promise<FareWatchSummary[]> {
  const { rows } = await ctx.db.query<WatchRow & { checks: number; lowest: number | null }>(
    `SELECT w.*, (SELECT count(*)::int FROM fare_observations o WHERE o.watch_id = w.id) AS checks,
            (SELECT min(price_minor) FROM fare_observations o WHERE o.watch_id = w.id) AS lowest
     FROM fare_watches w WHERE w.account_id = $1 ORDER BY w.created_at DESC, w.id LIMIT 50`, [accountId]);
  const { rows: deals } = await ctx.db.query<{ id: string; watch_id: string; price_minor: number; reason: "limit" | "below_typical";
    compared_minor: number; key_version: number; details_ciphertext: Buffer; found_at: Date }>(
    `SELECT DISTINCT ON (watch_id) id, watch_id, price_minor, reason, compared_minor, key_version, details_ciphertext, found_at
     FROM fare_deals WHERE account_id = $1 ORDER BY watch_id, found_at DESC, id`, [accountId]);
  const latest = new Map(deals.map((d) => [d.watch_id, d]));
  const out: FareWatchSummary[] = [];
  for (const r of rows) {
    const route = openRoute(ctx, r);
    if (!route) { ctx.log("fare watch unreadable", { watchId: r.id }); continue; }
    const d = latest.get(r.id);
    const details = d ? openDeal(ctx, accountId, d) : undefined;
    out.push({
      id: r.id, ...route, ...(r.max_price_minor !== null ? { maxPricePln: r.max_price_minor / 100 } : {}), language: r.language,
      createdAt: r.created_at.toISOString(), endsAt: r.ends_at.toISOString(),
      ...(r.last_checked_at ? { lastCheckedAt: r.last_checked_at.toISOString() } : {}),
      checks: r.checks, ...(r.lowest !== null ? { lowestSeenPln: r.lowest / 100 } : {}), failedChecks: r.consecutive_failures,
      ...(d && details ? {
        latestDeal: {
          id: d.id, pricePln: d.price_minor / 100, reason: d.reason, comparedPln: d.compared_minor / 100, checkedAt: d.found_at.toISOString(),
          source: "Kiwi.com" as const, airlines: details.airlines, from: details.from, to: details.to, departs: details.departs,
          arrives: details.arrives, stops: details.stops,
          ...(details.returnDeparts ? { returnDeparts: details.returnDeparts, returnStops: details.returnStops ?? 0 } : {}),
          bookingUrl: details.bookingUrl,
        },
      } : {}),
    });
  }
  return out;
}

/** The watch, its prices and its deals are gone when this returns. */
export async function deleteFareWatch(ctx: FareWatchContext, accountId: string, id: string) {
  const { rowCount } = await ctx.db.query("DELETE FROM fare_watches WHERE id = $1 AND account_id = $2", [id, accountId]);
  if (!rowCount) return refuse({ status: 404, error: "not_found" });
  ctx.log("fare watch deleted", { watchId: id });
  return { ok: true as const };
}

// ---------- the checks ----------

const queryOf = (r: StoredRoute): FareQuery => ({
  from: r.from, to: r.to, departFrom: r.departFrom, departTo: r.departTo,
  ...(r.nightsMin !== undefined && r.nightsMax !== undefined ? { nightsMin: r.nightsMin, nightsMax: r.nightsMax } : {}),
  adults: r.adults, directOnly: r.directOnly,
});

/**
 * Checks every due watch once: claims a batch (next_check_at moved first, SKIP LOCKED, so two workers never check one due
 * time twice), asks Kiwi.com, keeps the cheapest price, and records a deal when the rule says so. Then tells what waits.
 * Returns counts only.
 */
export async function checkFareWatches(ctx: FareWatchContext, shouldStop: () => boolean = () => false): Promise<Record<string, number>> {
  const counts: Record<string, number> = {};
  if (!ctx.enabled || !ctx.search) return counts;
  const add = (k: string, n = 1) => { if (n) counts[k] = (counts[k] ?? 0) + n; };
  while (!shouldStop()) {
    const now = ctx.now();
    const claimed = await inTransaction(ctx.db, async (c) => {
      const { rows } = await c.query<WatchRow>(
        `SELECT * FROM fare_watches WHERE next_check_at <= $1 AND ends_at > $1
         ORDER BY next_check_at, id LIMIT ${BATCH} FOR UPDATE SKIP LOCKED`, [now]);
      if (rows.length) {
        await c.query("UPDATE fare_watches SET next_check_at = $2 WHERE id = ANY($1::uuid[])",
          [rows.map((r) => r.id), new Date(now.getTime() + ctx.settings.checkHours * 3_600_000)]);
      }
      return rows;
    });
    if (claimed.length === 0) break;
    for (const w of claimed) {
      try {
        add(await checkOne(ctx, w));
      } catch (err) {
        add("failed");
        ctx.log("fare watch check failed", { watchId: w.id, error: err instanceof Error ? err.name : "unknown" });
      }
    }
    if (claimed.length < BATCH) break;
  }
  for (const [k, n] of Object.entries(await tellFareWatches(ctx))) add(k, n);
  return counts;
}

async function checkOne(ctx: FareWatchContext, w: WatchRow): Promise<string> {
  const route = openRoute(ctx, w);
  if (!route) { ctx.log("fare watch unreadable", { watchId: w.id }); return "unreadable"; }
  let options: FareOption[];
  try {
    options = await ctx.search!.search(queryOf(route), AbortSignal.timeout(KIWI_TIMEOUT_MS));
  } catch (err) {
    await ctx.db.query("UPDATE fare_watches SET last_checked_at = $2, consecutive_failures = LEAST(consecutive_failures + 1, 1000) WHERE id = $1",
      [w.id, ctx.now()]);
    ctx.log("fare watch search failed", { watchId: w.id, code: err instanceof FareSearchError ? err.code : "unknown" });
    return "search_failed";
  }
  const now = ctx.now();
  const cheapest = options[0];
  if (!cheapest) {
    await ctx.db.query("UPDATE fare_watches SET last_checked_at = $2, consecutive_failures = 0 WHERE id = $1", [w.id, now]);
    return "no_flights";
  }
  const priceMinor = cheapest.pricePln * 100;
  return inTransaction(ctx.db, async (c) => {
    // The watch may have been deleted while Kiwi answered.
    const { rows: [still] } = await c.query("SELECT id FROM fare_watches WHERE id = $1 FOR UPDATE", [w.id]);
    if (!still) return "gone";
    const { rows: earlier } = await c.query<{ price_minor: number }>(
      `SELECT price_minor FROM fare_observations WHERE watch_id = $1 ORDER BY observed_at DESC LIMIT ${TYPICAL_WINDOW}`, [w.id]);
    const { rows: recent } = await c.query<{ price_minor: number }>(
      "SELECT price_minor FROM fare_deals WHERE watch_id = $1 AND found_at > $2", [w.id, new Date(now.getTime() - REPEAT_WINDOW_MS)]);
    await c.query(
      `INSERT INTO fare_observations (watch_id, account_id, observed_at, price_minor) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING`,
      [w.id, w.account_id, now, priceMinor]);
    await c.query("UPDATE fare_watches SET last_checked_at = $2, consecutive_failures = 0 WHERE id = $1", [w.id, now]);
    const verdict = judgeFare({
      priceMinor, limitMinor: w.max_price_minor, earlierMinor: earlier.map((e) => e.price_minor), recentDealsMinor: recent.map((d) => d.price_minor),
    });
    if (!verdict.deal) return verdict.why;
    const id = randomUUID();
    const details: z.infer<typeof StoredDeal> = {
      airlines: cheapest.airlines, from: cheapest.from, to: cheapest.to, departs: cheapest.departs, arrives: cheapest.arrives, stops: cheapest.stops,
      returnDeparts: cheapest.returnDeparts, returnStops: cheapest.returnStops, bookingUrl: cheapest.bookingUrl,
    };
    const inserted = await c.query(
      `INSERT INTO fare_deals (id, watch_id, account_id, deal_key, price_minor, reason, compared_minor, key_version, details_ciphertext, found_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) ON CONFLICT (watch_id, deal_key) DO NOTHING`,
      [id, w.id, w.account_id, dealKey(ctx.cipher, w.id, cheapest), priceMinor, verdict.reason,
        verdict.reason === "limit" ? verdict.limitMinor : verdict.typicalMinor, ctx.cipher.keyVersion,
        ctx.cipher.encrypt(JSON.stringify(details), dealAad(w.account_id, id)), now]);
    return inserted.rowCount ? "deal_found" : "repeat";
  });
}

// ---------- telling ----------

const pln = (minor: number) => String(Math.round(minor / 100));
const dayMonth = (iso: string) => `${iso.slice(8, 10)}.${iso.slice(5, 7)}`;

/**
 * The message, from checked fields only: the route as the user named it (letters only, createBody), Kiwi's dates, times,
 * stops and short airline names (src/fares/kiwi.ts), the price and the time of the check. Never a link: the link is in
 * the app.
 */
export function dealMessage(d: {
  from: string; to: string; departs: string; returnDeparts: string | null; stops: number; airlines: string[];
  priceMinor: number; reason: "limit" | "below_typical"; comparedMinor: number; checkedAt: Date; timeZone: string; language: "pl" | "en";
}): string {
  const dates = `${dayMonth(d.departs)}${d.returnDeparts ? `–${dayMonth(d.returnDeparts)}` : ""}`;
  const airline = d.airlines.slice(0, 2).join(" + ").slice(0, 60);
  const at = localClock(d.checkedAt, d.timeZone);
  if (d.language === "pl") {
    const stops = d.stops === 0 ? "bez przesiadek" : d.stops === 1 ? "1 przesiadka" : `${d.stops} przesiadki`;
    const why = d.reason === "limit" ? `twój limit: ${pln(d.comparedMinor)} zł` : `zwykle ok. ${pln(d.comparedMinor)} zł`;
    return `Tani lot: ${d.from} → ${d.to}, ${dates}, ${pln(d.priceMinor)} zł (${why}), ${airline ? `${airline}, ` : ""}${stops}. `
      + `Cena z Kiwi.com sprawdzona o ${at}, może się zmienić. Link do Kiwi.com jest w aplikacji Doddy; nic nie zostało zarezerwowane.`;
  }
  const stops = d.stops === 0 ? "direct" : d.stops === 1 ? "1 stop" : `${d.stops} stops`;
  const why = d.reason === "limit" ? `your limit: ${pln(d.comparedMinor)} zł` : `usually about ${pln(d.comparedMinor)} zł`;
  return `Cheap flight: ${d.from} → ${d.to}, ${dates}, ${pln(d.priceMinor)} zł (${why}), ${airline ? `${airline}, ` : ""}${stops}. `
    + `Price from Kiwi.com, checked at ${at}; it may change. The Kiwi.com link is in the Doddy app; nothing was booked.`;
}

/** Deals the account was sent a message about (a notification or a text) in the last 24 hours. */
async function messagesLastDay(c: pg.PoolClient, accountId: string, now: Date): Promise<number> {
  const { rows } = await c.query<{ n: number }>(
    "SELECT count(*)::int AS n FROM fare_deals WHERE account_id = $1 AND told_by IN ('push', 'text') AND told_at > $2",
    [accountId, new Date(now.getTime() - DAY_MS)]);
  return rows[0]!.n;
}

/**
 * Tells about deals not told yet: per watch, one message for its cheapest untold deal (outside the user's quiet hours,
 * under the account's daily cap), the rest shown in the app. A deal found more than a day ago is shown in the app only.
 */
export async function tellFareWatches(ctx: FareWatchContext): Promise<Record<string, number>> {
  const counts: Record<string, number> = {};
  if (!ctx.enabled) return counts;
  const add = (k: string, n = 1) => { if (n) counts[k] = (counts[k] ?? 0) + n; };
  const now = ctx.now();
  const stale = await ctx.db.query(
    "UPDATE fare_deals SET told_at = $1, told_by = 'app' WHERE told_at IS NULL AND found_at < $2", [now, new Date(now.getTime() - TELL_WITHIN_MS)]);
  add("stale", stale.rowCount ?? 0);
  const { rows: watches } = await ctx.db.query<{ watch_id: string }>("SELECT DISTINCT watch_id FROM fare_deals WHERE told_at IS NULL LIMIT 500");
  for (const { watch_id } of watches) {
    try {
      add(await inTransaction(ctx.db, async (c) => {
        const { rows: [w] } = await c.query<WatchRow>("SELECT * FROM fare_watches WHERE id = $1 FOR UPDATE", [watch_id]);
        if (!w) return "gone";
        if (inQuietHours(now, w.time_zone, ctx.quietHours)) return "held_quiet_hours";
        const { rows: deals } = await c.query<{ id: string; price_minor: number; reason: "limit" | "below_typical"; compared_minor: number;
          key_version: number; details_ciphertext: Buffer; found_at: Date }>(
          `SELECT id, price_minor, reason, compared_minor, key_version, details_ciphertext, found_at FROM fare_deals
           WHERE watch_id = $1 AND told_at IS NULL ORDER BY price_minor, found_at, id FOR UPDATE`, [watch_id]);
        if (deals.length === 0) return "nothing";
        const [best, ...rest] = deals;
        const mark = async (ids: string[], by: "push" | "text" | "app") =>
          c.query("UPDATE fare_deals SET told_at = $2, told_by = $3 WHERE id = ANY($1::uuid[])", [ids, now, by]);
        if (rest.length) await mark(rest.map((d) => d.id), "app");
        const route = openRoute(ctx, w);
        const details = openDeal(ctx, w.account_id, best!);
        if (!route || !details) { await mark([best!.id], "app"); return "unreadable"; }
        if (await messagesLastDay(c, w.account_id, now) >= ctx.settings.pushesPerDay) { await mark([best!.id], "app"); return "over_cap"; }
        const body = dealMessage({
          from: route.from, to: route.to, departs: details.departs, returnDeparts: details.returnDeparts, stops: details.stops,
          airlines: details.airlines, priceMinor: best!.price_minor, reason: best!.reason, comparedMinor: best!.compared_minor,
          checkedAt: best!.found_at, timeZone: w.time_zone, language: w.language,
        });
        const result = await reachOut(c, {
          accountId: w.account_id, source: "fare_watch", pushKey: `fare-watch:${best!.id}`, textKey: `fare-watch-text:${best!.id}`,
          pushBody: body, textBody: asText(body), now, cipher: ctx.cipher, pushConfigured: !!ctx.push, log: ctx.log,
        });
        await mark([best!.id], result === "waits" ? "app" : result);
        return result === "push" ? "pushed" : result === "text" ? "texted" : "app_only";
      }));
    } catch (err) {
      add("failed");
      ctx.log("fare watch tell failed", { watchId: watch_id, error: err instanceof Error ? err.name : "unknown" });
    }
  }
  return counts;
}

/** Deletes ended watches (with their prices and deals) and old observations. Counts only. */
export async function tidyFareWatches(ctx: Pick<FareWatchContext, "db" | "now">): Promise<Record<string, number>> {
  const now = ctx.now();
  const ended = await ctx.db.query("DELETE FROM fare_watches WHERE ends_at <= $1", [now]);
  const old = await ctx.db.query("DELETE FROM fare_observations WHERE observed_at < $1", [new Date(now.getTime() - KEEP_OBSERVATIONS_DAYS * DAY_MS)]);
  const out: Record<string, number> = {};
  if (ended.rowCount) out.ended = ended.rowCount;
  if (old.rowCount) out.prunedObservations = old.rowCount;
  return out;
}
