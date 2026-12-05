// How Doddy reaches the user on his own (decision docs/decisions/2026-11-29-doddy-does-more-on-his-own.md, step 3, and
// docs/decisions/2026-11-30-doddy-reaches-you.md): when a task he worked on ends, a call he made has an answer, a file is
// ready, or something he follows changes (a price, a leaflet deal, a story on the radar). One rule for all of them:
//   1. A notification, when the user's "Notifications from Doddy" switch is on and an iPhone of theirs can get one,
//      within the unasked notifications per account per UTC day (UNASKED_PUSHES_DAILY_PER_ACCOUNT). In quiet hours where
//      the user is, it is queued for the moment they end, so it is held, not lost; if they switch notifications off
//      meanwhile, it is not sent.
//   2. Otherwise a text to the user's own verified number, only when a notification can't reach them at all (never
//      because they switched notifications off or used up the day's notifications), their "Texts when a notification
//      can't reach me" switch is on, they gave Texts from Doddy consent and haven't sent STOP, it isn't quiet hours where
//      they are, and it's within UNASKED_TEXTS_PER_DAY and the account's daily text cap.
//   3. Otherwise nothing is sent: the result waits in the app.
// Neither carries words from the task, the page or the story: the caller passes fixed sentences.
import type pg from "pg";
import { DEFAULT_UNASKED_PUSHES_PER_DAY } from "./config.js";
import { returnCounter, takeCounter } from "./dailyCounters.js";
import { sha256, type TextCipher } from "./crypto.js";
import { canPush, enqueue, HELD_QUIET_HOURS, smsNumber, SmsDailyLimit } from "./outbox.js";
import { DEFAULT_TIME_ZONE, inQuietHours, isValidTimeZone, QUIET_HOURS_DEFAULT, quietHoursEnd, type QuietHours } from "./quietHours.js";

type Queryable = pg.Pool | pg.PoolClient;

/** Where an unasked message comes from; only for logs and the idempotency key, never shown. */
export type ReachOutSource = "errand" | "studio" | "call_result" | "watch" | "deal_watch" | "radar" | "file_watch" | "fare_watch";

export interface ReachOutSettings { push: boolean; text: boolean }

/** No row: both on (owner, 29 Nov 2026: "He can contact me on his own"). */
export const REACH_OUT_DEFAULTS: ReachOutSettings = { push: true, text: true };

/** Texts Doddy sends unasked per account per UTC day, inside the account's daily text cap. */
export const UNASKED_TEXTS_PER_DAY = 3;

/** The server's settings for unasked contact: the day's notifications per account, and quiet hours (QUIET_HOURS_*). */
export interface ReachOutLimits { pushesPerDay: number; quietHours: QuietHours }
let limits: ReachOutLimits = { pushesPerDay: DEFAULT_UNASKED_PUSHES_PER_DAY, quietHours: QUIET_HOURS_DEFAULT };

/** Set once from the config when a process starts (index.ts, worker.ts); until then, and in tests, the defaults hold. */
export function configureReachOut(next: ReachOutLimits): void {
  limits = { pushesPerDay: next.pushesPerDay, quietHours: { ...next.quietHours } };
}

export async function reachOutSettings(db: Queryable, accountId: string): Promise<ReachOutSettings> {
  const { rows: [r] } = await db.query<{ push_enabled: boolean; text_enabled: boolean }>(
    "SELECT push_enabled, text_enabled FROM reach_out_settings WHERE account_id = $1", [accountId]);
  return r ? { push: r.push_enabled, text: r.text_enabled } : { ...REACH_OUT_DEFAULTS };
}

export async function saveReachOutSettings(db: Queryable, accountId: string, s: ReachOutSettings): Promise<void> {
  await db.query(
    `INSERT INTO reach_out_settings (account_id, push_enabled, text_enabled) VALUES ($1, $2, $3)
     ON CONFLICT (account_id) DO UPDATE SET push_enabled = $2, text_enabled = $3, updated_at = now()`,
    [accountId, s.push, s.text]);
}

/** The user's own zone for quiet hours: the one their iPhone sent for calls, or Warsaw until it has sent one. */
export async function userTimeZone(db: Queryable, accountId: string): Promise<string> {
  const { rows: [r] } = await db.query<{ time_zone: string | null }>(
    "SELECT time_zone FROM call_settings WHERE account_id = $1", [accountId]);
  return r?.time_zone && isValidTimeZone(r.time_zone) ? r.time_zone : DEFAULT_TIME_ZONE;
}

export interface ReachOutMessage {
  accountId: string;
  source: ReachOutSource;
  /** The outbox keys for this event (each source keeps its own, e.g. `errand-result:<id>`): the same event never sends twice. */
  pushKey: string;
  textKey: string;
  /** Fixed sentences in the user's language; never words from the task, the page or the story. */
  pushBody: string;
  textBody: string;
  now: Date;
  cipher?: TextCipher;
  /** False when the server has no push set up (APNs keys missing). */
  pushConfigured: boolean;
  /** For a source that has always only notified (e.g. a deal watch with its own daily cap): never text. */
  pushOnly?: boolean;
  log?: (message: string, fields?: Record<string, unknown>) => void;
}

/** A text is the notification's own fixed sentence, signed so the user knows who it is from. */
export const asText = (pushBody: string): string => `Doddy: ${pushBody}`;

/**
 * What was done:
 * - "push": a notification is queued, to go now, or in the user's quiet hours when they end (held, not lost, unless
 *   the user switches notifications off before then);
 * - "text": a text is queued;
 * - "waits": nothing was sent (switched off, the day's unasked notifications or texts used up, quiet hours for a text,
 *   no way to reach the user): the result waits in the app.
 */
export type ReachOutResult = "push" | "text" | "waits";

/** The day's unasked notifications are counted in the unasked texts' scope under a key of their own, as news_account does. */
const pushCounterKey = (accountId: string) => `push:${sha256(accountId).toString("hex")}`;

export async function reachOut(c: Queryable, m: ReachOutMessage): Promise<ReachOutResult> {
  const settings = await reachOutSettings(c, m.accountId);
  const pushPossible = m.pushConfigured && await canPush(c, m.accountId);
  if (pushPossible) {
    // The user turned notifications off: nothing is sent, and no text takes their place.
    if (!settings.push) return "waits";
    // A repeat of an event already queued takes no second slot (enqueue answers it, or refuses a changed payload).
    const { rowCount: seen } = await c.query(
      "SELECT 1 FROM outbound_messages WHERE account_id = $1 AND channel = 'push' AND idempotency_key = $2", [m.accountId, m.pushKey]);
    const key = pushCounterKey(m.accountId);
    if (!seen && !(await takeCounter(c, "reach_out_text_account", key, limits.pushesPerDay))) {
      // Past the day's notifications no text takes their place either: the result waits in the app.
      m.log?.("reach out: unasked notifications over the daily cap", { source: m.source });
      return "waits";
    }
    const sendAt = quietHoursEnd(m.now, await userTimeZone(c, m.accountId), limits.quietHours);
    try {
      // A held notification is checked against the user's switch again when it is due (outbox.ts, sendPush).
      await enqueue(c, m.accountId, ["push"], m.pushBody, sendAt, m.pushKey,
        { cipher: m.cipher, held: sendAt > m.now ? HELD_QUIET_HOURS : undefined });
    } catch (err) {
      if (!seen) await returnCounter(c, "reach_out_text_account", key).catch(() => {});
      throw err;
    }
    if (sendAt > m.now) m.log?.("reach out: notification held until quiet hours end", { source: m.source, sendAt: sendAt.toISOString() });
    return "push";
  }
  if (m.pushOnly || !settings.text) return "waits";
  if (inQuietHours(m.now, await userTimeZone(c, m.accountId), limits.quietHours)) return "waits";
  if (!(await smsNumber(c, m.accountId))) return "waits";
  const key = sha256(m.accountId).toString("hex");
  if (!(await takeCounter(c, "reach_out_text_account", key, UNASKED_TEXTS_PER_DAY))) {
    m.log?.("reach out: unasked texts over the daily cap", { source: m.source });
    return "waits";
  }
  try {
    await enqueue(c, m.accountId, ["sms"], m.textBody, m.now, m.textKey, { cipher: m.cipher });
    return "text";
  } catch (err) {
    await returnCounter(c, "reach_out_text_account", key);
    // At the account's or the server's daily text cap the result still waits in the app.
    if (err instanceof SmsDailyLimit) {
      m.log?.("reach out: text over the daily cap", { source: m.source });
      return "waits";
    }
    throw err;
  }
}
