// The owner's weekly report (src/ownerWeekly.ts, scripts/owner-weekly.mjs; DOD-11 observable privacy): aggregates are
// right, counts of 1 to 4 read "<5", rates over fewer than 5 accounts are not printed, missing data reads "not measured",
// and no account id, conversation id or other id reaches the Markdown or the HTML.
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { after, before, beforeEach, describe, test } from "node:test";
import type { Db } from "../src/db.js";
import {
  count, MAX_DAYS, ownerWeekly, ownerWeeklyHtml, ownerWeeklyMarkdown, percentile, recallRows, reportCell, type OwnerWeekly,
} from "../src/ownerWeekly.js";
import { dbSkip, freshDb, TEST_DATABASE_URL } from "./helpers.js";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../..");
const NOW = new Date("2026-12-06T12:00:00Z");
const DAY = 86_400_000;
const UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i;
const metric = (r: OwnerWeekly, name: string) => {
  const m = r.sections.flatMap((s) => s.metrics).find((x) => x.name === name);
  assert.ok(m, `metric ${name}`);
  return m;
};

describe("owner weekly: the pieces (pure)", () => {
  test("small counts read <5; zero and five and up are printed", () => {
    assert.deepEqual([0, 1, 4, 5, 12].map(count), ["0", "<5", "<5", "5", "12"]);
  });

  test("nearest-rank p90", () => {
    assert.equal(percentile([], 0.9), 0);
    assert.equal(percentile([0, 0, 0, 0, 0, 0, 0, 0, 0, 7], 0.9), 0);
    assert.equal(percentile([0, 0, 0, 0, 0, 0, 0, 0, 3, 7], 0.9), 3);
    assert.ok(MAX_DAYS * 2 <= 30, "two windows fit in the 30 days the log keeps");
  });

  test("memory recall comes from the committed benchmark: top 3 from the report, honest no-match from the baselines", () => {
    const rows = recallRows(REPO_ROOT)!;
    assert.equal(rows.length, 4);
    const v2 = rows.find((r) => r.set.startsWith("v2") && r.mode.startsWith("word"))!;
    // The same cell, read straight from the report, so the test follows the baseline when it is raised on purpose.
    const report = readFileSync(path.join(REPO_ROOT, "docs/quality/RECALL_BENCHMARK_V2.md"), "utf8");
    assert.equal(v2.top3, reportCell(report, "All", "Right note in top 3"));
    // Shapes only: the question counts grow when questions are added to the set (#610 took v2 from 48 to 52
    // answerable questions and broke a test that pinned 48), so the denominators are compared, not fixed.
    const denominator = (cell: string): string => /^\d+\/(\d+) \(\d+%\)$/.exec(cell)?.[1] ?? `not a count: ${cell}`;
    assert.match(v2.top3, /^\d+\/\d+ \(\d+%\)$/);
    assert.match(v2.honest, /^\d+\/\d+ \(\d+%\)$/);
    assert.equal(denominator(v2.noMatch), denominator(v2.honest), "no-match and honest count the same no-answer questions");
    const hybrid = rows.find((r) => r.set.startsWith("v2") && r.mode.startsWith("hybrid"))!;
    assert.equal(denominator(hybrid.top3), denominator(v2.top3), "word search and hybrid answer the same questions");
  });

  test("no benchmark files: every recall row reads not measured", () => {
    const empty = mkdtempSync(path.join(tmpdir(), "owner-weekly-"));
    for (const r of recallRows(empty)!) {
      assert.deepEqual([r.top3, r.first, r.noMatch, r.honest, r.honestAll], ["not measured", "not measured", "not measured", "not measured", null]);
    }
  });

  test("the script: its options, and no database address means no run", async () => {
    const script = (await import(new URL("../../scripts/owner-weekly.mjs", import.meta.url).href)) as {
      parseArgs(argv: string[]): { days?: number; format?: string; error?: string };
      run(argv: string[], io: { env: Record<string, string | undefined>; stdout: (s: string) => void; stderr: (s: string) => void }): Promise<number>;
    };
    assert.deepEqual(script.parseArgs([]), { days: 7, format: "md" });
    assert.deepEqual(script.parseArgs(["--days", "14", "--format", "html"]), { days: 14, format: "html" });
    for (const bad of [["--days", "15"], ["--days", "0"], ["--format", "pdf"], ["--format"], ["--ids", "3"]]) assert.ok(script.parseArgs(bad).error, bad.join(" "));
    const err: string[] = [];
    assert.equal(await script.run(["--days", "x"], { env: {}, stdout: () => {}, stderr: (s) => err.push(s) }), 64);
    assert.equal(await script.run([], { env: {}, stdout: () => {}, stderr: (s) => err.push(s) }), 2);
    assert.match(err.join("\n"), /DATABASE_URL is not set/);
  });
});

describe("owner weekly, against real Postgres", { skip: dbSkip }, () => {
  let db: Db;
  const ids: string[] = [];

  before(async () => {
    db = await freshDb();
  });
  after(async () => {
    await db?.end();
  });
  beforeEach(async () => {
    for (const t of ["proactive_decisions", "proactive_signals", "outbound_messages", "voice_verdicts", "devices", "accounts"]) {
      await db.query(`DELETE FROM ${t}`);
    }
    ids.length = 0;
  });

  /** An account with an iPhone last seen at `seen`. */
  async function account(seen: Date): Promise<string> {
    const id = randomUUID();
    ids.push(id);
    await db.query("INSERT INTO accounts (id, created_at) VALUES ($1, '2026-01-01')", [id]);
    await db.query(
      "INSERT INTO devices (id, account_id, token_hash, created_at, last_seen_at) VALUES ($1, $2, $3, '2026-01-01', $4)",
      [randomUUID(), id, randomBytes(32), seen]);
    return id;
  }
  async function decision(accountId: string, at: Date, decision: string, urgency = "routine", reason = "deal_found") {
    await db.query(
      `INSERT INTO proactive_decisions (account_id, source, reason, urgency, score, decision, rule, created_at)
       VALUES ($1, 'deal_watch', $2, $3, 70, $4, 'high_value', $5)`, [accountId, reason, urgency, decision, at]);
  }
  async function verdict(conversation: string, result: "success" | "failure", at: Date) {
    await db.query(
      `INSERT INTO voice_verdicts (conversation_id, criterion_id, agent_id, day, result, duration_bucket, received_at)
       VALUES ($1, 'answers_correctly', 'agent_x', $2::date, $3, 'under_30s', $2)`, [conversation, at.toISOString().slice(0, 10), result]);
  }
  const both = (r: OwnerWeekly) => ownerWeeklyMarkdown(r) + ownerWeeklyHtml(r);

  test("an empty database: every measured number reads not measured, nothing is invented", async () => {
    const r = await ownerWeekly(db, { days: 7, now: NOW, repoRoot: REPO_ROOT });
    assert.equal(metric(r, "Unasked notifications per active account per day: mean").status, "not measured");
    assert.equal(metric(r, "Unasked notifications per active account per day: mean").value, "<5 active accounts");
    assert.equal(metric(r, "Held for the brief").status, "not measured");
    assert.equal(metric(r, "Daily briefs sent").status, "not measured");
    assert.equal(metric(r, "\"Less like this\": accounts that used it").status, "not measured");
    assert.equal(metric(r, "Conversations evaluated").value, "not measured");
    assert.equal(metric(r, "Conversations failing a criterion").status, "not measured");
    assert.equal(metric(r, "Radar stories told by notification, later seen in the app").status, "not measured");
    for (const kind of ["Leaflet deals (deal watches)", "Fares (fare watches)", "Results (tasks, calls, files, Studio)"]) {
      assert.equal(metric(r, kind).value, "not measured");
    }
    // The committed benchmark is still there: recall is measured even with an empty database.
    assert.notEqual(metric(r, "Right note in top 3, v2 (62 questions: updates, time), word search (in the app)").status, "not measured");
  });

  test("aggregates: per account-day mean, p90 and max, routine max, held, briefs, signals and voice, this week against the last", async () => {
    const active = [];
    for (let i = 0; i < 6; i++) active.push(await account(new Date(NOW.getTime() - DAY)));
    await account(new Date("2026-10-01")); // not active in either window
    const [a, b, c] = active as [string, string, string];
    const today = new Date(NOW.getTime() - 2 * 3600_000);
    // This window: a gets 3 notifications in one day (1 routine), b gets 1 routine; 2 held for the brief, 1 never told.
    await decision(a, today, "push", "routine");
    await decision(a, today, "push", "awaited", "task_done");
    await decision(a, today, "push", "awaited", "task_done");
    await decision(b, new Date(NOW.getTime() - 3 * DAY), "push", "routine");
    await decision(b, today, "brief");
    await decision(c, today, "brief");
    await decision(c, today, "silent");
    // The window before: c got 5 routine notifications in one day (over budget).
    for (let i = 0; i < 5; i++) await decision(c, new Date(NOW.getTime() - 9 * DAY), "push", "routine");
    // One account said "less like this" on deals; nobody switched notifications off.
    await db.query("INSERT INTO proactive_signals (account_id, signal, reason, created_at) VALUES ($1, 'less_like_this', 'deal_found', $2)", [a, today]);
    await db.query("INSERT INTO proactive_signals (account_id, signal, reason, created_at) VALUES ($1, 'less_like_this', 'deal_found', $2)", [a, today]);
    // One brief went out.
    await db.query(
      `INSERT INTO outbound_messages (id, account_id, channel, idempotency_key, send_at, state, created_at)
       VALUES ($1, $2, 'push', 'brief:2026-12-06', $3, 'sent', $3)`, [randomUUID(), b, today]);
    // Voice: 6 conversations this window, 3 failing; 5 the window before, 1 failing.
    for (let i = 0; i < 6; i++) await verdict(`conv_now_${i}`, i < 3 ? "failure" : "success", today);
    for (let i = 0; i < 5; i++) await verdict(`conv_before_${i}`, i < 1 ? "failure" : "success", new Date(NOW.getTime() - 9 * DAY));

    const r = await ownerWeekly(db, { days: 7, now: NOW, repoRoot: REPO_ROOT });
    assert.equal(metric(r, "Active accounts (an iPhone seen)").value, "6");
    // 4 notifications over 6 accounts x 7 days.
    assert.deepEqual([metric(r, "Unasked notifications per active account per day: mean").value, metric(r, "… p90 of account-days").value,
      metric(r, "… max of account-days").value], [String(Math.round((4 / 42) * 100) / 100), "0", "3"]);
    assert.equal(metric(r, "Unasked notifications per active account per day: mean").status, "ok");
    const routine = metric(r, "Routine notifications per account-day: max");
    assert.deepEqual([routine.value, routine.previous, routine.status], ["1", "5", "ok"]);
    // Counts of 1 to 4 read <5.
    assert.deepEqual([metric(r, "Went now (notification or text)").value, metric(r, "Held for the brief").value,
      metric(r, "Never told").value, metric(r, "Daily briefs sent").value], ["<5", "<5", "<5", "<5"]);
    assert.equal(metric(r, "Went now (notification or text)").previous, "5");
    // Per reason code, now and before.
    const table = r.sections[0]!.table!;
    assert.deepEqual(table.rows.find((row) => row[0] === "task_done"), ["task_done", "<5", "0", "0", "0", "0", "0", "0"]);
    assert.deepEqual(table.rows.find((row) => row[0] === "deal_found"), ["deal_found", "<5", "<5", "<5", "0", "5", "0", "0"]);
    // Accounts, not taps: one account (two taps) said "less like this"; shown as <5 of 6 and judged on the worst case.
    const less = metric(r, "\"Less like this\": accounts that used it");
    assert.match(less.value, /^<5 of 6 /);
    assert.equal(less.status, "bad");
    assert.deepEqual([metric(r, "Notifications from Doddy switched off: accounts").value, metric(r, "Notifications from Doddy switched off: accounts").status],
      ["0 of 6 (0%)", "ok"]);
    assert.match(metric(r, "\"Less like this\" on deal_found").value, /^<5 of 6/);
    // Voice: 50% failing now against 20% before.
    const failing = metric(r, "Conversations failing a criterion");
    assert.deepEqual([failing.value, failing.previous, failing.status], ["50%", "20%", "bad"]);
    assert.deepEqual([metric(r, "Failure rate: answers_correctly").value, metric(r, "Conversations evaluated").value], ["50%", "6"]);

    const out = both(r);
    assert.equal(UUID.test(out), false, "no account or other id in the report");
    for (const id of ids) assert.equal(out.includes(id), false);
    assert.equal(/conv_(now|before)_/.test(out), false, "no conversation id in the report");
  });

  test("fewer than 5 active accounts: per-account numbers and rates are not printed", async () => {
    const a = await account(new Date(NOW.getTime() - DAY));
    await account(new Date(NOW.getTime() - DAY));
    for (let i = 0; i < 7; i++) await decision(a, new Date(NOW.getTime() - 3600_000), "push");
    await db.query("INSERT INTO proactive_signals (account_id, signal, created_at) VALUES ($1, 'notifications_off', $2)", [a, NOW]);
    const r = await ownerWeekly(db, { days: 7, now: NOW, repoRoot: REPO_ROOT });
    assert.equal(metric(r, "Active accounts (an iPhone seen)").value, "<5");
    for (const name of ["Unasked notifications per active account per day: mean", "… max of account-days", "Routine notifications per account-day: max"]) {
      assert.deepEqual([metric(r, name).value, metric(r, name).status], ["<5 active accounts", "not measured"], name);
    }
    const off = metric(r, "Notifications from Doddy switched off: accounts");
    assert.deepEqual([off.value, off.status], ["<5 active accounts", "not measured"]);
    // A total of 5 or more events is still a total over the whole service.
    assert.equal(metric(r, "Went now (notification or text)").value, "7");
    assert.equal(UUID.test(both(r)), false);
  });

  test("the script prints one self-contained HTML page", async () => {
    await account(new Date(NOW.getTime() - DAY));
    const script = (await import(new URL("../../scripts/owner-weekly.mjs", import.meta.url).href)) as {
      run(argv: string[], io: object): Promise<number>;
    };
    let html = "";
    const code = await script.run(["--format", "html"], {
      env: { DATABASE_URL: TEST_DATABASE_URL }, stdout: (s: string) => { html += s; }, stderr: () => {}, now: NOW, repoRoot: REPO_ROOT,
    });
    assert.equal(code, 0);
    assert.match(html, /^<!DOCTYPE html>/);
    assert.match(html, /Memory recall \(invented notes, not real users\)/);
    assert.equal(/<script|<link|<img|src=|url\(|https?:\/\//i.test(html), false, "no external assets and no script");
    assert.equal(UUID.test(html), false);
  });
});
