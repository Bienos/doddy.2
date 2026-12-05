// The daily brief (src/dailyBrief.ts; phase 3, "earn proactivity"; DOD-10, DOD-11): one notification a day at the
// user's time for what the gate held, never in quiet hours, nothing when nothing is held, counts and fixed sentences
// only, the route for the switch and time, and the app's "Waiting for you" list. Against real Postgres; no APNs.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { after, before, describe, test } from "node:test";
import type { FastifyInstance } from "fastify";
import type { Db } from "../src/db.js";
import { BRIEF_MAX_LATE_MS, briefBody, briefSlot, DEFAULT_BRIEF_MINUTE, runDueBriefs } from "../src/dailyBrief.js";
import { pushData } from "../src/outbox.js";
import { reachOut, type ReachOutMessage } from "../src/reachOut.js";
import type { ReasonCode } from "../src/proactiveGate.js";
import { dbSkip, FakePush, freshDb, testApp, testCipher } from "./helpers.js";

const WAW = "Europe/Warsaw";

describe("the brief's rules (pure)", () => {
  test("08:30 in the user's zone by default; due once, from its time until two hours late", () => {
    assert.equal(DEFAULT_BRIEF_MINUTE, 510);
    const at = new Date("2026-12-02T07:30:00Z"); // 08:30 in Warsaw
    assert.equal(briefSlot(new Date("2026-12-02T07:29:00Z"), WAW, 510, null).due, false);
    const s = briefSlot(new Date("2026-12-02T07:31:00Z"), WAW, 510, null);
    assert.deepEqual([s.at.toISOString(), s.day, s.due], [at.toISOString(), "2026-12-02", true]);
    assert.equal(briefSlot(new Date("2026-12-02T07:31:00Z"), WAW, 510, at).due, false, "sent already");
    const late = briefSlot(new Date(at.getTime() + BRIEF_MAX_LATE_MS + 60_000), WAW, 510, null);
    assert.deepEqual([late.due, late.late], [false, true]);
    // In New York the same 08:30 is 13:30 UTC.
    assert.equal(briefSlot(new Date("2026-12-02T13:31:00Z"), "America/New_York", 510, null).at.toISOString(), "2026-12-02T13:30:00.000Z");
  });

  test("a time inside quiet hours is moved to their end", () => {
    // 06:00 is quiet (21:00 to 08:00): the slot is 08:00.
    assert.equal(briefSlot(new Date("2026-12-02T07:05:00Z"), WAW, 360, null).at.toISOString(), "2026-12-02T07:00:00.000Z");
  });

  test("the notification counts kinds with fixed sentences, never an item", () => {
    assert.equal(briefBody({ deal_watch: 2, radar: 1 }, "pl"), "Podsumowanie dnia od Doddy'ego. W aplikacji czekają: promocje 2, radar 1.");
    assert.equal(briefBody({ fare_watch: 1, watch: 3, errand: 1 }, "en"), "Your daily brief from Doddy. Waiting in the app: flights 1, prices 3, other 1.");
    assert.deepEqual(pushData("brief:2026-12-02"), { kind: "brief" });
  });
});

describe("the daily brief against real Postgres", { skip: dbSkip }, () => {
  let db: Db;
  let app: FastifyInstance;
  let push: FakePush;

  before(async () => {
    db = await freshDb();
    ({ app, push } = await testApp(db));
  });
  after(async () => {
    await app?.close();
    await db?.end();
  });

  let accounts = 0;
  async function user(withPush = true) {
    const r = await app.inject({ method: "POST", url: "/v1/accounts", remoteAddress: `10.7.0.${++accounts}` });
    const { accountId, deviceToken } = r.json() as { accountId: string; deviceToken: string };
    const h = { authorization: `Bearer ${deviceToken}` };
    if (withPush) {
      assert.equal((await app.inject({ method: "PUT", url: "/v1/device/push-token", headers: h,
        payload: { token: randomBytes(32).toString("hex"), environment: "sandbox" } })).statusCode, 204);
    }
    return { accountId, h };
  }
  let events = 0;
  /** Holds an item for the brief through the real gate. */
  async function hold(accountId: string, reason: ReasonCode, now: Date) {
    const n = ++events;
    const m: ReachOutMessage = {
      accountId, reason, pushKey: `brief-test:${n}`, textKey: `brief-test-text:${n}`, pushBody: "x", textBody: "x",
      now, cipher: testCipher, pushConfigured: true,
    };
    assert.equal(await reachOut(db, m), "waits");
  }
  const EVENING = new Date("2026-12-01T17:00:00Z"); // 18:00 in Warsaw, the day before
  const BRIEF = new Date("2026-12-02T07:31:00Z"); // 08:31 in Warsaw
  const ctx = (now: Date) => ({ db, push, cipher: testCipher, now: () => now });
  const briefs = async (accountId: string) => (await db.query<{ idempotency_key: string; body_ciphertext: Buffer; id: string }>(
    "SELECT id, idempotency_key, body_ciphertext FROM outbound_messages WHERE account_id = $1 AND idempotency_key LIKE 'brief:%'", [accountId])).rows
    .map((r) => [r.idempotency_key, testCipher.decrypt(r.body_ciphertext, `${accountId}:outbound:${r.id}`)]);

  test("what the gate held goes as one notification at the user's time, once; nothing more until the next day", async () => {
    const u = await user();
    await hold(u.accountId, "deal_found", EVENING);
    await hold(u.accountId, "deal_found", EVENING);
    await hold(u.accountId, "fare_below_typical", EVENING);
    assert.equal((await runDueBriefs(ctx(new Date("2026-12-02T07:00:00Z")))).sent, undefined, "not before 08:30");
    assert.equal((await runDueBriefs(ctx(BRIEF))).sent, 1);
    assert.deepEqual(await briefs(u.accountId), [["brief:2026-12-02", "Podsumowanie dnia od Doddy'ego. W aplikacji czekają: promocje 2, loty 1."]]);
    assert.equal((await runDueBriefs(ctx(new Date(BRIEF.getTime() + 60_000)))).sent, undefined, "once a day");
    // Held after the brief: in tomorrow's, not today's.
    await hold(u.accountId, "deal_found", new Date("2026-12-02T09:00:00Z"));
    assert.equal((await runDueBriefs(ctx(new Date("2026-12-02T10:00:00Z")))).sent, undefined);
    assert.equal((await runDueBriefs(ctx(new Date("2026-12-03T07:31:00Z")))).sent, 1);
    assert.equal((await briefs(u.accountId)).at(-1)![1], "Podsumowanie dnia od Doddy'ego. W aplikacji czekają: promocje 1.");
  });

  test("nothing held, nothing sent; switched off, notifications off or no device, nothing sent", async () => {
    const none = await user();
    await runDueBriefs(ctx(BRIEF));
    assert.deepEqual(await briefs(none.accountId), []);

    const off = await user();
    assert.equal((await app.inject({ method: "PUT", url: "/v1/brief", headers: off.h, payload: { enabled: false } })).statusCode, 200);
    await hold(off.accountId, "deal_found", EVENING);
    const quiet = await user();
    assert.equal((await app.inject({ method: "PUT", url: "/v1/reach-out", headers: quiet.h, payload: { notifications: false } })).statusCode, 200);
    const noDevice = await user(false);
    await hold(noDevice.accountId, "deal_found", EVENING);
    await runDueBriefs(ctx(BRIEF));
    for (const u of [off, quiet, noDevice]) assert.deepEqual(await briefs(u.accountId), []);
  });

  test("a brief more than two hours late is not sent; its items roll into the next day's", async () => {
    const u = await user();
    await hold(u.accountId, "deal_found", EVENING);
    assert.equal((await runDueBriefs(ctx(new Date("2026-12-02T10:00:00Z")))).too_late, 1);
    assert.deepEqual(await briefs(u.accountId), []);
    await runDueBriefs(ctx(new Date("2026-12-03T07:31:00Z")));
    assert.deepEqual((await briefs(u.accountId)).map(([k]) => k), ["brief:2026-12-03"]);
  });

  test("the route: on at 08:30 by default, a new time and language, refused inside quiet hours, strict body", async () => {
    const u = await user();
    const get = async () => (await app.inject({ method: "GET", url: "/v1/brief", headers: u.h })).json();
    assert.deepEqual(await get(), { enabled: true, time: "08:30", language: "pl", waiting: [], lessLikeThis: [] });
    const put = (payload: object) => app.inject({ method: "PUT", url: "/v1/brief", headers: u.h, payload });
    assert.equal((await put({ time: "19:15", language: "en" })).statusCode, 200);
    assert.deepEqual(await get(), { enabled: true, time: "19:15", language: "en", waiting: [], lessLikeThis: [] });
    const quiet = await put({ time: "22:00" });
    assert.deepEqual([quiet.statusCode, quiet.json()], [400, { error: "brief_in_quiet_hours" }]);
    assert.equal((await put({ time: "25:00" })).statusCode, 400);
    assert.equal((await put({ when: "08:00" })).statusCode, 400);
    assert.equal((await app.inject({ method: "GET", url: "/v1/brief" })).statusCode, 401);
    // The new time is the one the pass uses: 19:15 in Warsaw is 18:15 UTC.
    await hold(u.accountId, "deal_found", EVENING);
    assert.equal((await runDueBriefs(ctx(new Date("2026-12-02T07:31:00Z")))).sent, undefined);
    await runDueBriefs(ctx(new Date("2026-12-02T18:16:00Z")));
    assert.deepEqual(await briefs(u.accountId), [["brief:2026-12-02", "Your daily brief from Doddy. Waiting in the app: deals 1."]]);
  });

  test("the waiting list: what the gate held in the last two days, per kind and reason, codes only, the account's own", async () => {
    const u = await user();
    const other = await user();
    const now = new Date();
    await hold(u.accountId, "deal_found", new Date(now.getTime() - 3600_000));
    await hold(u.accountId, "deal_found", new Date(now.getTime() - 1800_000));
    await hold(u.accountId, "fare_below_typical", new Date(now.getTime() - 600_000));
    await hold(u.accountId, "deal_found", new Date(now.getTime() - 3 * 86_400_000)); // too old for the list
    await hold(other.accountId, "deal_found", now);
    const r = (await app.inject({ method: "GET", url: "/v1/brief", headers: u.h })).json() as { waiting: { source: string; reason: string; count: number }[] };
    assert.deepEqual(r.waiting.map((w) => [w.source, w.reason, w.count]), [["fare_watch", "fare_below_typical", 1], ["deal_watch", "deal_found", 2]]);
  });
});
