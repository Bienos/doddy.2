// Doddy reaching the user on his own (src/reachOut.ts; decision docs/decisions/2026-11-30-doddy-reaches-you.md), against
// real Postgres: the user's two switches, push first, a text only when no notification can reach them, quiet hours in
// their own zone (a notification is held until they end, a text waits), the caps on unasked notifications and texts, and
// push-only sources. Nothing here calls APNs or Twilio.
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { after, before, describe, test } from "node:test";
import type { FastifyInstance } from "fastify";
import type { Db } from "../src/db.js";
import { DEFAULT_UNASKED_PUSHES_PER_DAY } from "../src/config.js";
import { dispatchDue } from "../src/outbox.js";
import { reachOut, type ReachOutMessage, UNASKED_TEXTS_PER_DAY } from "../src/reachOut.js";
import { dbSkip, FakePush, freshDb, testApp, testCipher } from "./helpers.js";

describe("Doddy reaches the user", { skip: dbSkip }, () => {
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
  /** An account; with a push device and with Texts from Doddy on a verified number when asked. */
  async function user(opts: { push?: boolean; texts?: boolean } = {}) {
    const r = await app.inject({ method: "POST", url: "/v1/accounts", remoteAddress: `10.9.0.${++accounts}` });
    const { accountId, deviceToken } = r.json() as { accountId: string; deviceToken: string };
    const h = { authorization: `Bearer ${deviceToken}` };
    if (opts.texts) {
      const phone = `+48500${String(100000 + accounts).slice(-6)}`;
      assert.equal((await app.inject({ method: "POST", url: "/v1/phone/verification/check", headers: h, payload: { phone, code: "123456" } })).statusCode, 200);
      assert.equal((await app.inject({ method: "PUT", url: "/v1/phone/sms-consent", headers: h, payload: { consent: true, textVersion: "sms-v1" } })).statusCode, 204);
    }
    if (opts.push) {
      assert.equal((await app.inject({ method: "PUT", url: "/v1/device/push-token", headers: h,
        payload: { token: randomBytes(32).toString("hex"), environment: "sandbox" } })).statusCode, 204);
    }
    return { accountId, h };
  }
  const put = (h: object, payload: object) => app.inject({ method: "PUT", url: "/v1/reach-out", headers: h as Record<string, string>, payload });
  const get = async (h: object) => (await app.inject({ method: "GET", url: "/v1/reach-out", headers: h as Record<string, string> })).json();
  let events = 0;
  const message = (accountId: string, over: Partial<ReachOutMessage> = {}): ReachOutMessage => {
    const n = ++events;
    return {
      accountId, reason: "task_done", pushKey: `test-result:${n}`, textKey: `test-result-text:${n}`,
      pushBody: "Gotowe. Wynik czeka w Wiadomościach.", textBody: "Doddy: gotowe. Wynik czeka w Wiadomościach w aplikacji.",
      now: new Date("2026-12-01T11:00:00Z"), cipher: testCipher, pushConfigured: true, ...over,
    };
  };
  const queued = async (accountId: string) => (await db.query<{ channel: string }>(
    "SELECT channel FROM outbound_messages WHERE account_id = $1 ORDER BY created_at, channel", [accountId])).rows.map((r) => r.channel);

  test("both switches start on, can be turned off and back, and the route refuses fields it doesn't know", async () => {
    const u = await user();
    assert.deepEqual(await get(u.h), { notifications: true, texts: true, textsPossible: false, unaskedTextsPerDay: UNASKED_TEXTS_PER_DAY });
    assert.equal((await put(u.h, { notifications: false })).statusCode, 200);
    assert.deepEqual(await get(u.h), { notifications: false, texts: true, textsPossible: false, unaskedTextsPerDay: UNASKED_TEXTS_PER_DAY });
    assert.equal((await put(u.h, { texts: false, notifications: true })).statusCode, 200);
    assert.equal((await get(u.h)).texts, false);
    assert.equal((await put(u.h, { calls: true })).statusCode, 400);
    assert.equal((await app.inject({ method: "GET", url: "/v1/reach-out" })).statusCode, 401);
  });

  test("a notification when an iPhone of the user's can get one", async () => {
    const u = await user({ push: true, texts: true });
    assert.equal(await reachOut(db, message(u.accountId)), "push");
    assert.deepEqual(await queued(u.accountId), ["push"]);
  });

  const sendAt = async (accountId: string) => (await db.query<{ send_at: Date }>(
    "SELECT send_at FROM outbound_messages WHERE account_id = $1 AND channel = 'push' ORDER BY created_at", [accountId])).rows.map((r) => r.send_at.toISOString());

  test("outside quiet hours and under the day's cap a notification goes at once", async () => {
    const u = await user({ push: true });
    assert.equal(await reachOut(db, message(u.accountId)), "push"); // 12:00 in Warsaw
    assert.deepEqual(await sendAt(u.accountId), ["2026-12-01T11:00:00.000Z"]);
  });

  test("in quiet hours where the user is, a notification is held until they end, never turned into a text", async () => {
    const u = await user({ push: true, texts: true });
    const logs: string[] = [];
    assert.equal(await reachOut(db, message(u.accountId, { now: new Date("2026-12-01T22:30:00Z"), log: (m) => logs.push(m) })), "push"); // 23:30 in Warsaw
    assert.deepEqual(await sendAt(u.accountId), ["2026-12-02T07:00:00.000Z"], "08:00 in Warsaw");
    assert.deepEqual(await queued(u.accountId), ["push"]);
    assert.deepEqual(logs, ["reach out: notification held until quiet hours end"]);
    // The user's own zone counts: 03:00 UTC is 22:00 in New York, so it waits for 08:00 there; 22:30 UTC is 17:30, so at once.
    const ny = await user({ push: true });
    await db.query("INSERT INTO call_settings (account_id, time_zone) VALUES ($1, 'America/New_York')", [ny.accountId]);
    assert.equal(await reachOut(db, message(ny.accountId, { now: new Date("2026-12-02T03:00:00Z") })), "push");
    assert.equal(await reachOut(db, message(ny.accountId, { now: new Date("2026-12-01T22:30:00Z") })), "push");
    assert.deepEqual((await sendAt(ny.accountId)).sort(), ["2026-12-01T22:30:00.000Z", "2026-12-02T13:00:00.000Z"]);
  });

  test("a held notification is not sent if the user switched notifications off before quiet hours ended", async () => {
    const off = await user({ push: true });
    const on = await user({ push: true });
    // 23:30 in Warsaw: both held until 08:00 on 2 Dec, which is already past on the real clock, so both are due.
    for (const u of [off, on]) assert.equal(await reachOut(db, message(u.accountId, { now: new Date("2026-12-01T22:30:00Z") })), "push");
    await put(off.h, { notifications: false });
    const push = new FakePush();
    await dispatchDue(db, { push, cipher: testCipher }, 1000);
    const state = async (accountId: string) => (await db.query<{ state: string; error_code: string | null; body: string | null; body_ciphertext: Buffer | null }>(
      "SELECT state, error_code, body, body_ciphertext FROM outbound_messages WHERE account_id = $1", [accountId])).rows;
    assert.deepEqual(await state(off.accountId), [{ state: "cancelled", error_code: "notifications_off", body: null, body_ciphertext: null }]);
    assert.deepEqual((await state(on.accountId)).map((r) => r.state), ["sent"]);
  });

  test(`at most ${DEFAULT_UNASKED_PUSHES_PER_DAY} unasked notifications a day; the rest waits in the app and no text stands in`, async () => {
    const u = await user({ push: true, texts: true });
    const logs: string[] = [];
    const results = [];
    for (let i = 0; i < DEFAULT_UNASKED_PUSHES_PER_DAY + 2; i++) results.push(await reachOut(db, message(u.accountId, { log: (m) => logs.push(m) })));
    assert.deepEqual(results, [...Array(DEFAULT_UNASKED_PUSHES_PER_DAY).fill("push"), "waits", "waits"]);
    assert.deepEqual(await queued(u.accountId), Array(DEFAULT_UNASKED_PUSHES_PER_DAY).fill("push"));
    assert.equal(logs.filter((l) => l === "reach out: unasked notifications over the daily cap").length, 2);
  });

  test("a repeat of a notification already queued takes no second slot of the day's cap", async () => {
    const u = await user({ push: true });
    const m = message(u.accountId);
    for (let i = 0; i < DEFAULT_UNASKED_PUSHES_PER_DAY + 2; i++) assert.equal(await reachOut(db, m), "push");
    assert.deepEqual(await queued(u.accountId), ["push"]);
    assert.equal(await reachOut(db, message(u.accountId)), "push", "another event still has a slot");
  });

  test("notifications switched off: nothing is sent, and no text takes the notification's place", async () => {
    const u = await user({ push: true, texts: true });
    await put(u.h, { notifications: false });
    assert.equal(await reachOut(db, message(u.accountId)), "waits");
    assert.deepEqual(await queued(u.accountId), []);
  });

  test("no notification can reach the user: a text to their own number, with consent, outside quiet hours only", async () => {
    const u = await user({ texts: true });
    assert.equal(await reachOut(db, message(u.accountId)), "text"); // 12:00 in Warsaw
    assert.equal(await reachOut(db, message(u.accountId, { now: new Date("2026-12-01T22:30:00Z") })), "waits"); // 23:30 in Warsaw
    assert.deepEqual(await queued(u.accountId), ["sms"]);
    // The user's own zone from their iPhone counts: 22:30 UTC is 17:30 in New York.
    await db.query("INSERT INTO call_settings (account_id, time_zone) VALUES ($1, 'America/New_York')", [u.accountId]);
    assert.equal(await reachOut(db, message(u.accountId, { now: new Date("2026-12-01T22:30:00Z") })), "text");
  });

  test("no text without the texts switch, without Texts from Doddy, for a push-only source, or with push off on the server", async () => {
    const off = await user({ texts: true });
    await put(off.h, { texts: false });
    assert.equal(await reachOut(db, message(off.accountId)), "waits");
    const noConsent = await user();
    assert.equal(await reachOut(db, message(noConsent.accountId)), "waits");
    const pushOnly = await user({ texts: true });
    assert.equal(await reachOut(db, message(pushOnly.accountId, { reason: "story_on_topic", deadline: true, pushOnly: true })), "waits");
    // A server without push set up can't notify anyone, so a text stands in.
    const noApns = await user({ push: true, texts: true });
    assert.equal(await reachOut(db, message(noApns.accountId, { pushConfigured: false })), "text");
    for (const u of [off, noConsent, pushOnly]) assert.deepEqual(await queued(u.accountId), []);
  });

  test(`at most ${UNASKED_TEXTS_PER_DAY} unasked texts a day; the rest waits in the app`, async () => {
    const u = await user({ texts: true });
    const results = [];
    for (let i = 0; i < UNASKED_TEXTS_PER_DAY + 2; i++) results.push(await reachOut(db, message(u.accountId)));
    assert.deepEqual(results, [...Array(UNASKED_TEXTS_PER_DAY).fill("text"), "waits", "waits"]);
    assert.equal((await queued(u.accountId)).length, UNASKED_TEXTS_PER_DAY);
  });

  test("the same event never sends twice", async () => {
    const u = await user({ push: true });
    const m = message(u.accountId);
    await reachOut(db, m);
    await reachOut(db, m);
    assert.deepEqual(await queued(u.accountId), ["push"]);
  });
});
