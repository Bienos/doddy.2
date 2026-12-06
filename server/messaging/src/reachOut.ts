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
// Before a notification or a text, one gate (proactiveGate.ts) decides whether the item may interrupt at all: a result
// the user is waiting for, or an item with a deadline, may; a routine one only with a high score and within the day's
// small budget (PROACTIVE_PUSHES_DAILY_PER_ACCOUNT, under the hard cap above). The rest is held for the daily brief or
// never told, and waits in the app. Every decision is logged with codes only (proactive_decisions).
// Neither carries words from the task, the page or the story: the caller passes fixed sentences.
import type pg from "pg";
import { DEFAULT_UNASKED_PUSHES_PER_DAY } from "./config.js";
import { returnCounter, takeCounter } from "./dailyCounters.js";
import { sha256, type TextCipher } from "./crypto.js";
import { canPush, enqueue, HELD_QUIET_HOURS, smsNumber, SmsDailyLimit } from "./outbox.js";
import {
  admit, type Admission, candidate, configureGate, DEFAULT_ROUTINE_PUSHES_PER_DAY, logDecision, type OutcomeRule,
  type ProactiveSource, type ReasonCode, settle,
} from "./proactiveGate.js";
import { DEFAULT_TIME_ZONE, inQuietHours, isValidTimeZone, QUIET_HOURS_DEFAULT, quietHoursEnd, type QuietHours } from "./quietHours.js";

type Queryable = pg.Pool | pg.PoolClient;

/** Where an unasked message comes from; only for logs and the idempotency key, never shown. */
export type ReachOutSource = ProactiveSource;

export interface ReachOutSettings { push: boolean; text: boolean }

/** No row: both on (owner, 29 Nov 2026: "He can contact me on his own"). */
export const REACH_OUT_DEFAULTS: ReachOutSettings = { push: true, text: true };

/** Texts Doddy sends unasked per account per UTC day, inside the account's daily text cap. */
export const UNASKED_TEXTS_PER_DAY = 3;

/**
 * The server's settings for unasked contact: the day's notifications per account (the hard cap), the day's routine items
 * that may interrupt (the gate's budget, never above the hard cap), and quiet hours (QUIET_HOURS_*).
 */
export interface ReachOutLimits { pushesPerDay: number; routinePushesPerDay?: number; quietHours: QuietHours }
let limits: ReachOutLimits = { pushesPerDay: DEFAULT_UNASKED_PUSHES_PER_DAY, quietHours: QUIET_HOURS_DEFAULT };

/** Set once from the config when a process starts (index.ts, worker.ts); until then, and in tests, the defaults hold. */
export function configureReachOut(next: ReachOutLimits): void {
  limits = { pushesPerDay: next.pushesPerDay, quietHours: { ...next.quietHours } };
  configureGate({ routinePushesPerDay: next.routinePushesPerDay ?? DEFAULT_ROUTINE_PUSHES_PER_DAY, hardCapPerDay: next.pushesPerDay });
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
  /** What happened, as a fixed code (proactiveGate.ts, REASONS); it also names the source. */
  reason: ReasonCode;
  /** The caller knows the item is worth nothing tomorrow (e.g. a flight leaving within two days): it may interrupt. */
  deadline?: boolean;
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
  const cand = candidate(m.accountId, m.reason, { deadline: m.deadline });
  const source = cand.source;
  const settings = await reachOutSettings(c, m.accountId);
  const pushPossible = m.pushConfigured && await canPush(c, m.accountId);
  if (pushPossible) {
    // The user turned notifications off: nothing is sent, and no text takes their place.
    if (!settings.push) {
      await logDecision(c, cand, "silent", "notifications_off", m.now);
      return "waits";
    }
    // A repeat of an event already queued takes no second slot and no second decision (enqueue answers it, or refuses
    // a changed payload).
    const { rowCount: seen } = await c.query(
      "SELECT 1 FROM outbound_messages WHERE account_id = $1 AND channel = 'push' AND idempotency_key = $2", [m.accountId, m.pushKey]);
    let gate: Admission | undefined;
    const key = pushCounterKey(m.accountId);
    if (!seen) {
      gate = await admit(c, cand);
      if (gate.decision !== "now") return held(c, gate, m);
      if (!(await takeCounter(c, "reach_out_text_account", key, limits.pushesPerDay))) {
        // Past the day's notifications no text takes their place either: the result waits in the app.
        m.log?.("reach out: unasked notifications over the daily cap", { source });
        return settleWaits(c, gate, m, "daily_cap");
      }
    }
    const sendAt = quietHoursEnd(m.now, await userTimeZone(c, m.accountId), limits.quietHours);
    try {
      // A held notification is checked against the user's switch again when it is due (outbox.ts, sendPush).
      await enqueue(c, m.accountId, ["push"], m.pushBody, sendAt, m.pushKey,
        { cipher: m.cipher, held: sendAt > m.now ? HELD_QUIET_HOURS : undefined, reason: cand.reason });
    } catch (err) {
      if (gate) {
        await returnCounter(c, "reach_out_text_account", key).catch(() => {});
        await settle(c, gate, "waits", m.now).catch(() => {});
      }
      throw err;
    }
    if (sendAt > m.now) m.log?.("reach out: notification held until quiet hours end", { source, sendAt: sendAt.toISOString() });
    if (gate) await settle(c, gate, "push", m.now);
    return "push";
  }
  // A repeat of a text already queued is answered by enqueue, without a second slot or decision.
  const { rowCount: textSeen } = m.pushOnly ? { rowCount: 0 } : await c.query(
    "SELECT 1 FROM outbound_messages WHERE account_id = $1 AND channel = 'sms' AND idempotency_key = $2", [m.accountId, m.textKey]);
  if (textSeen) {
    await enqueue(c, m.accountId, ["sms"], m.textBody, m.now, m.textKey, { cipher: m.cipher });
    return "text";
  }
  const gate = await admit(c, cand);
  if (gate.decision !== "now") return held(c, gate, m);
  if (m.pushOnly) return settleWaits(c, gate, m, "no_channel");
  if (!settings.text) return settleWaits(c, gate, m, "texts_off");
  if (inQuietHours(m.now, await userTimeZone(c, m.accountId), limits.quietHours)) return settleWaits(c, gate, m, "quiet_hours");
  if (!(await smsNumber(c, m.accountId))) return settleWaits(c, gate, m, "no_channel");
  const key = sha256(m.accountId).toString("hex");
  if (!(await takeCounter(c, "reach_out_text_account", key, UNASKED_TEXTS_PER_DAY))) {
    m.log?.("reach out: unasked texts over the daily cap", { source });
    return settleWaits(c, gate, m, "text_cap");
  }
  try {
    await enqueue(c, m.accountId, ["sms"], m.textBody, m.now, m.textKey, { cipher: m.cipher });
  } catch (err) {
    await returnCounter(c, "reach_out_text_account", key);
    // At the account's or the server's daily text cap the result still waits in the app.
    if (err instanceof SmsDailyLimit) {
      m.log?.("reach out: text over the daily cap", { source });
      return settleWaits(c, gate, m, "text_cap");
    }
    await settle(c, gate, "waits", m.now).catch(() => {});
    throw err;
  }
  await settle(c, gate, "text", m.now);
  return "text";
}

/** The gate held the item for the brief, or keeps it silent: nothing is sent now, and it waits in the app. */
async function held(c: Queryable, gate: Admission, m: ReachOutMessage): Promise<"waits"> {
  m.log?.("reach out: held by the gate", { source: gate.candidate.source, decision: gate.decision, rule: gate.rule });
  await settle(c, gate, gate.decision === "silent" ? "silent" : "brief", m.now);
  return "waits";
}

/** The gate let the item through, but no channel could carry it: it waits in the app, and its budget slot is returned. */
async function settleWaits(c: Queryable, gate: Admission, m: ReachOutMessage, why: OutcomeRule): Promise<"waits"> {
  await settle(c, gate, "waits", m.now, why);
  return "waits";
}

/** The server's quiet hours as configured (QUIET_HOURS_*), for the daily brief's time and pass. */
export const reachOutQuietHours = (): QuietHours => ({ ...limits.quietHours });
