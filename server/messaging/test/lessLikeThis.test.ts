// "Less like this" and "Show these again" (src/proactiveGate.ts, src/routes/dailyBrief.ts, migration 050; DOD-10,
// DOD-11): feedback only ever lowers a kind's score for that person, so the gate holds or silences it; a result the
// person waits for can't be lowered; "Show these again" brings every kind back to its default, never above it; and the
// owner's digest counts "less like this" and the notifications switch turned off, codes only. No APNs, no Twilio.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { after, before, describe, test } from "node:test";
import type { FastifyInstance } from "fastify";
import type { Db } from "../src/db.js";
import {
  adjustable, candidate, decide, LESS_LIKE_THIS_PENALTY, proactiveDigest, proactiveDigestMarkdown, pruneProactiveDecisions,
  REASONS, SILENT_BELOW, type Candidate, type ReasonCode,
} from "../src/proactiveGate.js";
import { reachOut, type ReachOutMessage } from "../src/reachOut.js";
import { dispatchDue, enqueue } from "../src/outbox.js";
import { dbSkip, FakePush, freshDb, testApp, testCipher } from "./helpers.js";

const A = "00000000-0000-4000-8000-000000000001";
const lowered = (reason: ReasonCode, opts: { deadline?: boolean } = {}): Candidate => {
  const c = candidate(A, reason, opts);
  return { ...c, score: Math.max(0, c.score - LESS_LIKE_THIS_PENALTY), lessLikeThis: true };
};

describe("less like this: the rules (pure)", () => {
  test("a lowered kind never interrupts: held for the brief, or never told when its score falls under the floor", () => {
    assert.deepEqual(decide(lowered("price_below_limit"), true), { decision: "brief", rule: "less_like_this" });
    assert.deepEqual(decide(lowered("story_on_topic"), true), { decision: "brief", rule: "less_like_this" });
    assert.deepEqual(decide(lowered("deal_found"), true), { decision: "silent", rule: "less_like_this" });
    assert.deepEqual(decide(lowered("fare_below_typical"), true), { decision: "silent", rule: "less_like_this" });
    // Not even with a deadline.
    assert.deepEqual(decide(lowered("fare_below_limit", { deadline: true }), true), { decision: "brief", rule: "less_like_this" });
    assert.ok(lowered("deal_found").score < SILENT_BELOW);
  });

  test("only kinds Doddy tells on his own can be lowered; results the person waits for can't", () => {
    const routine = Object.entries(REASONS).filter(([, r]) => r.urgency === "routine").map(([k]) => k).sort();
    assert.deepEqual(Object.keys(REASONS).filter(adjustable).sort(), routine);
    for (const r of ["task_done", "call_answered", "item_ready", "file_ready", "radar_summary", "nope", "constructor", "toString"]) {
      assert.equal(adjustable(r), false, r);
    }
    // Feedback lowers only: the penalty is positive.
    assert.ok(LESS_LIKE_THIS_PENALTY > 0);
  });
});

describe("less like this, against real Postgres", { skip: dbSkip }, () => {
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

  let accounts = 0;
  async function user() {
    const r = await app.inject({ method: "POST", url: "/v1/accounts", remoteAddress: `10.9.0.${++accounts}` });
    const { accountId, deviceToken } = r.json() as { accountId: string; deviceToken: string };
    const h = { authorization: `Bearer ${deviceToken}` };
    assert.equal((await app.inject({ method: "PUT", url: "/v1/device/push-token", headers: h,
      payload: { token: randomBytes(32).toString("hex"), environment: "sandbox" } })).statusCode, 204);
    return { accountId, h };
  }
  const NOON = new Date("2026-12-01T11:00:00Z"); // 12:00 in Warsaw
  let events = 0;
  const message = (accountId: string, reason: ReasonCode, over: Partial<ReachOutMessage> = {}): ReachOutMessage => {
    const n = ++events;
    return {
      accountId, reason, pushKey: `less-test:${n}`, textKey: `less-test-text:${n}`, pushBody: "x", textBody: "x",
      now: NOON, cipher: testCipher, pushConfigured: true, ...over,
    };
  };
  const decisions = async (accountId: string) => (await db.query<{ reason: string; decision: string; rule: string; score: number }>(
    "SELECT reason, decision, rule, score FROM proactive_decisions WHERE account_id = $1 ORDER BY id", [accountId])).rows
    .map((r) => `${r.reason}:${r.decision}:${r.rule}:${r.score}`);
  const less = (h: Record<string, string>, reason: string, on: boolean) =>
    app.inject({ method: "PUT", url: "/v1/brief/less-like-this", headers: h, payload: { reason, on } });

  test("the route: a kind lowered and back, results refused, strict body, the account's own, needs a device", async () => {
    const u = await user();
    const other = await user();
    let r = await less(u.h, "deal_found", true);
    assert.equal(r.statusCode, 200);
    assert.deepEqual(r.json().lessLikeThis, ["deal_found"]);
    assert.deepEqual((await less(u.h, "deal_found", true)).json().lessLikeThis, ["deal_found"], "twice is once");
    assert.deepEqual((await less(u.h, "story_on_topic", true)).json().lessLikeThis, ["deal_found", "story_on_topic"]);
    assert.deepEqual((await app.inject({ method: "GET", url: "/v1/brief", headers: other.h })).json().lessLikeThis, []);
    r = await less(u.h, "deal_found", false);
    assert.deepEqual(r.json().lessLikeThis, ["story_on_topic"]);

    for (const reason of ["task_done", "call_answered", "radar_summary", "no_such_kind"]) {
      const bad = await less(u.h, reason, true);
      assert.equal(bad.statusCode, 400, reason);
      assert.equal(bad.json().error, "not_adjustable");
    }
    assert.equal((await app.inject({ method: "PUT", url: "/v1/brief/less-like-this", headers: u.h,
      payload: { reason: "deal_found", on: true, boost: true } })).statusCode, 400, "strict: nothing can raise a kind");
    assert.equal((await app.inject({ method: "PUT", url: "/v1/brief/less-like-this", headers: u.h,
      payload: { reason: "Deal Found!", on: true } })).statusCode, 400);
    assert.equal((await app.inject({ method: "PUT", url: "/v1/brief/less-like-this", payload: { reason: "deal_found", on: true } })).statusCode, 401);
    assert.equal((await app.inject({ method: "DELETE", url: "/v1/brief/less-like-this" })).statusCode, 401);

    r = await app.inject({ method: "DELETE", url: "/v1/brief/less-like-this", headers: u.h });
    assert.equal(r.statusCode, 200);
    assert.deepEqual(r.json().lessLikeThis, []);
  });

  test("the gate: a lowered kind is held or silenced, results still go, and Show these again restores the default, no more", async () => {
    const u = await user();
    await less(u.h, "price_below_limit", true);
    await less(u.h, "fare_below_limit", true);
    await less(u.h, "deal_found", true);
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit")), "waits");
    assert.equal(await reachOut(db, message(u.accountId, "fare_below_limit", { deadline: true })), "waits");
    assert.equal(await reachOut(db, message(u.accountId, "deal_found", { deadline: true })), "waits");
    assert.equal(await reachOut(db, message(u.accountId, "task_done")), "push", "a result the person waits for is never lowered");
    assert.deepEqual(await decisions(u.accountId), [
      "price_below_limit:brief:less_like_this:30", "fare_below_limit:brief:less_like_this:30",
      "deal_found:silent:less_like_this:0", "task_done:push:awaited:80",
    ]);

    assert.equal((await app.inject({ method: "DELETE", url: "/v1/brief/less-like-this", headers: u.h })).statusCode, 200);
    const after = [];
    for (let i = 0; i < 3; i++) after.push(await reachOut(db, message(u.accountId, "price_below_limit")));
    assert.deepEqual(after, ["push", "push", "waits"], "back to the default budget of 2, never above it");
    assert.deepEqual((await decisions(u.accountId)).slice(4), [
      "price_below_limit:push:high_value:70", "price_below_limit:push:high_value:70", "price_below_limit:brief:over_budget:70",
    ]);
  });

  test("the push carries the gate's reason code and whether Less like this applies, never the item's words", async () => {
    const u = await user();
    const id = "6f1c2a9e-0000-4000-8000-0000000000aa";
    assert.equal(await reachOut(db, message(u.accountId, "price_below_limit",
      { pushKey: `watch-triggered:${id}`, pushBody: "Cena spadła poniżej Twojego limitu." })), "push");
    assert.equal(await reachOut(db, message(u.accountId, "task_done", { pushKey: `errand-result:${id}`, pushBody: "Gotowe." })), "push");
    const stored = await db.query<{ idempotency_key: string; push_reason: string | null }>(
      "SELECT idempotency_key, push_reason FROM outbound_messages WHERE account_id = $1 ORDER BY idempotency_key", [u.accountId]);
    assert.deepEqual(stored.rows, [
      { idempotency_key: `errand-result:${id}`, push_reason: "task_done" },
      { idempotency_key: `watch-triggered:${id}`, push_reason: "price_below_limit" },
    ]);
    await db.query("UPDATE outbound_messages SET send_at = now() WHERE account_id = $1", [u.accountId]);
    const push = new FakePush();
    await dispatchDue(db, { push, cipher: testCipher });
    // Other tests' pushes in this database are due too: only this account's two are read.
    const sent = push.sent.filter((p) => p.body !== "x").map((p) => ({ body: p.body, data: p.data }))
      .sort((a, b) => a.body.localeCompare(b.body));
    assert.deepEqual(sent, [
      { body: "Cena spadła poniżej Twojego limitu.", data: { kind: "price-watch", reason: "price_below_limit", adjustable: true } },
      { body: "Gotowe.", data: { kind: "errand-result", reason: "task_done", adjustable: false } },
    ]);
    // A text never carries a code, and a push queued without one (the daily brief) carries only its kind.
    await enqueue(db, u.accountId, ["push"], "x", new Date(), "brief:2026-12-01", { cipher: testCipher });
    assert.equal((await db.query("SELECT push_reason FROM outbound_messages WHERE idempotency_key = 'brief:2026-12-01'")).rows[0]!.push_reason, null);
  });

  test("the owner's digest counts less like this per kind, show again and the notifications switch, codes only", async () => {
    const u = await user();
    const v = await user();
    await less(u.h, "deal_found", true);
    await less(v.h, "deal_found", true);
    await less(v.h, "story_on_topic", true);
    await app.inject({ method: "DELETE", url: "/v1/brief/less-like-this", headers: v.h });
    const sw = (h: Record<string, string>, on: boolean) => app.inject({ method: "PUT", url: "/v1/reach-out", headers: h, payload: { notifications: on } });
    assert.equal((await sw(u.h, false)).statusCode, 200);
    await sw(u.h, false); // no change, no count
    await sw(u.h, true);
    await sw(v.h, false);
    await app.inject({ method: "PUT", url: "/v1/reach-out", headers: v.h, payload: { texts: false } }); // not the notifications switch

    const rows = (await db.query<{ account_id: string; signal: string; reason: string | null }>(
      "SELECT account_id, signal, reason FROM proactive_signals WHERE account_id = ANY($1) ORDER BY id", [[u.accountId, v.accountId]])).rows;
    assert.deepEqual(rows.map((r) => `${r.signal}:${r.reason ?? "-"}`), [
      "less_like_this:deal_found", "less_like_this:deal_found", "less_like_this:story_on_topic",
      "show_again:deal_found", "show_again:story_on_topic", "notifications_off:-", "notifications_on:-", "notifications_off:-",
    ]);
    assert.deepEqual(Object.keys((await db.query("SELECT * FROM proactive_signals LIMIT 1")).rows[0]).sort(),
      ["account_id", "created_at", "id", "reason", "signal"], "codes and the time only");

    const d = await proactiveDigest(db, { days: 1 });
    assert.ok(d.signals.lessLikeThis >= 3);
    assert.ok(d.signals.showAgain >= 2);
    assert.ok(d.signals.notificationsOff >= 2);
    assert.ok(d.signals.notificationsOn >= 1);
    assert.ok((d.lessLikeThisByReason.deal_found ?? 0) >= 2);
    const md = proactiveDigestMarkdown(d);
    assert.match(md, /"Less like this": \d+/);
    assert.match(md, /switched off: \d+/);
    assert.ok(!md.includes(u.accountId) && !md.includes(v.accountId));

    // Signals go after 30 days with the decisions.
    await db.query("UPDATE proactive_signals SET created_at = now() - interval '31 days' WHERE account_id = $1", [v.accountId]);
    await pruneProactiveDecisions(db);
    assert.equal((await db.query("SELECT 1 FROM proactive_signals WHERE account_id = $1", [v.accountId])).rowCount, 0);
    // The feedback goes with the account.
    await db.query("DELETE FROM accounts WHERE id = $1", [u.accountId]);
    assert.equal((await db.query("SELECT 1 FROM proactive_feedback WHERE account_id = $1", [u.accountId])).rowCount, 0);
  });
});
