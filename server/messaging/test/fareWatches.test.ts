// Fare watches (owner, 1 Dec 2026: "znajdź mi tanie loty z Warszawy na weekend w lutym"; "daj znać, jak lot
// Warszawa–Lizbona w marcu spadnie poniżej 300 zł"). The deal rule, the Kiwi.com client's arguments and parsing, the
// message, and (with TEST_DATABASE_URL) the routes, the checks, the limits and the telling. Kiwi.com is a fake: no test
// reaches the network.
import assert from "node:assert/strict";
import { after, before, beforeEach, describe, test } from "node:test";
import { DEFAULT_FARE_WATCH_SETTINGS, type FareWatchSettings } from "../src/config.js";
import type { Db } from "../src/db.js";
import {
  checkFareWatches, dealMessage, fareWatchContext, routeAad, tellFareWatches, tidyFareWatches, type FareWatchContext,
} from "../src/fares/fareWatches.js";
import {
  fareArguments, fareOptions, FareSearchError, KiwiFareSearch, parseMcpToolAnswer, type FareOption, type FareQuery, type FareSearch,
} from "../src/fares/kiwi.js";
import { judgeFare, median, MIN_OBSERVATIONS } from "../src/fares/rule.js";
import { dispatchDue, pushData } from "../src/outbox.js";
import { ENCRYPTED_COLUMNS } from "../src/reencrypt.js";
import { dbSkip, freshDb, testApp, testCipher } from "./helpers.js";

const HOUR = 3_600_000;
const DAY = 24 * HOUR;
// 10:00 in Warsaw: outside quiet hours (21:00–08:00).
const MORNING = new Date("2026-12-01T09:00:00.000Z");

// ---------- the deal rule ----------

describe("the deal rule", () => {
  test("with a limit: at or below it is a deal, above it never is, whatever the history", () => {
    assert.deepEqual(judgeFare({ priceMinor: 30_000, limitMinor: 30_000, earlierMinor: [], recentDealsMinor: [] }),
      { deal: true, reason: "limit", limitMinor: 30_000 });
    assert.deepEqual(judgeFare({ priceMinor: 30_100, limitMinor: 30_000, earlierMinor: Array(20).fill(90_000), recentDealsMinor: [] }),
      { deal: false, why: "over_limit" });
  });

  test("without a limit: needs MIN_OBSERVATIONS earlier prices, then at least 25% under their median", () => {
    const five = Array(MIN_OBSERVATIONS - 1).fill(50_000);
    assert.deepEqual(judgeFare({ priceMinor: 10_000, earlierMinor: five, recentDealsMinor: [] }), { deal: false, why: "too_few_observations" });
    const six = Array(MIN_OBSERVATIONS).fill(50_000);
    assert.deepEqual(judgeFare({ priceMinor: 37_500, earlierMinor: six, recentDealsMinor: [] }),
      { deal: true, reason: "below_typical", typicalMinor: 50_000 }, "exactly 25% under counts");
    assert.deepEqual(judgeFare({ priceMinor: 37_600, earlierMinor: six, recentDealsMinor: [] }), { deal: false, why: "not_below_typical" });
    // One very high outlier does not make "typical" high: the median, not the mean.
    assert.deepEqual(judgeFare({ priceMinor: 37_000, earlierMinor: [...Array(5).fill(50_000), 900_000], recentDealsMinor: [] }),
      { deal: true, reason: "below_typical", typicalMinor: 50_000 });
  });

  test("no repeats: within the window a later deal must be at least 10% cheaper than the best one already found", () => {
    const six = Array(MIN_OBSERVATIONS).fill(50_000);
    assert.deepEqual(judgeFare({ priceMinor: 35_000, earlierMinor: six, recentDealsMinor: [36_000] }), { deal: false, why: "repeat" });
    assert.equal(judgeFare({ priceMinor: 32_400, earlierMinor: six, recentDealsMinor: [36_000] }).deal, true);
    assert.deepEqual(judgeFare({ priceMinor: 29_000, limitMinor: 30_000, earlierMinor: [], recentDealsMinor: [29_500] }), { deal: false, why: "repeat" });
  });

  test("median: the middle value, the mean of the two middle ones for an even count, nothing for none", () => {
    assert.equal(median([3, 1, 2]), 2);
    assert.equal(median([4, 1, 3, 2]), 3);
    assert.equal(median([]), undefined);
  });
});

// ---------- Kiwi.com ----------

const query: FareQuery = { from: "Warszawa", to: "Lizbona", departFrom: "2027-03-01", departTo: "2027-03-31", nightsMin: 2, nightsMax: 4, adults: 1, directOnly: true };

function itinerary(price: number, opts: { url?: string; carrier?: string; day?: string } = {}) {
  const day = opts.day ?? "2027-03-12";
  return {
    price,
    outbound: { from: "WAW", to: "LIS", departureTime: `${day}T06:10:00`, arrivalTime: `${day}T09:45:00`, stops: 0,
      segments: [{ carrierName: opts.carrier ?? "Wizz Air" }] },
    inbound: { from: "LIS", to: "WAW", departureTime: "2027-03-15T10:30:00", arrivalTime: "2027-03-15T16:00:00", stops: 0, segments: [{ carrierName: "Wizz Air" }] },
    bookingUrl: opts.url ?? "https://www.kiwi.com/pl/booking?token=abc",
  };
}

const mcp = (answer: unknown) => JSON.stringify({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text: JSON.stringify(answer) }] } });

describe("Kiwi.com for fare watches", () => {
  test("the arguments are built from the watch's fields only: PLN, cheapest first, Kiwi's date format", () => {
    assert.deepEqual(fareArguments(query), {
      flyFrom: "Warszawa", flyTo: "Lizbona", departureDate: "01/03/2027", departureDateTo: "31/03/2027",
      nights_in_dst_from: 2, nights_in_dst_to: 4, adults: 1, max_sector_stopovers: 0, currency: "PLN", locale: "pl", sort: "price",
    });
    const oneWay = fareArguments({ ...query, departTo: "2027-03-01", nightsMin: undefined, nightsMax: undefined, directOnly: false });
    assert.equal("departureDateTo" in oneWay || "nights_in_dst_from" in oneWay || "max_sector_stopovers" in oneWay, false);
  });

  test("only kiwi.com links, only PLN, cheapest first; control characters are stripped from names", () => {
    const options = fareOptions({
      currency: "PLN",
      itineraries: [itinerary(420), itinerary(300, { url: "https://evil.example/kiwi.com" }), itinerary(310, { carrier: "LOT‮\u0007" }), { price: "x" }],
    });
    assert.deepEqual(options.map((o) => [o.pricePln, o.airlines]), [[310, ["LOT", "Wizz Air"]], [420, ["Wizz Air"]]]);
    assert.equal(options[0]!.returnDeparts, "2027-03-15T10:30:00");
    assert.throws(() => fareOptions({ currency: "EUR", itineraries: [itinerary(100)] }), FareSearchError);
    assert.deepEqual(fareOptions({ currency: "PLN", itineraries: [] }), []);
  });

  test("an MCP answer as JSON or as server-sent events; an error is a refusal", () => {
    const answer = { currency: "PLN", itineraries: [] };
    assert.deepEqual(parseMcpToolAnswer(mcp(answer)), answer);
    assert.deepEqual(parseMcpToolAnswer(`event: message\ndata: ${mcp(answer)}\n\n`), answer);
    assert.throws(() => parseMcpToolAnswer(JSON.stringify({ jsonrpc: "2.0", id: 1, error: { code: -1 } })), (e) => e instanceof FareSearchError && e.code === "refused");
  });

  test("one POST to the one fixed tool; 429 is a refusal, a network error is unavailable", async () => {
    const calls: { url: string; body: unknown }[] = [];
    const ok = new KiwiFareSearch("https://kiwi.test", async (url, init) => {
      calls.push({ url: String(url), body: JSON.parse(String(init?.body)) });
      return new Response(mcp({ currency: "PLN", itineraries: [itinerary(299)] }), { status: 200 });
    });
    const found = await ok.search(query, AbortSignal.timeout(1000));
    assert.equal(found[0]!.pricePln, 299);
    assert.equal(calls.length, 1);
    assert.deepEqual((calls[0]!.body as { method: string; params: { name: string } }).method, "tools/call");
    assert.equal((calls[0]!.body as { params: { name: string } }).params.name, "search-flight");
    const limited = new KiwiFareSearch("https://kiwi.test", async () => new Response("", { status: 429 }));
    await assert.rejects(limited.search(query, AbortSignal.timeout(1000)), (e) => e instanceof FareSearchError && e.code === "refused");
    const down = new KiwiFareSearch("https://kiwi.test", async () => { throw new TypeError("fetch failed"); });
    await assert.rejects(down.search(query, AbortSignal.timeout(1000)), (e) => e instanceof FareSearchError && e.code === "unavailable");
  });
});

// ---------- the message ----------

describe("the message", () => {
  const base = { reason: "below_typical" as const };

  test("discreet, like a deal watch's push: never the route, dates, airline or price; says the app has the details and nothing was booked", () => {
    assert.equal(dealMessage({ ...base, language: "pl" }),
      "Cena lotu, który obserwujesz, spadła. Szczegóły w aplikacji Doddy. Nic nie zostało zarezerwowane.");
    assert.equal(dealMessage({ ...base, language: "en" }),
      "A fare you're watching dropped. Details in the Doddy app. Nothing was booked.");
    // At or under the limit may be the first price seen: not called a drop.
    assert.equal(dealMessage({ reason: "limit", language: "pl" }),
      "Cena lotu, który obserwujesz, mieści się w twoim limicie. Szczegóły w aplikacji Doddy. Nic nie zostało zarezerwowane.");
    assert.equal(dealMessage({ reason: "limit", language: "en" }),
      "A fare you're watching is within your price limit. Details in the Doddy app. Nothing was booked.");
    for (const m of [dealMessage({ ...base, language: "pl" }), dealMessage({ reason: "limit", language: "en" })]) {
      assert.equal(/\d/.test(m), false, "no price, date or time");
      assert.equal(/zł|kiwi|→/i.test(m), false);
    }
  });

  test("never a link; a tap opens the fare watches by kind only", () => {
    assert.equal(/https?:/.test(dealMessage({ ...base, language: "pl" })), false);
    const key = "fare-watch:6f1c2a9e-0000-4000-8000-000000000000";
    assert.deepEqual(pushData(key), { kind: "fare-watch" });
    assert.deepEqual(Object.keys(pushData(key)!), ["kind"]);
    assert.equal(pushData("fare-watch-text:6f1c2a9e-0000-4000-8000-000000000000"), undefined, "a text carries no push data");
  });
});

// ---------- the routes, the checks and the telling (database) ----------

class FakeKiwi implements FareSearch {
  calls: FareQuery[] = [];
  next: (FareOption[] | Error)[] = [];
  async search(q: FareQuery): Promise<FareOption[]> {
    this.calls.push(q);
    const n = this.next.shift() ?? [];
    if (n instanceof Error) throw n;
    return n;
  }
}

const option = (pricePln: number, day = "2027-02-12"): FareOption => ({
  pricePln, airlines: ["Ryanair"], from: "WMI", to: "BCN", departs: `${day}T06:00:00`, arrives: `${day}T09:00:00`, stops: 0,
  returnDeparts: "2027-02-14T20:00:00", returnStops: 0, bookingUrl: `https://www.kiwi.com/pl/booking?token=${pricePln}`,
});

describe("fare watches", { skip: dbSkip }, () => {
  let db: Db;
  before(async () => { db = await freshDb(); });
  after(async () => { await db?.end(); });
  beforeEach(async () => {
    await db.query("DELETE FROM fare_watches");
    await db.query("DELETE FROM outbound_messages");
  });

  async function world(opts: { settings?: Partial<FareWatchSettings>; wired?: boolean } = {}) {
    const clock = { now: MORNING };
    const kiwi = new FakeKiwi();
    const settings = { ...DEFAULT_FARE_WATCH_SETTINGS, ...opts.settings };
    const logs: { msg: string; extra?: object }[] = [];
    const log = (msg: string, extra?: object) => logs.push({ msg, extra });
    const base = await testApp(db, {
      ...(opts.wired === false ? {} : { fareWatches: { settings, search: kiwi, now: () => clock.now } }),
      watchLog: log,
    });
    const ctx = fareWatchContext(db, { settings, cipher: testCipher, push: base.push, search: kiwi, now: () => clock.now, log }) as FareWatchContext;
    const newAccount = async (withPush = true) => {
      const r = await base.app.inject({ method: "POST", url: "/v1/accounts" });
      const { accountId, deviceToken } = r.json() as { accountId: string; deviceToken: string };
      const h = { authorization: `Bearer ${deviceToken}` };
      if (withPush) {
        const p = await base.app.inject({ method: "PUT", url: "/v1/device/push-token", headers: h, payload: { token: "ab".repeat(32), environment: "production" } });
        assert.ok(p.statusCode < 300, p.body);
      }
      return { accountId, h };
    };
    const me = await newAccount();
    const api = (method: "GET" | "POST" | "DELETE", url: string, payload?: unknown, headers: object = me.h) =>
      base.app.inject({ method, url, headers: headers as Record<string, string>, payload: payload as never });
    const watch = async (body: object = {}, headers: object = me.h) => {
      const r = await api("POST", "/v1/fare-watches", { ...weekend, ...body }, headers);
      assert.equal(r.statusCode, 201, r.body);
      return (r.json() as { watch: { id: string } }).watch;
    };
    const messages = async () => (await db.query<{ idempotency_key: string; channel: string }>(
      "SELECT idempotency_key, channel FROM outbound_messages WHERE idempotency_key LIKE 'fare-watch%' ORDER BY created_at, idempotency_key")).rows;
    return { ...base, clock, kiwi, ctx, logs, api, watch, messages, me, newAccount, advance: (ms: number) => { clock.now = new Date(clock.now.getTime() + ms); } };
  }

  const weekend = { from: "Warszawa", to: "Barcelona", departFrom: "2027-02-01", departTo: "2027-02-28", nightsMin: 2, nightsMax: 3, language: "pl", timeZone: "Europe/Warsaw" };

  test("off unless switched on: making and listing answer 503 and nothing is stored", async () => {
    const w = await world({ settings: { enabled: false } });
    for (const [method, url] of [["POST", "/v1/fare-watches"], ["GET", "/v1/fare-watches"]] as const) {
      const r = await w.api(method, url, method === "POST" ? weekend : undefined);
      assert.deepEqual([r.statusCode, r.json()], [503, { error: "fare_watches_disabled" }], `${method} ${url}`);
    }
    assert.equal((await w.api("DELETE", `/v1/fare-watches/${crypto.randomUUID()}`)).statusCode, 404, "deleting works whatever the switch");
    assert.equal((await db.query("SELECT count(*)::int AS n FROM fare_watches")).rows[0].n, 0);
    assert.deepEqual(await checkFareWatches(w.ctx), {}, "and nothing is checked");
    assert.equal(w.kiwi.calls.length, 0);
  });

  test("strict bodies and date rules are refused by field; a device token is needed", async () => {
    const w = await world();
    const bad = async (body: object) => {
      const r = await w.api("POST", "/v1/fare-watches", { ...weekend, ...body });
      assert.equal(r.statusCode, 400, JSON.stringify(body));
      return (r.json() as { fields: string[] }).fields;
    };
    assert.deepEqual(await bad({ note: "x" }), [""]);
    assert.deepEqual(await bad({ to: "https://kiwi.com" }), ["to"], "a place is letters only, so a message can name it");
    assert.deepEqual(await bad({ from: "W4W" }), ["from"]);
    assert.deepEqual(await bad({ departFrom: "2027-02-30" }), ["departFrom"]);
    assert.deepEqual(await bad({ departFrom: "2026-11-01", departTo: "2026-11-05" }), ["departFrom"], "in the past");
    assert.deepEqual(await bad({ departFrom: "2027-02-01", departTo: "2027-05-01" }), ["departTo"], "a window of at most 62 days");
    assert.deepEqual(await bad({ departTo: "2027-01-31" }), ["departTo"]);
    assert.deepEqual(await bad({ nightsMin: 4, nightsMax: 2 }), ["nightsMax"]);
    assert.deepEqual(await bad({ nightsMax: undefined }), ["nightsMax"]);
    assert.deepEqual(await bad({ to: "warszawa" }), ["to"]);
    assert.deepEqual(await bad({ maxPricePln: 0 }), ["maxPricePln"]);
    assert.deepEqual(await bad({ timeZone: "Mars/Base" }), ["timeZone"]);
    assert.equal((await w.api("POST", "/v1/fare-watches", weekend, {})).statusCode, 401);
  });

  test("made: the route is stored encrypted, the limit in grosze; the same route twice is refused; caps per account and server", async () => {
    const w = await world({ settings: { maxPerAccount: 2, maxPerServer: 3 } });
    const made = await w.watch({ maxPricePln: 300 });
    const { rows: [row] } = await db.query("SELECT * FROM fare_watches WHERE id = $1", [made.id]);
    assert.equal(row.max_price_minor, 30_000);
    assert.equal(Buffer.from(row.route_ciphertext).includes(Buffer.from("Barcelona")), false);
    assert.equal(JSON.parse(testCipher.decrypt(row.route_ciphertext, routeAad(w.me.accountId, made.id))).to, "Barcelona");
    assert.equal(row.ends_at.toISOString(), "2027-03-01T00:00:00.000Z", "the day after the last departure day");
    assert.ok(ENCRYPTED_COLUMNS.some((c) => c.table === "fare_watches" && c.column === "route_ciphertext"));
    assert.ok(ENCRYPTED_COLUMNS.some((c) => c.table === "fare_deals" && c.column === "details_ciphertext"));
    const again = await w.api("POST", "/v1/fare-watches", { ...weekend, to: "barcelona " });
    assert.deepEqual([again.statusCode, again.json()], [409, { error: "already_watching" }]);
    await w.watch({ to: "Lizbona" });
    const third = await w.api("POST", "/v1/fare-watches", { ...weekend, to: "Rzym" });
    assert.deepEqual([third.statusCode, third.json()], [409, { error: "too_many_watches" }]);
    const other = await w.newAccount();
    await w.watch({ to: "Rzym" }, other.h);
    const full = await w.api("POST", "/v1/fare-watches", { ...weekend, to: "Paryż" }, other.h);
    assert.deepEqual([full.statusCode, full.json()], [409, { error: "server_full" }]);
    assert.equal(JSON.stringify(w.logs).includes("Barcelona"), false, "logs carry ids and counts, never places");
  });

  test("checked on its schedule: once per due time, twice a day; Kiwi gets the watch's own route", async () => {
    const w = await world();
    await w.watch();
    w.kiwi.next.push([option(500)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { too_few_observations: 1 });
    assert.deepEqual(w.kiwi.calls, [{ from: "Warszawa", to: "Barcelona", departFrom: "2027-02-01", departTo: "2027-02-28", nightsMin: 2, nightsMax: 3, adults: 1, directOnly: false }]);
    assert.deepEqual(await checkFareWatches(w.ctx), {}, "not due again yet");
    w.advance(11 * HOUR);
    assert.deepEqual(await checkFareWatches(w.ctx), {});
    w.advance(1 * HOUR);
    w.kiwi.next.push([option(510)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { too_few_observations: 1 });
    assert.equal(w.kiwi.calls.length, 2);
  });

  test("no limit: a deal only after enough checks and clearly under the median; told once; a repeat isn't told", async () => {
    const w = await world();
    const made = await w.watch();
    const check = async (price: number, day?: string) => {
      w.kiwi.next.push([option(price, day), option(price + 100)]);
      const counts = await checkFareWatches(w.ctx);
      w.advance(DAY); // a day each, so every check is at 10:00 in Warsaw
      return counts;
    };
    for (let i = 0; i < MIN_OBSERVATIONS; i++) assert.deepEqual(await check(500), { too_few_observations: 1 });
    assert.deepEqual(await check(400), { not_below_typical: 1 }, "20% under is not clearly a deal");
    // A deal under the usual price, with no limit of the user's, is a routine item: the gate (proactiveGate.ts) holds it
    // for the daily brief, and it waits in the app. Each is told (to the app) once.
    assert.deepEqual(await check(360), { deal_found: 1, app_only: 1 });
    assert.deepEqual(await check(350, "2027-02-19"), { repeat: 1 }, "not 10% under the deal already found");
    assert.deepEqual(await check(320, "2027-02-19"), { deal_found: 1, app_only: 1 });
    const lastCheck = w.clock.now;
    assert.deepEqual(await check(280, "2027-02-20"), { deal_found: 1, app_only: 1 });
    assert.equal((await w.messages()).length, 0);
    const decisions = await db.query<{ reason: string; decision: string; rule: string }>(
      "SELECT reason, decision, rule FROM proactive_decisions WHERE source = 'fare_watch' AND account_id = $1", [w.me.accountId]);
    assert.deepEqual(decisions.rows, Array(3).fill({ reason: "fare_below_typical", decision: "brief", rule: "routine" }));
    assert.deepEqual((await db.query("SELECT DISTINCT told_by FROM fare_deals WHERE watch_id = $1", [made.id])).rows, [{ told_by: "app" }]);

    const list = (await w.api("GET", "/v1/fare-watches")).json() as { watches: { id: string; checks: number; lowestSeenPln: number; latestDeal: Record<string, unknown> }[] };
    assert.equal(list.watches.length, 1);
    assert.equal(list.watches[0]!.id, made.id);
    assert.equal(list.watches[0]!.checks, 11);
    assert.equal(list.watches[0]!.lowestSeenPln, 280);
    assert.deepEqual(list.watches[0]!.latestDeal, {
      id: list.watches[0]!.latestDeal.id, pricePln: 280, reason: "below_typical", comparedPln: 500,
      checkedAt: lastCheck.toISOString(),
      source: "Kiwi.com", airlines: ["Ryanair"], from: "WMI", to: "BCN", departs: "2027-02-20T06:00:00", arrives: "2027-02-20T09:00:00", stops: 0,
      returnDeparts: "2027-02-14T20:00:00", returnStops: 0, bookingUrl: "https://www.kiwi.com/pl/booking?token=280",
    });
  });

  test("with a limit: only at or under it; the same deal found again is never told twice; the daily cap holds", async () => {
    const w = await world({ settings: { pushesPerDay: 1 } });
    await w.watch({ maxPricePln: 300 });
    w.kiwi.next.push([option(310)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { over_limit: 1 });
    w.advance(12 * HOUR + DAY / 2); // the next morning
    w.kiwi.next.push([option(290)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { deal_found: 1, pushed: 1 });
    w.advance(DAY);
    w.kiwi.next.push([option(290)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { repeat: 1 });
    assert.equal((await w.messages()).length, 1);
    // Under the user's own limit is worth a notification within the day's budget (proactiveGate.ts, high_value).
    assert.deepEqual((await db.query("SELECT reason, decision, rule FROM proactive_decisions WHERE account_id = $1", [w.me.accountId])).rows,
      [{ reason: "fare_below_limit", decision: "push", rule: "high_value" }]);
    // The test's clock runs ahead of the database's: send what was queued now.
    await db.query("UPDATE outbound_messages SET send_at = now() WHERE account_id = $1", [w.me.accountId]);
    await dispatchDue(db, { push: w.push, sms: w.sms, cipher: testCipher });
    assert.equal(w.push.sent.length, 1);
    assert.equal(w.push.sent[0]!.body.includes("Barcelona"), false, "the lock screen never shows the route");
    // The kind, the gate's reason code and whether "Less like this" applies: codes only, never the route or the price.
    assert.deepEqual(w.push.sent[0]!.data, { kind: "fare-watch", reason: "fare_below_limit", adjustable: true });
    // A cheaper one an hour after a message: over the day's cap, so it waits in the app.
    w.advance(-DAY + HOUR);
    await db.query("UPDATE fare_watches SET next_check_at = $1", [w.clock.now]);
    w.kiwi.next.push([option(250)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { deal_found: 1, over_cap: 1 });
    assert.equal((await w.messages()).length, 1);
  });

  test("quiet hours hold a deal until morning; one held past a day is shown in the app only", async () => {
    const w = await world();
    await w.watch({ maxPricePln: 300 });
    w.advance(13 * HOUR); // 23:00 in Warsaw
    w.kiwi.next.push([option(250)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { deal_found: 1, held_quiet_hours: 1 });
    w.advance(10 * HOUR); // 09:00
    assert.deepEqual(await tellFareWatches(w.ctx), { pushed: 1 });

    const late = await world();
    await late.watch({ to: "Lizbona", maxPricePln: 300 });
    late.advance(13 * HOUR);
    late.kiwi.next.push([option(250)]);
    await checkFareWatches(late.ctx);
    late.advance(DAY + 10 * HOUR);
    assert.deepEqual(await tellFareWatches(late.ctx), { stale: 1 });
    const { rows } = await db.query("SELECT told_by FROM fare_deals ORDER BY told_by");
    assert.deepEqual(rows.map((r) => r.told_by), ["app", "push"]);
  });

  test("no device and no verified number: the deal waits in the app; nothing is invented when Kiwi fails or finds nothing", async () => {
    const w = await world();
    const quiet = await w.newAccount(false);
    await w.watch({ maxPricePln: 300 }, quiet.h);
    w.kiwi.next.push([option(250)]);
    assert.deepEqual(await checkFareWatches(w.ctx), { deal_found: 1, app_only: 1 });
    assert.equal((await w.messages()).length, 0);

    await w.watch({ to: "Rzym" });
    w.advance(12 * HOUR);
    w.kiwi.next.push(new FareSearchError("unavailable"), []);
    assert.deepEqual(await checkFareWatches(w.ctx), { search_failed: 1, no_flights: 1 });
    const list = (await w.api("GET", "/v1/fare-watches")).json() as { watches: { checks: number; failedChecks: number; latestDeal?: unknown }[] };
    assert.equal(list.watches.length, 1);
    assert.equal(list.watches[0]!.checks, 0, "a failed or empty search records no price");
    assert.equal(list.watches[0]!.latestDeal, undefined);
  });

  test("the account's own: another account sees nothing and can't delete; delete and account deletion remove everything; ended watches are tidied", async () => {
    const w = await world();
    const made = await w.watch({ maxPricePln: 300 });
    w.kiwi.next.push([option(250)]);
    await checkFareWatches(w.ctx);
    const other = await w.newAccount();
    assert.deepEqual((await w.api("GET", "/v1/fare-watches", undefined, other.h)).json(), { watches: [] });
    assert.equal((await w.api("DELETE", `/v1/fare-watches/${made.id}`, undefined, other.h)).statusCode, 404);
    assert.equal((await w.api("DELETE", `/v1/fare-watches/${made.id}`)).statusCode, 204);
    const count = async () => (await db.query(
      "SELECT (SELECT count(*)::int FROM fare_watches) AS w, (SELECT count(*)::int FROM fare_observations) AS o, (SELECT count(*)::int FROM fare_deals) AS d")).rows[0];
    assert.deepEqual(await count(), { w: 0, o: 0, d: 0 });

    await w.watch();
    w.kiwi.next.push([option(250)]);
    await checkFareWatches(w.ctx);
    assert.equal((await w.api("DELETE", "/v1/account")).statusCode, 204);
    assert.deepEqual(await count(), { w: 0, o: 0, d: 0 });

    const t = await world();
    await t.watch({ departFrom: "2026-12-05", departTo: "2026-12-06" });
    t.advance(5 * DAY);
    assert.deepEqual(await tidyFareWatches(t.ctx), {});
    t.advance(2 * DAY);
    assert.deepEqual(await tidyFareWatches(t.ctx), { ended: 1 });
  });
});
