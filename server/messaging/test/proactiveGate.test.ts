// The one gate for unasked items (src/proactiveGate.ts; phase 3, "earn proactivity"; DOD-10, DOD-11): the pure rules,
// every decision path through reachOut against real Postgres (awaited, deadline, high value within the day's budget,
// over the budget, routine, low value, notifications off, no channel, the hard cap), the log of codes only, its 30-day
// prune, and the owner's aggregates (counts only). Nothing here calls APNs or Twilio.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { after, afterEach, before, describe, test } from "node:test";
import type { FastifyInstance } from "fastify";
import type { Db } from "../src/db.js";
import { DEFAULT_UNASKED_PUSHES_PER_DAY } from "../src/config.js";
import {
  candidate, decide, DEFAULT_ROUTINE_PUSHES_PER_DAY, proactiveDigest, proactiveDigestMarkdown, pruneProactiveDecisions, PUSH_AT,
  REASONS, routineBudget, SILENT_BELOW, type ReasonCode,
} from "../src/proactiveGate.js";
import { configureReachOut, reachOut, type ReachOutMessage } from "../src/reachOut.js";
import { QUIET_HOURS_DEFAULT } from "../src/quietHours.js";
import { dbSkip, freshDb, testApp, testCipher } from "./helpers.js";

const A = "00000000-0000-4000-8000-000000000001";

describe("the gate's rules (pure)", () => {
  test("results the user waits for and deadline items may interrupt whatever their score", () => {
    for (const reason of ["task_done", "task_failed", "call_answered", "item_ready", "file_ready", "radar_summary"] as ReasonCode[]) {
      assert.deepEqual(decide(candidate(A, reason), false), { decision: "now", rule: "awaited" }, reason);
    }
    assert.deepEqual(decide(candidate(A, "deal_found", { deadline: true }), false), { decision: "now", rule: "deadline" });
    assert.deepEqual(decide(candidate(A, "fare_below_typical", { deadline: true }), false), { decision: "now", rule: "deadline" });
    // An awaited item stays awaited with or without a deadline.
    assert.equal(candidate(A, "call_answered", { deadline: true }).urgency, "awaited");
  });

  test("a routine item: high value within the budget, else the brief; low value is never told", () => {
    assert.deepEqual(decide(candidate(A, "price_below_limit"), true), { decision: "now", rule: "high_value" });
    assert.deepEqual(decide(candidate(A, "price_below_limit"), false), { decision: "brief", rule: "over_budget" });
    assert.deepEqual(decide(candidate(A, "deal_found"), true), { decision: "brief", rule: "routine" });
    assert.deepEqual(decide(candidate(A, "fare_below_typical"), true), { decision: "brief", rule: "routine" });
    assert.deepEqual(decide({ ...candidate(A, "deal_found"), score: SILENT_BELOW - 1 }, true), { decision: "silent", rule: "low_value" });
    assert.deepEqual(decide({ ...candidate(A, "deal_found"), score: PUSH_AT }, true), { decision: "now", rule: "high_value" });
  });

  test("every reason code names a known source, fits the log's check, and has a score from 0 to 100", () => {
    for (const [code, r] of Object.entries(REASONS)) {
      assert.match(code, /^[a-z_]{1,40}$/);
      assert.match(r.source, /^[a-z_]{1,32}$/);
      assert.ok(r.score >= 0 && r.score <= 100, code);
      assert.equal(candidate(A, code as ReasonCode).source, r.source);
    }
  });

  test("the day's budget defaults to 2 and is never above the hard cap on unasked notifications", () => {
    try {
      configureReachOut({ pushesPerDay: DEFAULT_UNASKED_PUSHES_PER_DAY, quietHours: QUIET_HOURS_DEFAULT });
      assert.equal(routineBudget(), DEFAULT_ROUTINE_PUSHES_PER_DAY);
      assert.equal(DEFAULT_ROUTINE_PUSHES_PER_DAY, 2);
      configureReachOut({ pushesPerDay: 1, routinePushesPerDay: 5, quietHours: QUIET_HOURS_DEFAULT });
      assert.equal(routineBudget(), 1);
      configureReachOut({ pushesPerDay: 10, routinePushesPerDay: 0, quietHours: QUIET_HOURS_DEFAULT });
      assert.equal(routineBudget(), 0);
    } finally {
      configureReachOut({ pushesPerDay: DEFAULT_UNASKED_PUSHES_PER_DAY, quietHours: QUIET_HOURS_DEFAULT });
    }
  });
});

describe("the gate in reachOut, against real Postgres", { skip: dbSkip }, () => {
  let db: Db;
  let app: FastifyInstance;

  before(async () => {
    db = await freshDb();
    ({ app } = await testApp(db));
  });
  after(async () => {
    await app?.close();
    await db?.end();
  });
  afterEach(() => configureReachOut({ pushesPerDay: DEFAULT_UNASKED_PUSHES_PER_DAY, quietHours: QUIET_HOURS_DEFAULT }));

  let accounts = 0;
  async function user(opts: { push?: boolean; texts?: boolean } = {}) {
    const r = await app.inject({ method: "POST", url: "/v1/accounts", remoteAddress: `10.8.0.${++accounts}` });
    const { accountId, deviceToken } = r.json() as { accountId: string; deviceToken: string };
    const h = { authorization: `Bearer ${deviceToken}` };
    if (opts.texts) {
      const phone = `+48501${String(100000 + accounts).slice(-6)}`;
      assert.equal((await app.inject({ method: "POST", url: "/v1/phone/verification/check", headers: h, payload: { phone, code: "123456" } })).statusCode, 200);
      assert.equal((await app.inject({ method: "PUT", url: "/v1/phone/sms-consent", headers: h, payload: { consent: true, textVersion: "sms-v1" } })).statusCode, 204);
    }
    if (opts.push) {
      assert.equal((await app.inject({ method: "PUT", url: "/v1/device/push-token", headers: h,
        payload: { token: randomBytes(32).toString("hex"), environment: "sandbox" } })).statusCode, 204);
    }
    return { accountId, h };
  }
  const NOON = new Date("2026-12-01T11:00:00Z"); // 12:00 in Warsaw
  let events = 0;
  const message = (accountId: string, reason: ReasonCode, over: Partial<ReachOutMessage> = {}): ReachOutMessage => {
    const n = ++events;
    return {
      accountId, reason, pushKey: `gate-test:${n}`, textKey: `gate-test-text:${n}`,
      pushBody: "Gotowe. Wynik czeka w aplikacji.", textBody: "Doddy: gotowe. Wynik czeka w aplikacji.",
      now: NOON, cipher: testCipher, pushConfigured: true, ...over,
    };
  };
  const decisions = async (accountId: string) => (await db.query<{ reason: string; decision: string; rule: string }>(
    "SELECT reason, decision, rule FROM proactive_decisions WHERE account_id = $1 ORDER BY id", [accountId])).rows
    .map((r) => `${r.reason}:${r.decision}:${r.rule}`);
  const queued = async (accountId: string) => (await db.query<{ channel: string }>(
    "SELECT channel FROM outbound_messages WHERE account_id = $1 ORDER BY created_at, channel", [accountId])).rows.map((r) => r.channel);

  test("results the user waits for always go, past the day's routine budget", async () => {
    const u = await user({ push: true });
    const results = [];
    for (let i = 0; i < 4; i++) results.push(await reachOut(db, message(u.accountId, "call_answered")));
    assert.deepEqual(results, ["push", "push", "push", "push"]);
    assert.deepEqual(await decisions(u.accountId), Array(4).fill("call_answered:push:awaited"));
  });

  test("routine items of high value: two a day interrupt, the rest are held for the brief and wait in the app", async () => {
    const u = await user({ push: true, texts: true });
    const results = [];
    for (let i = 0; i < 4; i++) results.push(await reachOut(db, message(u.accountId, "price_below_limit")));
    assert.deepEqual(results, ["push", "push", "waits", "waits"]);
    assert.deepEqual(await queued(u.accountId), ["push", "push"], "no text stands in for a held item");
    assert.deepEqual(await decisions(u.accountId), [
      "price_below_limit:push:high_value", "price_below_limit:push:high_value",
      "price_below_limit:brief:over_budget", "price_below_limit:brief:over_budget",
    ]);
    // A result the user waits for, and a deadline item, still go after the budget is used.
    assert.equal(await reachOut(db, message(u.accountId, "task_done")), "push");
    assert.equal(await reachOut(db, message(u.accountId, "deal_found", { deadline: true })), "push");
    assert.deepEqual((await decisions(u.accountId)).slice(4), ["task_done:push:awaited", "deal_found:push:deadline"]);
  });

  test("routine items of lower value wait for the brief, with no budget used", async () => {
    const u = await user({ push: true });
    assert.equal(await reachOut(db, message(u.accountId, "deal_found")), "waits");
    assert.equal(await reachOut(db, message(u.accountId, "fare_below_typical")), "waits");
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "push");
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "push");
    assert.deepEqual(await decisions(u.accountId), [
      "deal_found:brief:routine", "fare_below_typical:brief:routine", "price_below_limit:push:high_value", "price_below_limit:push:high_value",
    ]);
  });

  test("the owner's budget: 0 holds every routine item; it is never above the hard cap", async () => {
    configureReachOut({ pushesPerDay: DEFAULT_UNASKED_PUSHES_PER_DAY, routinePushesPerDay: 0, quietHours: QUIET_HOURS_DEFAULT });
    const none = await user({ push: true });
    assert.equal(await reachOut(db, message(none.accountId, "price_below_limit")), "waits");
    assert.equal(await reachOut(db, message(none.accountId, "call_answered")), "push");
    assert.deepEqual(await decisions(none.accountId), ["price_below_limit:brief:over_budget", "call_answered:push:awaited"]);

    configureReachOut({ pushesPerDay: 1, routinePushesPerDay: 5, quietHours: QUIET_HOURS_DEFAULT });
    const capped = await user({ push: true });
    assert.equal(await reachOut(db, message(capped.accountId, "price_below_limit")), "push");
    assert.equal(await reachOut(db, message(capped.accountId, "price_below_limit")), "waits");
    // The hard cap holds for awaited items too, as it always did: past it the result waits in the app.
    assert.equal(await reachOut(db, message(capped.accountId, "task_done")), "waits");
    assert.deepEqual(await decisions(capped.accountId), [
      "price_below_limit:push:high_value", "price_below_limit:brief:over_budget", "task_done:waits:daily_cap",
    ]);
  });

  test("notifications switched off: never told now, logged as such, and no budget taken", async () => {
    const u = await user({ push: true, texts: true });
    assert.equal((await app.inject({ method: "PUT", url: "/v1/reach-out", headers: u.h, payload: { notifications: false } })).statusCode, 200);
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "waits");
    assert.equal(await reachOut(db, message(u.accountId, "call_answered")), "waits");
    assert.deepEqual(await queued(u.accountId), []);
    assert.deepEqual(await decisions(u.accountId), ["price_below_limit:silent:notifications_off", "call_answered:silent:notifications_off"]);
    assert.equal((await app.inject({ method: "PUT", url: "/v1/reach-out", headers: u.h, payload: { notifications: true } })).statusCode, 200);
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "push");
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "push", "both slots of the day were still free");
  });

  test("the gate also decides for texts; a slot is given back when no channel could carry the item", async () => {
    const texts = await user({ texts: true });
    assert.equal(await reachOut(db, message(texts.accountId, "deal_found")), "waits", "held for the brief, never texted");
    assert.equal(await reachOut(db, message(texts.accountId, "price_below_limit")), "text");
    assert.equal(await reachOut(db, message(texts.accountId, "price_below_limit", { now: new Date("2026-12-01T22:30:00Z") })), "waits");
    assert.deepEqual(await decisions(texts.accountId), [
      "deal_found:brief:routine", "price_below_limit:text:high_value", "price_below_limit:waits:quiet_hours",
    ]);
    // The quiet-hours one gave its slot back: one more can still go today.
    assert.equal(await reachOut(db, message(texts.accountId, "price_below_limit")), "text");
    assert.equal(await reachOut(db, message(texts.accountId, "price_below_limit")), "waits");
    assert.equal((await decisions(texts.accountId)).at(-1), "price_below_limit:brief:over_budget");

    const nowhere = await user();
    for (let i = 0; i < 3; i++) assert.equal(await reachOut(db, message(nowhere.accountId, "price_below_limit")), "waits");
    assert.deepEqual(await decisions(nowhere.accountId), Array(3).fill("price_below_limit:waits:no_channel"),
      "never 'over budget': the slots were given back");
  });

  test("a repeat of the same event takes no second slot and logs no second decision", async () => {
    const u = await user({ push: true });
    const m = message(u.accountId, "price_below_limit");
    for (let i = 0; i < 3; i++) assert.equal(await reachOut(db, m), "push");
    assert.deepEqual(await queued(u.accountId), ["push"]);
    assert.deepEqual(await decisions(u.accountId), ["price_below_limit:push:high_value"]);
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "push", "the second slot is still free");
  });

  test("the log holds codes only, goes with the account, and is pruned after 30 days", async () => {
    const u = await user({ push: true });
    await reachOut(db, message(u.accountId, "deal_found", { now: new Date("2026-10-01T11:00:00Z") }));
    await reachOut(db, message(u.accountId, "deal_found"));
    const { rows } = await db.query("SELECT * FROM proactive_decisions WHERE account_id = $1", [u.accountId]);
    assert.deepEqual(Object.keys(rows[0]).sort(), ["account_id", "created_at", "decision", "id", "reason", "rule", "score", "source", "urgency"]);
    assert.equal(JSON.stringify(rows).includes("Gotowe"), false, "no message text");
    assert.equal(await pruneProactiveDecisions(db, NOON) >= 1, true);
    assert.deepEqual(await decisions(u.accountId), ["deal_found:brief:routine"]);
    await db.query("DELETE FROM accounts WHERE id = $1", [u.accountId]);
    assert.deepEqual(await decisions(u.accountId), []);
  });

  test("the owner's aggregates: counts per active account and day, held back, per source and rule; no account", async () => {
    await db.query("DELETE FROM proactive_decisions");
    await db.query("UPDATE devices SET last_seen_at = '2026-01-01'");
    const a = await user({ push: true });
    const b = await user({ push: true });
    await db.query("UPDATE devices SET last_seen_at = $1 WHERE account_id = ANY($2::uuid[])", [NOON, [a.accountId, b.accountId]]);
    for (const r of ["call_answered", "price_below_limit", "deal_found", "story_on_topic"] as ReasonCode[]) await reachOut(db, message(a.accountId, r));
    await reachOut(db, message(b.accountId, "deal_found"));
    const d = await proactiveDigest(db, { days: 7, now: new Date(NOON.getTime() + 60_000) });
    assert.equal(d.activeAccounts, 2);
    assert.equal(d.pushes, 3);
    assert.equal(d.pushesPerActivePerDay, Math.round((3 / 2 / 7) * 100) / 100);
    assert.deepEqual(d.held, { brief: 2, silent: 0, waits: 0 });
    assert.deepEqual(d.bySource, { call_result: { push: 1 }, deal_watch: { brief: 2 }, radar: { push: 1 }, watch: { push: 1 } });
    assert.deepEqual(d.byRule, { awaited: 1, high_value: 2, routine: 2 });
    assert.deepEqual(d.byReason, { call_answered: { push: 1 }, deal_found: { brief: 2 }, price_below_limit: { push: 1 }, story_on_topic: { push: 1 } });
    const md = proactiveDigestMarkdown(d);
    assert.match(md, /Unasked notifications: 3 \(0\.21 per active account per day\)/);
    assert.match(md, /Held back: 2 for the brief/);
    for (const id of [a.accountId, b.accountId]) assert.equal(md.includes(id), false, "no account in the report");
  });

  test("the digest script: its options, and no database address means no run", async () => {
    const script = (await import(new URL("../../scripts/proactive-digest.mjs", import.meta.url).href)) as {
      parseArgs(argv: string[]): { days?: number; error?: string };
      run(argv: string[], io: { env: Record<string, string | undefined>; stdout: (s: string) => void; stderr: (s: string) => void }): Promise<number>;
    };
    assert.deepEqual(script.parseArgs([]), { days: 7 });
    assert.deepEqual(script.parseArgs(["--days", "30"]), { days: 30 });
    assert.ok(script.parseArgs(["--days", "31"]).error);
    assert.ok(script.parseArgs(["--ids", "1"]).error);
    const err: string[] = [];
    assert.equal(await script.run(["--days", "x"], { env: {}, stdout: () => {}, stderr: (s) => err.push(s) }), 64);
    assert.equal(await script.run([], { env: {}, stdout: () => {}, stderr: (s) => err.push(s) }), 2);
  });
});
