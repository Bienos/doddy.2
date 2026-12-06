// One gate for everything Doddy would tell the user unasked (phase 3, "earn proactivity"; DOD-10, DOD-11). Every unasked
// item becomes a candidate: where it comes from (the source), what happened (a fixed reason code), how urgent it is and a
// value score from fixed rules (no model). The gate then decides one of three things:
//   - now:    the item may interrupt (a notification, or a text where reachOut.ts allows one). Results the user is
//             waiting for (a task, a call, a file, a Studio item) and items with a deadline always may; a routine item
//             only with a high score and within the day's small budget (PROACTIVE_PUSHES_DAILY_PER_ACCOUNT, default 2),
//             itself under the hard cap on unasked notifications (UNASKED_PUSHES_DAILY_PER_ACCOUNT).
//   - brief:  held for the daily brief; until it is sent the item waits in the app, as it always did.
//   - silent: never told; the item still waits in the app.
// Every decision is logged in proactive_decisions (migration 048) with codes only: the account, the source, the reason
// code, the urgency, the score, the decision and the rule that made it. No message text, no content. Kept 30 days (the
// hourly tidy) for the owner's aggregates (`npm run proactive:digest`), which print counts only.
import type pg from "pg";
import { returnCounter, takeCounter } from "./dailyCounters.js";
import { sha256 } from "./crypto.js";

type Queryable = Pick<pg.PoolClient, "query"> | pg.Pool;

/** Where an unasked item comes from; logged, never shown as content. */
export type ProactiveSource = "errand" | "studio" | "call_result" | "watch" | "deal_watch" | "radar" | "file_watch" | "fare_watch";

/**
 * awaited: the user asked for it and is waiting (a task, a call, a file, a Studio item);
 * deadline: it is worth nothing tomorrow (a flight leaving within two days, a leaflet deal ending today);
 * routine: everything else (a story on the radar, a deal, a watch that stopped).
 */
export type Urgency = "awaited" | "deadline" | "routine";

/**
 * What happened, as a fixed code (the app shows each in fixed words, "Why this?"). One list for all sources, so the log
 * and the app agree; a new source adds its codes here.
 */
export const REASONS = {
  task_done: { source: "errand", urgency: "awaited", score: 80 },
  task_failed: { source: "errand", urgency: "awaited", score: 80 },
  item_ready: { source: "studio", urgency: "awaited", score: 75 },
  item_needs_look: { source: "studio", urgency: "awaited", score: 75 },
  item_failed: { source: "studio", urgency: "awaited", score: 75 },
  call_answered: { source: "call_result", urgency: "awaited", score: 90 },
  file_ready: { source: "file_watch", urgency: "awaited", score: 75 },
  file_failed: { source: "file_watch", urgency: "awaited", score: 75 },
  price_below_limit: { source: "watch", urgency: "routine", score: 70 },
  // The user believes Doddy is still watching: worth the day's budget, so they don't rely on a watch that stopped.
  watch_stopped: { source: "watch", urgency: "routine", score: 60 },
  fare_below_limit: { source: "fare_watch", urgency: "routine", score: 70 },
  fare_below_typical: { source: "fare_watch", urgency: "routine", score: 50 },
  deal_found: { source: "deal_watch", urgency: "routine", score: 40 },
  // The user chose "as it happens" for this alert: high enough to use the day's budget, never past it.
  story_on_topic: { source: "radar", urgency: "routine", score: 60 },
  // A radar alert's daily summary comes at the time the user chose for it: they asked for it then.
  radar_summary: { source: "radar", urgency: "awaited", score: 60 },
} as const satisfies Record<string, { source: ProactiveSource; urgency: Urgency; score: number }>;

export type ReasonCode = keyof typeof REASONS;

/** A routine item at or above this score may interrupt, within the day's budget. */
export const PUSH_AT = 60;
/** Below this an item is never told, not even in the brief (only feedback can bring a score this low). */
export const SILENT_BELOW = 20;
/**
 * "Less like this" on a kind lowers its score by this much for that person, and the kind never interrupts again until
 * "Show these again": a lowered item is held for the brief, or never told when the score falls under SILENT_BELOW.
 * Feedback only ever lowers (DOD-10): nothing the person says here can make Doddy tell more than the default.
 */
export const LESS_LIKE_THIS_PENALTY = 40;
/** Routine items that may interrupt per account per UTC day, by default (PROACTIVE_PUSHES_DAILY_PER_ACCOUNT). */
export const DEFAULT_ROUTINE_PUSHES_PER_DAY = 2;
/** Decisions are kept this long for the owner's aggregates. */
export const DECISION_KEEP_DAYS = 30;

export interface Candidate {
  accountId: string;
  source: ProactiveSource;
  reason: ReasonCode;
  urgency: Urgency;
  score: number;
  /** The person asked for less of this kind; `score` is already lowered (set by `admit`). */
  lessLikeThis?: boolean;
}

/**
 * Whether "Less like this" applies to a reason: only to things Doddy tells on his own initiative (routine). A result the
 * person asked for and is waiting for (a task, a call, a file, a Studio item, the radar's daily summary they chose) is
 * not something to have less of; the app offers no button for it and the server refuses it.
 */
export const adjustable = (reason: string): reason is ReasonCode =>
  Object.hasOwn(REASONS, reason) && REASONS[reason as ReasonCode].urgency === "routine";

/** The candidate for an item, from fixed rules. `deadline`: the caller knows the item is worth nothing tomorrow. */
export function candidate(accountId: string, reason: ReasonCode, opts: { deadline?: boolean } = {}): Candidate {
  const r = REASONS[reason];
  const urgency: Urgency = r.urgency === "routine" && opts.deadline ? "deadline" : r.urgency;
  return { accountId, source: r.source, reason, urgency, score: r.score };
}

/** The gate's answer before anything is sent. `rule` says which rule decided; logged, and the app explains it. */
export type GateDecision = "now" | "brief" | "silent";
export type GateRule = "awaited" | "deadline" | "high_value" | "over_budget" | "routine" | "low_value" | "less_like_this";

/** Pure: what the gate decides for a candidate, given whether the day's routine budget still has room. */
export function decide(c: Candidate, budgetLeft: boolean): { decision: GateDecision; rule: GateRule } {
  if (c.urgency === "awaited") return { decision: "now", rule: "awaited" };
  // The person asked for less of this kind: it never interrupts, not even with a deadline.
  if (c.lessLikeThis) return c.score < SILENT_BELOW ? { decision: "silent", rule: "less_like_this" } : { decision: "brief", rule: "less_like_this" };
  if (c.urgency === "deadline") return { decision: "now", rule: "deadline" };
  if (c.score < SILENT_BELOW) return { decision: "silent", rule: "low_value" };
  if (c.score < PUSH_AT) return { decision: "brief", rule: "routine" };
  return budgetLeft ? { decision: "now", rule: "high_value" } : { decision: "brief", rule: "over_budget" };
}

let routinePerDay = DEFAULT_ROUTINE_PUSHES_PER_DAY;
let hardCap = Number.POSITIVE_INFINITY;

/** Set once from the config when a process starts (via configureReachOut); the hard cap is the ceiling of the budget. */
export function configureGate(next: { routinePushesPerDay: number; hardCapPerDay: number }): void {
  routinePerDay = next.routinePushesPerDay;
  hardCap = next.hardCapPerDay;
}

export const routineBudget = (): number => Math.max(0, Math.min(routinePerDay, hardCap));

/** The day's routine budget is counted in the unasked texts' scope under a key of its own (no new scope, no migration). */
const budgetKey = (accountId: string) => `proactive:${sha256(accountId).toString("hex")}`;

/** What the gate let through; `settle` logs how it ended and gives the budget slot back when nothing was sent. */
export interface Admission {
  candidate: Candidate;
  decision: GateDecision;
  rule: GateRule;
  /** True when a slot of the day's routine budget was taken for it. */
  budgetTaken: boolean;
}

/**
 * Decides for a candidate. A routine item that may interrupt takes one slot of the day's budget here, atomically (two
 * workers can't both take the last one). Nothing is logged until `settle`.
 */
export async function admit(c: Queryable, given: Candidate): Promise<Admission> {
  const cand = await withFeedback(c, given);
  const pre = decide(cand, true);
  if (pre.decision !== "now" || pre.rule !== "high_value") return { candidate: cand, ...pre, budgetTaken: false };
  const took = await takeCounter(c, "reach_out_text_account", budgetKey(cand.accountId), routineBudget());
  return took ? { candidate: cand, ...pre, budgetTaken: true } : { candidate: cand, ...decide(cand, false), budgetTaken: false };
}

/**
 * How an item ended, logged once: push, text, brief, silent, or waits (the gate said now, but nothing could be sent).
 * `why` replaces the gate's rule when the channel decided (notifications off, the day's hard cap, no way to reach them).
 */
export type Outcome = "push" | "text" | "brief" | "silent" | "waits";
export type OutcomeRule = GateRule | "notifications_off" | "daily_cap" | "no_channel" | "texts_off" | "quiet_hours" | "text_cap";

export async function settle(c: Queryable, a: Admission, outcome: Outcome, now: Date, why?: OutcomeRule): Promise<void> {
  if (a.budgetTaken && (outcome === "waits" || outcome === "brief" || outcome === "silent")) {
    await returnCounter(c, "reach_out_text_account", budgetKey(a.candidate.accountId)).catch(() => {});
  }
  await logDecision(c, a.candidate, outcome, why ?? a.rule, now);
}

/** Logs a decision taken before the gate (the user's notifications switch is off). */
export async function logDecision(c: Queryable, cand: Candidate, outcome: Outcome, rule: OutcomeRule, now: Date): Promise<void> {
  await c.query(
    `INSERT INTO proactive_decisions (account_id, source, reason, urgency, score, decision, rule, created_at)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
    [cand.accountId, cand.source, cand.reason, cand.urgency, cand.score, outcome, rule, now]);
}

/** Deletes decisions and signals past DECISION_KEEP_DAYS. Run by the hourly tidy. */
export async function pruneProactiveDecisions(db: Pick<pg.Pool, "query">, now = new Date()): Promise<number> {
  const before = new Date(now.getTime() - DECISION_KEEP_DAYS * 86_400_000);
  const { rowCount } = await db.query("DELETE FROM proactive_decisions WHERE created_at < $1", [before]);
  const { rowCount: signals } = await db.query("DELETE FROM proactive_signals WHERE created_at < $1", [before]);
  return (rowCount ?? 0) + (signals ?? 0);
}

// ---------- "Less like this" (migration 050) ----------

/** The candidate with the person's feedback applied: a kind they asked for less of has its score lowered. */
async function withFeedback(c: Queryable, cand: Candidate): Promise<Candidate> {
  if (!adjustable(cand.reason)) return cand;
  const { rowCount } = await c.query(
    "SELECT 1 FROM proactive_feedback WHERE account_id = $1 AND reason = $2", [cand.accountId, cand.reason]);
  if (!rowCount) return cand;
  return { ...cand, score: Math.max(0, cand.score - LESS_LIKE_THIS_PENALTY), lessLikeThis: true };
}

/** The reason codes the person asked for less of, oldest first. */
export async function lessLikeThisList(c: Queryable, accountId: string): Promise<ReasonCode[]> {
  const { rows } = await c.query<{ reason: string }>(
    "SELECT reason FROM proactive_feedback WHERE account_id = $1 ORDER BY created_at, reason", [accountId]);
  return rows.map((r) => r.reason).filter(adjustable);
}

/** "Less like this" on (true) or off (false) for one kind; logged as a signal when it changed. */
export async function setLessLikeThis(c: Queryable, accountId: string, reason: ReasonCode, on: boolean, now = new Date()): Promise<void> {
  const { rowCount } = on
    ? await c.query(
      `INSERT INTO proactive_feedback (account_id, reason, created_at) VALUES ($1, $2, $3)
       ON CONFLICT (account_id, reason) DO NOTHING`, [accountId, reason, now])
    : await c.query("DELETE FROM proactive_feedback WHERE account_id = $1 AND reason = $2", [accountId, reason]);
  if (rowCount) await logSignal(c, accountId, on ? "less_like_this" : "show_again", reason, now);
}

/** "Show these again": every kind back to its default. Returns how many kinds were lowered. */
export async function showAllAgain(c: Queryable, accountId: string, now = new Date()): Promise<number> {
  const { rows } = await c.query<{ reason: string }>(
    "DELETE FROM proactive_feedback WHERE account_id = $1 RETURNING reason", [accountId]);
  for (const r of rows) await logSignal(c, accountId, "show_again", r.reason, now);
  return rows.length;
}

export type ProactiveSignal = "less_like_this" | "show_again" | "notifications_off" | "notifications_on";

/** A count for the owner's digest: a fixed code, the kind when there is one, and the time. */
export async function logSignal(c: Queryable, accountId: string, signal: ProactiveSignal, reason: string | null, now = new Date()): Promise<void> {
  await c.query("INSERT INTO proactive_signals (account_id, signal, reason, created_at) VALUES ($1, $2, $3, $4)",
    [accountId, signal, reason, now]);
}

// ---------- the owner's aggregates ----------

export interface ProactiveDigest {
  from: string;
  to: string;
  days: number;
  /** Accounts with an iPhone seen in the window (devices.last_seen_at): the "active users" of the metric. */
  activeAccounts: number;
  /** Unasked notifications queued in the window, and per active account per day. */
  pushes: number;
  pushesPerActivePerDay: number;
  texts: number;
  /** Held back: kept for the brief, never told, or the gate said now but nothing could be sent. */
  held: { brief: number; silent: number; waits: number };
  /** Counts per source and decision, and per rule, for every decision in the window. */
  bySource: Record<string, Record<string, number>>;
  /** Counts per reason code (the kind of item) and decision. */
  byReason: Record<string, Record<string, number>>;
  byRule: Record<string, number>;
  /** What people said back: "less like this" (and per kind), "show these again", the notifications switch off and on. */
  signals: { lessLikeThis: number; showAgain: number; notificationsOff: number; notificationsOn: number };
  lessLikeThisByReason: Record<string, number>;
}

/** Counts only: no account, no message, nothing per person. */
export async function proactiveDigest(db: Pick<pg.Pool, "query">, opts: { days?: number; now?: Date } = {}): Promise<ProactiveDigest> {
  const days = opts.days ?? 7;
  const now = opts.now ?? new Date();
  const from = new Date(now.getTime() - days * 86_400_000);
  const { rows: [a] } = await db.query<{ n: number }>(
    "SELECT count(DISTINCT account_id)::int AS n FROM devices WHERE last_seen_at >= $1 AND last_seen_at <= $2", [from, now]);
  const { rows } = await db.query<{ source: string; reason: string; decision: string; rule: string; n: number }>(
    `SELECT source, reason, decision, rule, count(*)::int AS n FROM proactive_decisions WHERE created_at >= $1 AND created_at <= $2
     GROUP BY source, reason, decision, rule ORDER BY source, reason, decision, rule`, [from, now]);
  const bySource: Record<string, Record<string, number>> = {};
  const byReason: Record<string, Record<string, number>> = {};
  const byRule: Record<string, number> = {};
  const total: Record<string, number> = {};
  for (const r of rows) {
    (bySource[r.source] ??= {})[r.decision] = (bySource[r.source]![r.decision] ?? 0) + r.n;
    (byReason[r.reason] ??= {})[r.decision] = (byReason[r.reason]![r.decision] ?? 0) + r.n;
    byRule[r.rule] = (byRule[r.rule] ?? 0) + r.n;
    total[r.decision] = (total[r.decision] ?? 0) + r.n;
  }
  const { rows: sig } = await db.query<{ signal: string; reason: string | null; n: number }>(
    `SELECT signal, reason, count(*)::int AS n FROM proactive_signals WHERE created_at >= $1 AND created_at <= $2
     GROUP BY signal, reason`, [from, now]);
  const signalTotal = (s: string) => sig.filter((r) => r.signal === s).reduce((n, r) => n + r.n, 0);
  const lessLikeThisByReason: Record<string, number> = {};
  for (const r of sig) if (r.signal === "less_like_this" && r.reason) lessLikeThisByReason[r.reason] = r.n;
  const activeAccounts = a?.n ?? 0;
  const pushes = total.push ?? 0;
  return {
    from: from.toISOString(), to: now.toISOString(), days, activeAccounts, pushes,
    pushesPerActivePerDay: activeAccounts ? Math.round((pushes / activeAccounts / days) * 100) / 100 : 0,
    texts: total.text ?? 0,
    held: { brief: total.brief ?? 0, silent: total.silent ?? 0, waits: total.waits ?? 0 },
    bySource, byReason, byRule,
    signals: {
      lessLikeThis: signalTotal("less_like_this"), showAgain: signalTotal("show_again"),
      notificationsOff: signalTotal("notifications_off"), notificationsOn: signalTotal("notifications_on"),
    },
    lessLikeThisByReason,
  };
}

export function proactiveDigestMarkdown(d: ProactiveDigest): string {
  const lines = [
    `# Doddy unasked: ${d.from.slice(0, 10)} to ${d.to.slice(0, 10)} (${d.days} days)`,
    "",
    `- Active accounts (an iPhone seen in the window): ${d.activeAccounts}`,
    `- Unasked notifications: ${d.pushes} (${d.pushesPerActivePerDay} per active account per day)`,
    `- Unasked texts: ${d.texts}`,
    `- Held back: ${d.held.brief} for the brief, ${d.held.silent} never told, ${d.held.waits} could not be sent (all wait in the app)`,
    "",
    "| Source | push | text | brief | silent | waits |",
    "|---|---|---|---|---|---|",
    ...Object.entries(d.bySource).map(([s, n]) =>
      `| ${s} | ${n.push ?? 0} | ${n.text ?? 0} | ${n.brief ?? 0} | ${n.silent ?? 0} | ${n.waits ?? 0} |`),
    "",
    "| Rule | Decisions |",
    "|---|---|",
    ...Object.entries(d.byRule).sort(([, x], [, y]) => y - x).map(([r, n]) => `| ${r} | ${n} |`),
    "",
    `- "Less like this": ${d.signals.lessLikeThis}; "Show these again": ${d.signals.showAgain}`,
    `- Notifications from Doddy switched off: ${d.signals.notificationsOff} (on again: ${d.signals.notificationsOn})`,
    "",
    "| Less like this, per kind | Times |",
    "|---|---|",
    ...Object.entries(d.lessLikeThisByReason).sort(([, x], [, y]) => y - x).map(([r, n]) => `| ${r} | ${n} |`),
    "",
  ];
  return lines.join("\n");
}
