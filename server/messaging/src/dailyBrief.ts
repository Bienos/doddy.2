// One daily brief by default (phase 3, "earn proactivity"; DOD-10, DOD-11). Items the gate held (proactiveGate.ts,
// decision "brief") are told once a day, as ONE notification at the time the user picked (08:30 in their own zone by
// default, never inside quiet hours), with fixed sentences that only count kinds: no words of any item. Tapping it opens
// the app's "Waiting for you" list, which reads GET /v1/brief. Nothing held: nothing is sent. The brief respects the
// user's "Notifications from Doddy" switch, is never texted, and is sent at most once a day (outbox key brief:<day>).
// A brief more than BRIEF_MAX_LATE_MS late (the server slept through it) is not sent; its items roll into the next one.
import type pg from "pg";
import type { TextCipher } from "./crypto.js";
import type { PushSender } from "./providers/types.js";
import { inTransaction, type Db } from "./db.js";
import { localDate, zonedToUtc } from "./news/schedule.js";
import { canPush, EncryptionNotConfigured, enqueue } from "./outbox.js";
import type { ProactiveSource } from "./proactiveGate.js";
import { minutesInQuietHours, QUIET_HOURS_DEFAULT, quietHoursEnd, type QuietHours } from "./quietHours.js";
import { reachOutSettings, userTimeZone } from "./reachOut.js";

type Queryable = Pick<pg.PoolClient, "query"> | pg.Pool;

/** 08:30, as minutes after midnight in the user's own zone. */
export const DEFAULT_BRIEF_MINUTE = 8 * 60 + 30;
/** A brief later than this is not sent; its items wait for the next one. */
export const BRIEF_MAX_LATE_MS = 2 * 3600_000;
/** Held items older than this are not counted in a brief (the app still lists them while the log keeps them). */
export const BRIEF_LOOKBACK_MS = 48 * 3600_000;
/** The app's "Waiting for you" list shows what the gate held in this window. */
export const WAITING_LIST_MS = 48 * 3600_000;

export type BriefLanguage = "pl" | "en";
export interface BriefSettings { enabled: boolean; minute: number; language: BriefLanguage }
export const BRIEF_DEFAULTS: BriefSettings = { enabled: true, minute: DEFAULT_BRIEF_MINUTE, language: "pl" };

export async function briefSettings(db: Queryable, accountId: string): Promise<BriefSettings & { lastSentAt: Date | null }> {
  const { rows: [r] } = await db.query<{ enabled: boolean; at_minute: number; language: BriefLanguage; last_sent_at: Date | null }>(
    "SELECT enabled, at_minute, language, last_sent_at FROM brief_settings WHERE account_id = $1", [accountId]);
  return r ? { enabled: r.enabled, minute: r.at_minute, language: r.language, lastSentAt: r.last_sent_at } : { ...BRIEF_DEFAULTS, lastSentAt: null };
}

export async function saveBriefSettings(db: Queryable, accountId: string, s: BriefSettings): Promise<void> {
  await db.query(
    `INSERT INTO brief_settings (account_id, enabled, at_minute, language) VALUES ($1, $2, $3, $4)
     ON CONFLICT (account_id) DO UPDATE SET enabled = $2, at_minute = $3, language = $4, updated_at = now()`,
    [accountId, s.enabled, s.minute, s.language]);
}

/** Whether a chosen time falls in quiet hours: the route refuses it, so the brief never wakes anyone. */
export const briefTimeInQuietHours = (minute: number, quiet: QuietHours = QUIET_HOURS_DEFAULT) => minutesInQuietHours(minute, quiet);

/**
 * Pure: today's brief instant in `zone` (moved to the end of quiet hours if the time somehow falls inside them), and
 * whether it is due now: reached, not more than BRIEF_MAX_LATE_MS late, and not sent since.
 */
export function briefSlot(now: Date, zone: string, minute: number, lastSentAt: Date | null, quiet: QuietHours = QUIET_HOURS_DEFAULT):
  { at: Date; day: string; due: boolean; late: boolean } {
  const day = localDate(now, zone);
  const [y, m, d] = day.split("-").map(Number) as [number, number, number];
  const at = quietHoursEnd(zonedToUtc(y, m, d, Math.floor(minute / 60), minute % 60, zone), zone, quiet);
  const reached = now >= at;
  const late = reached && now.getTime() - at.getTime() > BRIEF_MAX_LATE_MS;
  const sent = !!lastSentAt && lastSentAt >= at;
  return { at, day, due: reached && !late && !sent, late };
}

/** How the brief groups what it counts; the push names groups only. */
type Group = "deals" | "flights" | "prices" | "radar" | "other";
const GROUP: Record<ProactiveSource, Group> = {
  deal_watch: "deals", fare_watch: "flights", watch: "prices", radar: "radar",
  errand: "other", studio: "other", call_result: "other", file_watch: "other",
};
const ORDER: Group[] = ["deals", "flights", "prices", "radar", "other"];
const NAMES: Record<BriefLanguage, Record<Group, string>> = {
  pl: { deals: "promocje", flights: "loty", prices: "ceny", radar: "radar", other: "inne" },
  en: { deals: "deals", flights: "flights", prices: "prices", radar: "radar", other: "other" },
};

/** The brief's one notification: fixed sentences and counts, never an item's words. Pure. */
export function briefBody(counts: Partial<Record<ProactiveSource, number>>, language: BriefLanguage): string {
  const byGroup = new Map<Group, number>();
  for (const [source, n] of Object.entries(counts) as [ProactiveSource, number][]) {
    if (n > 0) byGroup.set(GROUP[source], (byGroup.get(GROUP[source]) ?? 0) + n);
  }
  const list = ORDER.filter((g) => byGroup.has(g)).map((g) => `${NAMES[language][g]} ${byGroup.get(g)}`).join(", ");
  return language === "pl"
    ? `Podsumowanie dnia od Doddy'ego. W aplikacji czekają: ${list}.`
    : `Your daily brief from Doddy. Waiting in the app: ${list}.`;
}

/** What the gate held for the account since the last brief (at most BRIEF_LOOKBACK_MS back), counted per source. */
async function heldSince(c: Queryable, accountId: string, from: Date, to: Date): Promise<Partial<Record<ProactiveSource, number>>> {
  const { rows } = await c.query<{ source: ProactiveSource; n: number }>(
    `SELECT source, count(*)::int AS n FROM proactive_decisions
     WHERE account_id = $1 AND decision = 'brief' AND created_at > $2 AND created_at <= $3 GROUP BY source`, [accountId, from, to]);
  return Object.fromEntries(rows.map((r) => [r.source, r.n]));
}

export interface BriefContext {
  db: Db;
  push?: PushSender;
  cipher?: TextCipher;
  now: () => Date;
  quietHours?: QuietHours;
  log?: (message: string, fields?: Record<string, unknown>) => void;
}

/**
 * Sends the briefs that are due. Only accounts with something held recently are looked at. Counts only in the result.
 * One transaction per account, with its settings row locked, so two workers can't both send one.
 */
export async function runDueBriefs(ctx: BriefContext): Promise<Record<string, number>> {
  const counts: Record<string, number> = {};
  const add = (k: string) => { counts[k] = (counts[k] ?? 0) + 1; };
  const now = ctx.now();
  const quiet = ctx.quietHours ?? QUIET_HOURS_DEFAULT;
  const { rows: accounts } = await ctx.db.query<{ account_id: string }>(
    `SELECT DISTINCT d.account_id FROM proactive_decisions d LEFT JOIN brief_settings s ON s.account_id = d.account_id
     WHERE d.decision = 'brief' AND d.created_at > $1 AND d.created_at > coalesce(s.last_sent_at, '-infinity')
       AND coalesce(s.enabled, true) LIMIT 500`, [new Date(now.getTime() - BRIEF_LOOKBACK_MS)]);
  for (const { account_id: accountId } of accounts) {
    try {
      add(await inTransaction(ctx.db, (c) => briefOne(c, ctx, accountId, now, quiet)));
    } catch (err) {
      add("failed");
      ctx.log?.("daily brief failed", { error: err instanceof Error ? err.name : "unknown" });
    }
  }
  return counts;
}

async function briefOne(c: pg.PoolClient, ctx: BriefContext, accountId: string, now: Date, quiet: QuietHours): Promise<string> {
  // The row exists from here on, so it can be locked and keep when the last brief went.
  await c.query("INSERT INTO brief_settings (account_id) VALUES ($1) ON CONFLICT DO NOTHING", [accountId]);
  await c.query("SELECT 1 FROM brief_settings WHERE account_id = $1 FOR UPDATE", [accountId]);
  const s = await briefSettings(c, accountId);
  if (!s.enabled) return "off";
  const zone = await userTimeZone(c, accountId);
  const slot = briefSlot(now, zone, s.minute, s.lastSentAt, quiet);
  if (!slot.due) return slot.late ? "too_late" : "not_yet";
  const from = new Date(Math.max(s.lastSentAt?.getTime() ?? 0, slot.at.getTime() - BRIEF_LOOKBACK_MS));
  const held = await heldSince(c, accountId, from, slot.at);
  // Marked as done for today whatever follows, so an account without a device isn't looked at every minute.
  await c.query("UPDATE brief_settings SET last_sent_at = $2 WHERE account_id = $1", [accountId, slot.at]);
  if (Object.keys(held).length === 0) return "nothing_held";
  if (!ctx.push || !(await canPush(c, accountId))) return "no_push";
  if (!(await reachOutSettings(c, accountId)).push) return "notifications_off";
  try {
    await enqueue(c, accountId, ["push"], briefBody(held, s.language), now, `brief:${slot.day}`, { cipher: ctx.cipher });
  } catch (err) {
    if (err instanceof EncryptionNotConfigured) return "no_push";
    throw err;
  }
  return "sent";
}

/** The app's "Waiting for you" list: what the gate held in the last WAITING_LIST_MS, per source and reason. Codes only. */
export async function waitingList(db: Queryable, accountId: string, now = new Date()):
  Promise<{ source: ProactiveSource; reason: string; count: number; lastAt: string }[]> {
  const { rows } = await db.query<{ source: ProactiveSource; reason: string; n: number; last: Date }>(
    `SELECT source, reason, count(*)::int AS n, max(created_at) AS last FROM proactive_decisions
     WHERE account_id = $1 AND decision = 'brief' AND created_at > $2 GROUP BY source, reason ORDER BY max(created_at) DESC`,
    [accountId, new Date(now.getTime() - WAITING_LIST_MS)]);
  return rows.map((r) => ({ source: r.source, reason: r.reason, count: r.n, lastAt: r.last.toISOString() }));
}
