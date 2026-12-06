// The owner's weekly report (`npm run owner:weekly`): one page of the numbers that say whether Doddy is getting better,
// this window against the one before it. DOD-11 (observable privacy): aggregates only. Nothing here reads or prints an
// account id, a conversation id, a message, a note or any words a person said; account ids are only counted inside SQL.
// A count of 1 to 4 is printed as "<5", and a rate over fewer than 5 accounts is not printed at all.
//
// Sources, each reused rather than copied: proactiveDigest (src/proactiveGate.ts) for what the gate decided and what
// people said back, voiceVerdictDigest (src/voiceVerdicts.ts) for the voice checks, and the recall benchmark committed in
// the repository (docs/quality/evals/*.json and the two reports) for memory recall, which is invented notes, not users.
// The only new queries are those no digest had: unasked notifications per account and day (mean, p90, max), accounts
// (not events) behind each signal, briefs sent, and radar stories seen after a notification.
//
// The learning metrics (cards accepted, "that's wrong") live on the phone only and are not here on purpose.
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import type pg from "pg";
import { DECISION_KEEP_DAYS, DEFAULT_ROUTINE_PUSHES_PER_DAY, proactiveDigest, type ProactiveDigest } from "./proactiveGate.js";
import { voiceVerdictDigest, type VerdictDigest } from "./voiceVerdicts.js";

type Query = Pick<pg.Pool, "query">;

/** Smaller counts of accounts (or of events) are printed as "<5". */
export const SMALL = 5;
/** Two windows must fit in what the hourly tidy keeps (DECISION_KEEP_DAYS, 30). */
export const MAX_DAYS = Math.floor(DECISION_KEEP_DAYS / 2) - 1;
/** The hard cap on unasked notifications per account per day (UNASKED_PUSHES_DAILY_PER_ACCOUNT default). */
const HARD_CAP = 10;
/** "Less like this" and notifications switched off: under this share of active accounts a month. */
const MONTHLY_TARGET = 0.05;

export type Status = "ok" | "watch" | "bad" | "not measured" | "no target";

export interface Metric {
  name: string;
  target: string;
  value: string;
  previous: string;
  status: Status;
  note?: string;
}

export interface Section {
  title: string;
  about?: string;
  metrics: Metric[];
  /** An optional table of counts (already suppressed). */
  table?: { head: string[]; rows: string[][] };
}

export interface OwnerWeekly {
  from: string;
  to: string;
  days: number;
  sections: Section[];
}

// ---------- the numbers per window ----------

export interface WindowNumbers {
  from: Date;
  to: Date;
  days: number;
  /** Accounts with an iPhone seen in the window or since, and registered by its end. */
  activeAccounts: number;
  /** Unasked notifications per active account per day: every push, and routine pushes only. */
  perDay: { mean: number; p90: number; max: number; routineMax: number } | null;
  digest: ProactiveDigest;
  /** Distinct accounts per signal, and per kind for "less like this". */
  signalAccounts: { lessLikeThis: number; notificationsOff: number; lessLikeThisByReason: Record<string, number> };
  briefs: { queued: number; sent: number; accounts: number };
  radar: { told: number; seen: number; accounts: number };
  verdicts: VerdictDigest;
}

/** Nearest-rank percentile of ascending numbers. */
export function percentile(sorted: number[], p: number): number {
  if (!sorted.length) return 0;
  return sorted[Math.max(0, Math.ceil(p * sorted.length) - 1)]!;
}

/**
 * Per account and day counts, padded with zeros for the active account-days without a push. Account ids stay in SQL:
 * the rows that come back are counts only.
 */
async function pushesPerAccountDay(db: Query, from: Date, to: Date, days: number, active: number) {
  const { rows } = await db.query<{ n: number; routine: number }>(
    `SELECT n, routine FROM (
       SELECT LEAST(floor(extract(epoch FROM created_at - $1::timestamptz) / 86400)::int, $3::int - 1) AS d, account_id,
              count(*)::int AS n, count(*) FILTER (WHERE urgency = 'routine')::int AS routine
         FROM proactive_decisions WHERE decision = 'push' AND created_at >= $1 AND created_at <= $2
        GROUP BY 1, 2) cells`, [from, to, days]);
  const cells = Math.max(active * days, rows.length);
  const all = [...rows.map((r) => r.n), ...Array(cells - rows.length).fill(0)].sort((x, y) => x - y);
  const sum = all.reduce((s, n) => s + n, 0);
  return {
    mean: cells ? Math.round((sum / cells) * 100) / 100 : 0,
    p90: percentile(all, 0.9),
    max: all.at(-1) ?? 0,
    routineMax: rows.reduce((m, r) => Math.max(m, r.routine), 0),
  };
}

export async function windowNumbers(db: Query, opts: { days: number; now: Date }): Promise<WindowNumbers> {
  const { days, now } = opts;
  const from = new Date(now.getTime() - days * 86_400_000);
  // Defined the same way for both windows: a device's last_seen_at only moves forward, so a window in the past counts the
  // accounts seen in it or since (registered by its end). For the current window this is "an iPhone seen in it".
  const { rows: [a] } = await db.query<{ n: number }>(
    "SELECT count(DISTINCT account_id)::int AS n FROM devices WHERE last_seen_at >= $1 AND created_at <= $2", [from, now]);
  const activeAccounts = a?.n ?? 0;
  const digest = await proactiveDigest(db, { days, now });
  const perDay = activeAccounts >= SMALL ? await pushesPerAccountDay(db, from, now, days, activeAccounts) : null;
  const { rows: sig } = await db.query<{ signal: string; reason: string | null; accounts: number }>(
    `SELECT signal, reason, count(DISTINCT account_id)::int AS accounts FROM proactive_signals
      WHERE created_at >= $1 AND created_at <= $2 AND signal IN ('less_like_this', 'notifications_off')
      GROUP BY GROUPING SETS ((signal), (signal, reason))`, [from, now]);
  const lessLikeThisByReason: Record<string, number> = {};
  for (const r of sig) if (r.signal === "less_like_this" && r.reason) lessLikeThisByReason[r.reason] = r.accounts;
  // GROUPING SETS: the (signal) set's rows have reason NULL; a less_like_this signal always carries its kind, and
  // notifications_off never does, so the (signal, reason) row for it is the same count.
  const total = (s: string) => sig.filter((r) => r.signal === s && r.reason === null).reduce((m, r) => Math.max(m, r.accounts), 0);
  const { rows: [b] } = await db.query<{ queued: number; sent: number; accounts: number }>(
    `SELECT count(*)::int AS queued, count(*) FILTER (WHERE state = 'sent')::int AS sent,
            count(DISTINCT account_id)::int AS accounts
       FROM outbound_messages WHERE channel = 'push' AND idempotency_key LIKE 'brief:%' AND created_at >= $1 AND created_at <= $2`,
    [from, now]);
  const { rows: [r] } = await db.query<{ told: number; seen: number; accounts: number }>(
    `SELECT count(*)::int AS told, count(*) FILTER (WHERE seen_at IS NOT NULL)::int AS seen,
            count(DISTINCT account_id)::int AS accounts
       FROM radar_hits WHERE told_by = 'push' AND told_at >= $1 AND told_at <= $2`, [from, now]);
  // ids: 0, so no conversation id is even read.
  const verdicts = await voiceVerdictDigest(db, { days, now, ids: 0, topTools: 0 });
  return {
    from, to: now, days, activeAccounts, perDay, digest,
    signalAccounts: { lessLikeThis: total("less_like_this"), notificationsOff: total("notifications_off"), lessLikeThisByReason },
    briefs: { queued: b?.queued ?? 0, sent: b?.sent ?? 0, accounts: b?.accounts ?? 0 },
    radar: { told: r?.told ?? 0, seen: r?.seen ?? 0, accounts: r?.accounts ?? 0 },
    verdicts,
  };
}

// ---------- formatting and status ----------

/** A count: 0, "<5" for 1 to 4, else the number. */
export const count = (n: number): string => (n === 0 ? "0" : n < SMALL ? `<${SMALL}` : String(n));
const pct = (r: number): string => `${Math.round(r * 1000) / 10}%`;

/** A share of accounts; a numerator of 1 to 4 is shown as "<5 of N" so it can't be worked back. */
function accountShare(n: number, of: number): string {
  if (of < SMALL) return `<${SMALL} active accounts`;
  return n > 0 && n < SMALL ? `<${SMALL} of ${of} (<${pct((SMALL - 1) / of)})` : `${n} of ${of} (${pct(n / of)})`;
}

/** Status against the monthly target, from the window's share scaled to 30 days; a suppressed numerator uses 4. */
function monthlyStatus(n: number, of: number, days: number): Status {
  if (of < SMALL) return "not measured";
  const upper = n > 0 && n < SMALL ? SMALL - 1 : n;
  const monthly = (upper / of) * (30 / days);
  return monthly < MONTHLY_TARGET ? "ok" : monthly < MONTHLY_TARGET * 2 ? "watch" : "bad";
}

const upTo = (v: number, ok: number, watch: number): Status => (v <= ok ? "ok" : v <= watch ? "watch" : "bad");

// ---------- the recall benchmark (committed files, invented notes) ----------

interface RecallRow { set: string; mode: string; top3: string; first: string; noMatch: string; honest: string; honestAll: boolean | null }

/** The "Right note in top 3" cell of a row of the report's first summary table, found by the header's words. */
export function reportCell(markdown: string, rowLabel: string, header: string): string | null {
  const lines = markdown.split("\n");
  let cols: string[] | null = null;
  for (const line of lines) {
    if (!line.startsWith("|")) { cols = null; continue; }
    const cells = line.split("|").slice(1, -1).map((c) => c.trim());
    if (!cols) { cols = cells; continue; }
    if (cells[0] === rowLabel) {
      const i = cols.indexOf(header);
      return i >= 0 ? cells[i] ?? null : null;
    }
  }
  return null;
}

function readJson(file: string): unknown {
  try {
    return existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : null;
  } catch {
    return null;
  }
}

/** Reads the committed baselines; any file missing or unreadable makes that row "not measured". */
export function recallRows(repoRoot: string): RecallRow[] | null {
  const evals = path.join(repoRoot, "docs", "quality", "evals");
  const sets = [
    { set: "v1 (76 questions)", golden: "recall_golden_v1.json", report: "RECALL_BENCHMARK.md", v: "v1" },
    { set: "v2 (62 questions: updates, time)", golden: "recall_golden_v2.json", report: "RECALL_BENCHMARK_V2.md", v: "v2" },
  ];
  const out: RecallRow[] = [];
  for (const s of sets) {
    const golden = readJson(path.join(evals, s.golden)) as { queries?: { id: string; relevant?: string[] }[] } | null;
    let report = "";
    try {
      report = readFileSync(path.join(repoRoot, "docs", "quality", s.report), "utf8");
    } catch { /* top 3 then reads "not measured" */ }
    for (const mode of [{ name: "word search (in the app)", file: `recall_baseline_${s.v}.json`, row: ["All", "Word search (shipping)"] },
      { name: "hybrid (off in the app)", file: `recall_baseline_${s.v}_hybrid.json`, row: ["Hybrid"] }]) {
      const base = readJson(path.join(evals, mode.file)) as { queries?: Record<string, { first?: boolean; partial?: boolean; passed?: boolean }> } | null;
      if (!golden?.queries || !base?.queries) {
        out.push({ set: s.set, mode: mode.name, top3: "not measured", first: "not measured", noMatch: "not measured", honest: "not measured", honestAll: null });
        continue;
      }
      const miss = new Set(golden.queries.filter((q) => !q.relevant?.length).map((q) => q.id));
      const answerable = Object.entries(base.queries).filter(([id]) => !miss.has(id)).map(([, r]) => r);
      const none = Object.entries(base.queries).filter(([id]) => miss.has(id)).map(([, r]) => r);
      const frac = (n: number, of: number) => (of ? `${n}/${of} (${Math.round((n / of) * 100)}%)` : "not measured");
      const honest = none.filter((r) => r.passed).length;
      const top3 = mode.row.map((label) => reportCell(report, label, "Right note in top 3")).find((c) => c) ?? "not measured";
      out.push({
        set: s.set, mode: mode.name, top3,
        first: frac(answerable.filter((r) => r.first).length, answerable.length),
        noMatch: frac(none.filter((r) => r.passed && !r.partial).length, none.length),
        honest: frac(honest, none.length),
        honestAll: none.length ? honest === none.length : null,
      });
    }
  }
  return out;
}

// ---------- the report ----------

export async function ownerWeekly(db: Query, opts: { days?: number; now?: Date; repoRoot: string }): Promise<OwnerWeekly> {
  const days = opts.days ?? 7;
  if (!Number.isInteger(days) || days < 1 || days > MAX_DAYS) throw new RangeError(`days must be 1 to ${MAX_DAYS}`);
  const now = opts.now ?? new Date();
  const cur = await windowNumbers(db, { days, now });
  const prev = await windowNumbers(db, { days, now: cur.from });
  return {
    from: cur.from.toISOString(), to: now.toISOString(), days,
    sections: [unasked(cur, prev), feedback(cur, prev), opened(cur, prev), voice(cur, prev), recall(opts.repoRoot)],
  };
}

function unasked(cur: WindowNumbers, prev: WindowNumbers): Section {
  const perDay = (w: WindowNumbers, f: (p: NonNullable<WindowNumbers["perDay"]>) => number) =>
    (w.perDay ? String(f(w.perDay)) : `<${SMALL} active accounts`);
  const st = (f: (p: NonNullable<WindowNumbers["perDay"]>) => Status): Status => (cur.perDay ? f(cur.perDay) : "not measured");
  const sum = (d: ProactiveDigest) => d.pushes + d.texts + d.held.brief + d.held.silent + d.held.waits;
  const decisions = (w: WindowNumbers) => sum(w.digest);
  const metrics: Metric[] = [
    { name: "Active accounts (an iPhone seen)", target: "–", value: count(cur.activeAccounts), previous: count(prev.activeAccounts), status: "no target",
      note: "The previous window counts accounts seen in it or since: a device keeps only its last-seen time." },
    { name: "Unasked notifications per active account per day: mean", target: `≤${DEFAULT_ROUTINE_PUSHES_PER_DAY} plus deadlines`,
      value: perDay(cur, (p) => p.mean), previous: perDay(prev, (p) => p.mean), status: st((p) => upTo(p.mean, 2, 3)) },
    { name: "… p90 of account-days", target: `≤${DEFAULT_ROUTINE_PUSHES_PER_DAY} plus deadlines`,
      value: perDay(cur, (p) => p.p90), previous: perDay(prev, (p) => p.p90), status: st((p) => upTo(p.p90, 2, 4)) },
    { name: "… max of account-days", target: `≤${HARD_CAP} (hard cap)`,
      value: perDay(cur, (p) => p.max), previous: perDay(prev, (p) => p.max), status: st((p) => upTo(p.max, HARD_CAP, HARD_CAP)) },
    { name: "Routine notifications per account-day: max", target: `≤${DEFAULT_ROUTINE_PUSHES_PER_DAY}`,
      value: perDay(cur, (p) => p.routineMax), previous: perDay(prev, (p) => p.routineMax),
      status: st((p) => upTo(p.routineMax, DEFAULT_ROUTINE_PUSHES_PER_DAY, DEFAULT_ROUTINE_PUSHES_PER_DAY)),
      note: "Routine = not awaited and no deadline (a radar story, a deal, a fare)." },
    { name: "Went now (notification or text)", target: "–", value: count(cur.digest.pushes + cur.digest.texts),
      previous: count(prev.digest.pushes + prev.digest.texts), status: decisions(cur) ? "no target" : "not measured" },
    { name: "Held for the brief", target: "–", value: count(cur.digest.held.brief), previous: count(prev.digest.held.brief),
      status: decisions(cur) ? "no target" : "not measured" },
    { name: "Never told", target: "–", value: count(cur.digest.held.silent), previous: count(prev.digest.held.silent),
      status: decisions(cur) ? "no target" : "not measured" },
    { name: "Could not be sent (waits in the app)", target: "–", value: count(cur.digest.held.waits), previous: count(prev.digest.held.waits),
      status: decisions(cur) ? "no target" : "not measured" },
    { name: "Daily briefs sent", target: "≤1 per account per day", value: count(cur.briefs.sent), previous: count(prev.briefs.sent),
      status: cur.briefs.queued ? upTo(cur.briefs.queued, cur.briefs.accounts * cur.days, cur.briefs.accounts * cur.days) : "not measured",
      note: cur.briefs.queued !== cur.briefs.sent ? `${count(cur.briefs.queued)} queued in the window` : undefined },
  ];
  const reasons = [...new Set([...Object.keys(cur.digest.byReason), ...Object.keys(prev.digest.byReason)])].sort();
  const cell = (d: ProactiveDigest, r: string, ...k: string[]) => count(k.reduce((n, x) => n + (d.byReason[r]?.[x] ?? 0), 0));
  return {
    title: "Unasked notifications",
    about: "What Doddy told people without being asked, from the gate's log (proactive_decisions). Counts only.",
    metrics: metrics.map(clean),
    table: reasons.length ? {
      head: ["Reason code", "Now", "Brief", "Never told", "Could not be sent", "Now (previous)", "Brief (previous)", "Never told (previous)"],
      rows: reasons.map((r) => [r, cell(cur.digest, r, "push", "text"), cell(cur.digest, r, "brief"), cell(cur.digest, r, "silent"),
        cell(cur.digest, r, "waits"), cell(prev.digest, r, "push", "text"), cell(prev.digest, r, "brief"), cell(prev.digest, r, "silent")]),
    } : undefined,
  };
}

function feedback(cur: WindowNumbers, prev: WindowNumbers): Section {
  const target = `<${MONTHLY_TARGET * 100}% of active accounts a month`;
  const metrics: Metric[] = [
    { name: "\"Less like this\": accounts that used it", target,
      value: accountShare(cur.signalAccounts.lessLikeThis, cur.activeAccounts),
      previous: accountShare(prev.signalAccounts.lessLikeThis, prev.activeAccounts),
      status: monthlyStatus(cur.signalAccounts.lessLikeThis, cur.activeAccounts, cur.days) },
    { name: "Notifications from Doddy switched off: accounts", target,
      value: accountShare(cur.signalAccounts.notificationsOff, cur.activeAccounts),
      previous: accountShare(prev.signalAccounts.notificationsOff, prev.activeAccounts),
      status: monthlyStatus(cur.signalAccounts.notificationsOff, cur.activeAccounts, cur.days) },
  ];
  const kinds = [...new Set([...Object.keys(cur.signalAccounts.lessLikeThisByReason), ...Object.keys(prev.signalAccounts.lessLikeThisByReason)])].sort();
  for (const k of kinds) {
    const n = cur.signalAccounts.lessLikeThisByReason[k] ?? 0;
    metrics.push({ name: `"Less like this" on ${k}`, target, value: accountShare(n, cur.activeAccounts),
      previous: accountShare(prev.signalAccounts.lessLikeThisByReason[k] ?? 0, prev.activeAccounts),
      status: monthlyStatus(n, cur.activeAccounts, cur.days) });
  }
  return {
    title: "What people said back",
    about: "Accounts (not taps) per signal, as a share of active accounts. Status scales the window's share to 30 days.",
    metrics: metrics.map(clean),
  };
}

function opened(cur: WindowNumbers, prev: WindowNumbers): Section {
  const seen = (w: WindowNumbers) => (w.radar.accounts < SMALL ? `<${SMALL} accounts told` : `${w.radar.seen} of ${w.radar.told} (${pct(w.radar.seen / w.radar.told)})`);
  const none = "No server state records whether the person opened it.";
  return {
    title: "Unasked items opened",
    metrics: ([
      { name: "Radar stories told by notification, later seen in the app", target: "–", value: seen(cur), previous: seen(prev),
        status: cur.radar.accounts < SMALL ? "not measured" : "no target", note: "radar_hits.seen_at: the app's radar list was opened." },
      { name: "Leaflet deals (deal watches)", target: "–", value: "not measured", previous: "not measured", status: "not measured", note: none },
      { name: "Fares (fare watches)", target: "–", value: "not measured", previous: "not measured", status: "not measured", note: none },
      { name: "Results (tasks, calls, files, Studio)", target: "–", value: "not measured", previous: "not measured", status: "not measured",
        note: `${none} A task's acknowledged_at is the app saving the result, not the person reading it.` },
    ] satisfies Metric[]).map(clean),
  };
}

function voice(cur: WindowNumbers, prev: WindowNumbers): Section {
  const v = cur.verdicts;
  const p = prev.verdicts;
  const enough = (d: VerdictDigest) => d.conversations >= SMALL;
  const rate = (d: VerdictDigest, n: number, of: number) => (!d.conversations ? "not measured" : !enough(d) ? `<${SMALL} conversations` : of ? pct(n / of) : "–");
  const trend = (now: number | null, before: number | null): Status => {
    if (now === null || !enough(v)) return "not measured";
    if (before === null || !enough(p)) return "no target";
    return now <= before ? "ok" : now - before <= 0.05 ? "watch" : "bad";
  };
  const failedRate = (d: VerdictDigest) => (d.conversations ? d.failedConversations / d.conversations : null);
  const metrics: Metric[] = [
    { name: "Conversations evaluated", target: "–", value: v.conversations ? count(v.conversations) : "not measured",
      previous: p.conversations ? count(p.conversations) : "not measured", status: v.conversations ? "no target" : "not measured",
      note: v.conversations ? undefined : "Nothing arrives while the ElevenLabs post-call webhook is off (docs/OWNER_QUEUE.md)." },
    { name: "Conversations failing a criterion", target: "lower than last week", value: rate(v, v.failedConversations, v.conversations),
      previous: rate(p, p.failedConversations, p.conversations), status: trend(failedRate(v), failedRate(p)) },
  ];
  const ids = [...new Set([...v.criteria.map((c) => c.id), ...p.criteria.map((c) => c.id)])].sort();
  for (const id of ids) {
    const c = v.criteria.find((x) => x.id === id);
    const b = p.criteria.find((x) => x.id === id);
    const show = (d: VerdictDigest, x: typeof c) =>
      (!x ? "not measured" : !enough(d) ? `<${SMALL} conversations` : x.failureRate === null ? "–" : pct(x.failureRate));
    metrics.push({ name: `Failure rate: ${id}`, target: "lower than last week", value: show(v, c), previous: show(p, b),
      status: trend(c?.failureRate ?? null, b?.failureRate ?? null) });
  }
  return {
    title: "Voice checks",
    about: "ElevenLabs' scoring of the main agent's conversations (voice_verdicts). Failure rate = failures / (failures + successes).",
    metrics: metrics.map(clean),
  };
}

function recall(repoRoot: string): Section {
  const rows = recallRows(repoRoot) ?? [];
  const metrics: Metric[] = [];
  for (const r of rows) {
    metrics.push({ name: `Right note in top 3, ${r.set}, ${r.mode}`, target: "–", value: r.top3, previous: "–",
      status: r.top3 === "not measured" ? "not measured" : "no target" });
    metrics.push({ name: `Honest answer when no note answers, ${r.set}, ${r.mode}`, target: "100%", value: r.honest, previous: "–",
      status: r.honestAll === null ? "not measured" : r.honestAll ? "ok" : "bad",
      note: `Said "no match": ${r.noMatch}; the rest flagged the answer as partial. Right note first: ${r.first}.` });
  }
  return {
    title: "Memory recall (invented notes, not real users)",
    about: "The recall benchmark committed in the repository (docs/quality/evals, docs/quality/RECALL_BENCHMARK*.md): invented notes and "
      + "questions run in CI, not people's memories. It changes only when the baseline is raised on purpose, so there is no previous week.",
    metrics: metrics.map(clean),
  };
}

/** Drops an undefined note so the objects compare and print cleanly. */
function clean(m: Metric): Metric {
  return m.note === undefined ? { name: m.name, target: m.target, value: m.value, previous: m.previous, status: m.status } : m;
}

// ---------- output ----------

const mdCell = (s: string) => s.replace(/\|/g, "\\|").replace(/\n/g, " ");

export function ownerWeeklyMarkdown(r: OwnerWeekly): string {
  const out = [`# Doddy, week by week: ${r.from.slice(0, 10)} to ${r.to.slice(0, 10)} (${r.days} days, against the ${r.days} before)`, "",
    `Aggregates only: no account, no conversation, no words. A count of 1 to 4 reads "<${SMALL}".`, ""];
  for (const s of r.sections) {
    out.push(`## ${s.title}`, "");
    if (s.about) out.push(s.about, "");
    out.push("| Metric | Target | This window | Previous | Status |", "|---|---|---|---|---|");
    for (const m of s.metrics) out.push(`| ${mdCell(m.name)} | ${mdCell(m.target)} | ${mdCell(m.value)} | ${mdCell(m.previous)} | ${m.status} |`);
    const notes = s.metrics.filter((m) => m.note);
    if (notes.length) out.push("", ...notes.map((m) => `- ${m.name}: ${m.note}`));
    if (s.table) {
      out.push("", `| ${s.table.head.map(mdCell).join(" | ")} |`, `|${s.table.head.map(() => "---").join("|")}|`,
        ...s.table.rows.map((row) => `| ${row.map(mdCell).join(" | ")} |`));
    }
    out.push("");
  }
  return out.join("\n");
}

const esc = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
const statusClass = (s: Status) => s.replace(/ /g, "-");

/** One self-contained page: inline styles, no scripts, no fonts or images from anywhere. */
export function ownerWeeklyHtml(r: OwnerWeekly): string {
  const title = `Doddy, week by week: ${r.from.slice(0, 10)} to ${r.to.slice(0, 10)}`;
  const parts: string[] = [];
  for (const s of r.sections) {
    parts.push(`<section><h2>${esc(s.title)}</h2>`);
    if (s.about) parts.push(`<p class="about">${esc(s.about)}</p>`);
    parts.push("<table><thead><tr><th>Metric</th><th>Target</th><th>This window</th><th>Previous</th><th>Status</th></tr></thead><tbody>");
    for (const m of s.metrics) {
      parts.push(`<tr><td>${esc(m.name)}${m.note ? `<div class="note">${esc(m.note)}</div>` : ""}</td><td>${esc(m.target)}</td>`
        + `<td class="num">${esc(m.value)}</td><td class="num">${esc(m.previous)}</td>`
        + `<td><span class="status ${statusClass(m.status)}">${esc(m.status)}</span></td></tr>`);
    }
    parts.push("</tbody></table>");
    if (s.table) {
      parts.push(`<table class="counts"><thead><tr>${s.table.head.map((h) => `<th>${esc(h)}</th>`).join("")}</tr></thead><tbody>`
        + s.table.rows.map((row) => `<tr>${row.map((c, i) => `<td${i ? ' class="num"' : ""}>${esc(c)}</td>`).join("")}</tr>`).join("")
        + "</tbody></table>");
    }
    parts.push("</section>");
  }
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
<title>${esc(title)}</title>
<style>
  body { font: 15px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; margin: 2rem auto; max-width: 70rem; padding: 0 1rem; color: #1d1d1f; background: #fbfaf7; }
  h1 { font-size: 1.5rem; margin-bottom: .25rem; }
  h2 { font-size: 1.15rem; margin: 2rem 0 .5rem; }
  .about, .lede { color: #555; margin: .25rem 0 .75rem; }
  table { border-collapse: collapse; width: 100%; margin: .5rem 0 1rem; background: #fff; }
  th, td { border-bottom: 1px solid #e6e3dc; padding: .4rem .6rem; text-align: left; vertical-align: top; }
  th { font-weight: 600; background: #f3f1ec; }
  td.num { font-variant-numeric: tabular-nums; white-space: nowrap; }
  .note { color: #666; font-size: .85em; margin-top: .2rem; }
  .status { display: inline-block; padding: .05rem .5rem; border-radius: .75rem; font-size: .85em; white-space: nowrap; }
  .ok { background: #dff3e4; color: #145a2a; }
  .watch { background: #fff1cc; color: #6b4e00; }
  .bad { background: #fbdcdc; color: #8a1c1c; }
  .not-measured { background: #ececec; color: #555; }
  .no-target { background: #eef1f8; color: #3a4a6b; }
  @media (prefers-color-scheme: dark) {
    body { background: #161616; color: #eee; } table { background: #1f1f1f; } th { background: #2a2a2a; }
    th, td { border-color: #333; } .about, .lede, .note { color: #aaa; }
  }
</style>
</head>
<body>
<h1>${esc(title)}</h1>
<p class="lede">${r.days} days against the ${r.days} before. Aggregates only: no account, no conversation, no words. A count of 1 to 4 reads "&lt;${SMALL}".</p>
${parts.join("\n")}
</body>
</html>
`;
}
