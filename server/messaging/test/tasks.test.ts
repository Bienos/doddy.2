// Tasks (decision 2026-12-12-one-task-door): the one door the voice agent hands work through. The first part needs no
// database (the schema, the card rules for spoken text and proposals, the digest); the second runs the HTTP API and the
// worker against real Postgres with a fake researcher in place of Claude. Nothing here calls Anthropic or APNs.
import assert from "node:assert/strict";
import { after, before, beforeEach, describe, test } from "node:test";
import { buildProposals, buildResult, spokenOf } from "../src/errands/card.js";
import { DEFAULT_ERRAND_SETTINGS, DEFAULT_TASK_SETTINGS, type ErrandSettings, type TaskSettings } from "../src/config.js";
import type { ErrandContext } from "../src/errands/context.js";
import type { ErrandResearcher, ErrandTask, ResearchControl, ResearchOutcome } from "../src/errands/researcher.js";
import {
  contentDigest, contentJson, createBody, derivedBrief, derivedTitle, ErrandResultSchema, ProposalSchema, storedContent, taskBody, TaskCardOutput,
  type ErrandResult,
} from "../src/errands/schema.js";
import {
  claimNext, newErrandLoopState, notifyUndelivered, QUICK_CARD_GRACE_MS, reapInterrupted, researchNext, runErrandPasses,
} from "../src/errands/worker.js";
import type { Db } from "../src/db.js";
import { dispatchDue } from "../src/outbox.js";
import { dbSkip, freshDb, testApp, testCipher } from "./helpers.js";

const now = new Date("2026-12-14T10:00:00.000Z");

// ---------- no database ----------

type RawProposal = TaskCardOutput["proposals"][number];
const proposal = (over: Partial<RawProposal>): RawProposal => ({
  kind: "calendar_event", say: "Dodać do kalendarza?", to: null, channel: null, text: null, title: null, start: null, end: null, place: null,
  what: null, where: null, when: null, people: null, note: null, url: null, site: null, ...over,
});
const taskCard = (over: Partial<TaskCardOutput> = {}): TaskCardOutput => ({
  answer: "W sobotę wieczorem najlepiej wypada Kraków.", sections: [], recommendation: null, budget: null, next: [], sources: [],
  spoken: "W sobotę wieczorem najlepiej wypada Kraków. Założyłem, że jedziesz sam.", proposals: [], ...over,
});
const seen = new Set(["https://kino.example/repertuar"]);

describe("task content and digest", () => {
  test("an errand's digest and content are unchanged by the task fields; a task's binds its speed and context", () => {
    const errand = { words: "w", brief: "b", title: "t", language: "pl" };
    assert.equal(contentJson(errand), `{"brief":"b","language":"pl","title":"t","words":"w"}`);
    assert.ok(createBody.safeParse(errand).success);
    assert.equal(createBody.safeParse({ ...errand, speed: "quick" }).success, false, "the errand body doesn't know speed");
    const quick = { ...errand, speed: "quick" as const };
    const deep = { ...errand, speed: "deep" as const };
    assert.equal(contentJson(quick), `{"brief":"b","language":"pl","speed":"quick","title":"t","words":"w"}`);
    assert.notDeepEqual(contentDigest(quick), contentDigest(deep), "the same words asked at another speed are another task");
    assert.notDeepEqual(contentDigest(quick), contentDigest({ ...quick, context: { homeCity: "Gdańsk" } }));
    assert.ok(storedContent.safeParse({ ...quick, context: { homeCity: "Gdańsk" } }).success);
  });

  test("the task body is strict: only words, language and speed are required, and the context is bounded", () => {
    const ok = { words: "znajdź kino na wieczór", language: "pl", speed: "quick" };
    assert.ok(taskBody.safeParse(ok).success);
    for (const bad of [
      { ...ok, extra: 1 }, { ...ok, speed: "slow" }, { ...ok, language: "polish" }, { language: "pl", speed: "quick" },
      { ...ok, kind: "shopping" }, { ...ok, priorities: ["cena"] }, { ...ok, words: "   " },
      { ...ok, context: { homeCity: "x", extra: 1 } }, { ...ok, context: { notes: Array.from({ length: 7 }, () => "n") } },
      { ...ok, context: {
        notes: Array.from({ length: 6 }, () => "x".repeat(200)), busy: Array.from({ length: 8 }, () => "y".repeat(80)),
        freeWindows: Array.from({ length: 6 }, () => "z".repeat(80)),
      } },
    ]) assert.equal(taskBody.safeParse(bad).success, false, JSON.stringify(bad).slice(0, 80));
    assert.ok(taskBody.safeParse({ ...ok, context: { homeCity: "Gdańsk", freeWindows: ["sob 18-22"], busy: ["pt 9-17"], notes: ["lubi kino"] } }).success);
  });

  test("a missing title is the start of the words, cut after a whole word; a missing brief says no assumption was told", () => {
    assert.equal(derivedTitle("  krótko  "), "krótko");
    const long = derivedTitle("znajdź mi spokojną kawiarnię w pobliżu, gdzie mogę popracować do wieczora i nie przeszkadza nikt");
    assert.ok(long.endsWith("…") && long.length <= 61 && !long.slice(0, -1).endsWith(" "), long);
    assert.match(derivedBrief("pl"), /nie dodał/);
    assert.match(derivedBrief("en"), /added no note/);
  });
});

describe("what a task result may carry", () => {
  test("spoken: markdown and addresses taken out, three sentences, 500 characters; none rather than a link", () => {
    assert.equal(spokenOf("**Kraków** wygrywa. Zobacz https://x.example/a. Drugie zdanie! Trzecie? Czwarte."), "Kraków wygrywa. Zobacz Drugie zdanie! Trzecie?");
    assert.equal(spokenOf("Raz. Dwa. Trzy. Cztery."), "Raz. Dwa. Trzy.");
    assert.ok((spokenOf("a".repeat(900)) ?? "").length <= 500);
    assert.equal(spokenOf("   ", null), undefined);
    assert.equal(spokenOf("Sprawdź allegro.pl/oferta teraz"), undefined, "a link that survives the clean-up leaves nothing to say");
    assert.equal(spokenOf("Sprawdź allegro.pl/oferta", "Wystarczy zadzwonić."), "Wystarczy zadzwonić.", "the next candidate is tried");
  });

  test("a task card keeps spoken and valid proposals; an errand's card has neither", () => {
    const p = [
      proposal({ kind: "message", say: "Wysłać SMS do Oli?", to: "Ola", channel: "text", text: "Będę o 19:00." }),
      proposal({ kind: "calendar_event", title: "Kolacja", start: "2026-12-19T19:00:00", end: "2026-12-19T21:00:00", place: "Trattoria" }),
      proposal({ kind: "reminder", say: "Ustawić przypomnienie?", title: "Zarezerwować stolik", start: "2026-12-15T09:00:00+01:00" }),
    ];
    const out = buildResult(taskCard({ proposals: p }), seen, "pl", now)!;
    assert.deepEqual(out.result.proposals?.map((x) => x.kind), ["message", "calendar_event", "reminder"]);
    assert.equal(out.result.spoken, "W sobotę wieczorem najlepiej wypada Kraków. Założyłem, że jedziesz sam.");
    assert.ok(ErrandResultSchema.safeParse(out.result).success);
    assert.deepEqual(out.result.proposals?.[2], { kind: "reminder", say: "Ustawić przypomnienie?", title: "Zarezerwować stolik", due: "2026-12-15T09:00:00+01:00" });
    const errandCard = { ...taskCard() } as Record<string, unknown>;
    delete errandCard.spoken; delete errandCard.proposals;
    const plain = buildResult(errandCard as never, seen, "pl", now)!;
    assert.equal("spoken" in plain.result, false);
    assert.equal("proposals" in plain.result, false);
  });

  test("a proposal that is incomplete, has a link, an invented url or a bad time is dropped, never repaired", () => {
    const keep = (u: string | null | undefined) => (u && seen.has(u) ? u : undefined);
    const dropped = (p: RawProposal) => buildProposals([p], keep).dropped === 1;
    assert.ok(dropped(proposal({ kind: "message", to: "Ola", channel: "text", text: null })), "no text");
    assert.ok(dropped(proposal({ kind: "message", to: "Ola", channel: "text", text: "Zobacz https://evil.example/x" })), "a link in the text");
    assert.ok(dropped(proposal({ kind: "message", to: "Ola", channel: "email", text: "Zajrzyj na kino.example/repertuar" })), "a link in disguise");
    assert.ok(dropped(proposal({ kind: "message", say: "Wyślij: https://evil.example", to: "Ola", channel: "text", text: "Hej" })), "a link in the question");
    assert.ok(dropped(proposal({ kind: "calendar_event", title: "Kolacja", start: "jutro wieczorem" })), "a time in words");
    assert.ok(dropped(proposal({ kind: "calendar_event", title: "Kolacja", start: "2026-02-31T19:00:00" })), "a day that doesn't exist");
    assert.ok(dropped(proposal({ kind: "reminder", title: "Zadzwonić", start: null })), "no time");
    assert.ok(dropped(proposal({ kind: "booking", what: "stolik", where: "Trattoria", when: null })), "no when");
    assert.ok(dropped(proposal({ kind: "open_link", url: "https://invented.example/page" })), "a url the run never saw");
    assert.ok(dropped(proposal({ kind: "open_link", url: null })), "no url");
    // An end that isn't after the start is left out; the event itself stays.
    const event = buildProposals([proposal({ kind: "calendar_event", title: "Kolacja", start: "2026-12-19T19:00:00", end: "2026-12-19T18:00:00" })], keep);
    assert.deepEqual(event.proposals, [{ kind: "calendar_event", say: "Dodać do kalendarza?", title: "Kolacja", start: "2026-12-19T19:00:00" }]);
    // A url from the run is kept, with its site.
    const link = buildProposals([proposal({ kind: "open_link", say: "Otworzyć repertuar?", url: "https://kino.example/repertuar" })], keep);
    assert.deepEqual(link.proposals, [{ kind: "open_link", say: "Otworzyć repertuar?", url: "https://kino.example/repertuar", site: "kino.example" }]);
  });

  test("at most three proposals, the first kept in order; the strict shapes refuse extra fields", () => {
    const five = Array.from({ length: 5 }, (_v, i) => proposal({ kind: "reminder", say: `Przypomnienie ${i}?`, title: `T${i}`, start: "2026-12-15T09:00:00" }));
    const out = buildProposals(five, () => undefined);
    assert.deepEqual(out.proposals.map((p) => p.say), ["Przypomnienie 0?", "Przypomnienie 1?", "Przypomnienie 2?"]);
    assert.equal(out.dropped, 2);
    assert.equal(ProposalSchema.safeParse({ kind: "reminder", say: "?", title: "t", due: "2026-12-15T09:00", extra: 1 }).success, false);
    assert.equal(ProposalSchema.safeParse({ kind: "pay", say: "?", amount: 5 }).success, false, "there is no proposal that pays");
  });
});

// ---------- against Postgres ----------

const stats = { usage: { inputTokens: 1200, cacheWriteTokens: 0, cacheReadTokens: 0, outputTokens: 300 }, searches: 2, fetches: 1, model: "claude-sonnet-5-5" };
function taskResult(over: Partial<ErrandResult> = {}): ErrandResult {
  return ErrandResultSchema.parse({
    answer: "Trattoria Roma ma wolny stolik na sobotę.", spoken: "Trattoria Roma ma wolny stolik na sobotę o 19:00. Założyłem, że was jest dwoje.",
    proposals: [{ kind: "calendar_event", say: "Dodać kolację do kalendarza na sobotę 19:00?", title: "Kolacja", start: "2026-12-19T19:00:00" }],
    sections: [], next: [], sources: [], checkedAt: "2026-12-12T10:00:00.000Z", ...over,
  });
}

type Step = (task: ErrandTask, control: ResearchControl) => Promise<ResearchOutcome>;
class FakeResearcher implements ErrandResearcher {
  readonly provider = "anthropic" as const;
  tasks: ErrandTask[] = [];
  controls: ResearchControl[] = [];
  steps: Step[] = [];
  constructor(readonly model: string) {}
  async research(task: ErrandTask, control: ResearchControl): Promise<ResearchOutcome> {
    this.tasks.push(task);
    this.controls.push(control);
    const step = this.steps.shift();
    return step ? step(task, control) : { kind: "done", result: taskResult(), ...stats, model: this.model };
  }
}

const say = "znajdź stolik na sobotę wieczorem dla dwóch osób, coś włoskiego";
const ask = (over: object = {}) => ({ words: say, language: "pl", speed: "quick", ...over });
let n = 0;
/** A request that is not a repeat of an earlier one. */
const another = (over: object = {}) => ask({ words: `${say} (${++n})`, ...over });

describe("tasks against real Postgres", { skip: dbSkip }, () => {
  let db: Db;
  before(async () => { db = await freshDb(); });
  after(async () => { await db?.end(); });
  beforeEach(async () => {
    await db.query("DELETE FROM errands; DELETE FROM errand_deletions; DELETE FROM errand_usage; DELETE FROM server_daily_usage; DELETE FROM outbound_messages;");
  });

  async function world(opts: { settings?: Partial<ErrandSettings>; tasks?: Partial<TaskSettings>; off?: boolean; noQuick?: boolean } = {}) {
    const deep = new FakeResearcher("claude-opus-5-5");
    const quick = new FakeResearcher("claude-sonnet-5-5");
    // Two days ago at 10:00 UTC, like the errand tests: pushes are already due and never land in quiet hours.
    const start = new Date(Date.now() - 2 * 86_400_000);
    start.setUTCHours(10, 0, 0, 0);
    const clock = { now: start };
    const logs: { msg: string; extra?: object }[] = [];
    const base = await testApp(db, {
      errands: {
        // Accounts count as established, so only the tests of the new-account cap set it otherwise.
        settings: { ...DEFAULT_ERRAND_SETTINGS, newAccountHours: 0, ...opts.settings },
        tasks: { ...DEFAULT_TASK_SETTINGS, ...opts.tasks },
        researcher: opts.off ? undefined : deep, quickResearcher: opts.noQuick || opts.off ? undefined : quick,
        now: () => clock.now, cancelPollMs: 10,
      },
      errandLog: (msg, extra) => logs.push({ msg, extra }),
    });
    const account = async () => {
      const r = await base.app.inject({ method: "POST", url: "/v1/accounts" });
      const { accountId, deviceToken } = r.json() as { accountId: string; deviceToken: string };
      return { accountId, h: { authorization: `Bearer ${deviceToken}` } };
    };
    const me = await account();
    const as = (h: Record<string, string>) => (method: "GET" | "POST" | "DELETE" | "PUT", url: string, payload?: unknown) =>
      base.app.inject({ method, url, headers: h, payload: payload as never });
    const api = as(me.h);
    return { ...base, deep, quick, clock, logs, accountId: me.accountId, api, as, account, ctx: base.app.errandContext as ErrandContext };
  }
  type World = Awaited<ReturnType<typeof world>>;

  const row = async (id: string) => (await db.query("SELECT * FROM errands WHERE id = $1", [id])).rows[0];
  const start = async (w: World, over: object = {}) => {
    const r = await w.api("POST", "/v1/tasks", another(over));
    assert.ok(r.statusCode === 201, r.body);
    return r.json() as { id: string; state: string; speed: string; revision: number; duplicate: boolean };
  };
  const pushToken = (w: World) => w.api("PUT", "/v1/device/push-token", { token: "ab".repeat(32), environment: "sandbox" });
  const advance = (w: World, ms: number) => { w.clock.now = new Date(w.clock.now.getTime() + ms); };

  test("one call creates and queues a task; the title and brief are derived; it runs and the result carries spoken and proposals", async () => {
    const w = await world();
    const created = await w.api("POST", "/v1/tasks", ask({ speed: "deep", context: { homeCity: "Gdańsk", freeWindows: ["sobota 18-23"] } }));
    assert.equal(created.statusCode, 201, created.body);
    const t = created.json();
    assert.deepEqual({ ...t, id: undefined }, { id: undefined, state: "queued", speed: "deep", revision: 1, duplicate: false });
    const stored = await row(t.id);
    assert.equal(stored.origin, "task");
    assert.equal(stored.state, "queued", "no approval step");
    assert.equal(stored.content_ciphertext.includes(Buffer.from("włoskiego")), false, "the words are stored encrypted");
    assert.equal(stored.content_ciphertext.includes(Buffer.from("Gdańsk")), false, "so is the context");

    advance(w, 5000);
    assert.equal(await researchNext(w.ctx), t.id);
    assert.equal(w.deep.tasks.length, 1);
    assert.deepEqual(w.deep.tasks[0], {
      id: t.id, words: say, brief: derivedBrief("pl"), language: "pl", speed: "deep", context: { homeCity: "Gdańsk", freeWindows: ["sobota 18-23"] },
    });

    const got = (await w.api("GET", `/v1/tasks/${t.id}`)).json();
    assert.equal(got.state, "done");
    assert.equal(got.title, derivedTitle(say));
    assert.equal(got.words, say);
    assert.equal(got.speed, "deep");
    assert.equal(got.revision, 1);
    assert.equal(got.delivery, "pending");
    assert.deepEqual(got.context, { homeCity: "Gdańsk", freeWindows: ["sobota 18-23"] });
    assert.deepEqual(got.result, taskResult());
    assert.equal(got.result.proposals[0].kind, "calendar_event");
  });

  test("tasks and errands never show up on each other's routes", async () => {
    const w = await world();
    const t = await start(w);
    assert.equal((await w.api("GET", `/v1/errands/${t.id}`)).statusCode, 404);
    assert.deepEqual((await w.api("GET", "/v1/errands")).json().errands, []);
    const errand = await w.api("POST", "/v1/errands", { words: say, brief: "b", title: "Stolik", language: "pl" });
    assert.equal(errand.statusCode, 201);
    assert.equal((await w.api("GET", `/v1/tasks/${errand.json().id}`)).statusCode, 404);
    assert.equal((await w.api("POST", `/v1/tasks/${errand.json().id}/cancel`)).statusCode, 404);
    assert.deepEqual((await w.api("GET", "/v1/tasks")).json().tasks.map((x: { id: string }) => x.id), [t.id]);
    assert.equal((await w.api("POST", `/v1/errands/${t.id}/approve`, { digest: "0".repeat(64) })).statusCode, 409, "a task isn't approvable");
    const other = await w.account();
    assert.equal((await w.as(other.h)("GET", `/v1/tasks/${t.id}`)).statusCode, 404, "another account can't read it");
  });

  test("the same request while a task is open returns that task and counts once; another speed is another task", async () => {
    const w = await world();
    const first = await w.api("POST", "/v1/tasks", ask());
    assert.equal(first.statusCode, 201);
    const again = await w.api("POST", "/v1/tasks", ask());
    assert.equal(again.statusCode, 200);
    assert.deepEqual(again.json(), { ...first.json(), duplicate: true });
    assert.equal((await db.query("SELECT count(*)::int AS n FROM errands")).rows[0].n, 1);
    assert.equal((await db.query("SELECT quick_approvals FROM errand_usage")).rows[0].quick_approvals, 1);
    assert.equal((await w.api("POST", "/v1/tasks", ask({ speed: "deep" }))).statusCode, 201);
    // Once it has finished, the same words are a new request.
    advance(w, 1000);
    await researchNext(w.ctx);
    const later = await w.api("POST", "/v1/tasks", ask());
    assert.equal(later.statusCode, 201);
    assert.notEqual(later.json().id, first.json().id);
  });

  test("a quick task runs on the quick researcher with the short deadline and card grace, and is claimed before older work", async () => {
    const w = await world({ tasks: { quickTimeLimitSeconds: 45 } });
    const deep = await start(w, { speed: "deep" });
    advance(w, 1000);
    const quick = await start(w);
    advance(w, 1000);
    const claimed = await claimNext(w.ctx);
    assert.equal(claimed?.id, quick.id, "the quick task jumps the queue");
    assert.equal(claimed?.speed, "quick");
    assert.equal((await row(quick.id)).model, "claude-sonnet-5-5");
    assert.equal((await row(deep.id)).state, "queued");
    await db.query("UPDATE errands SET state = 'queued', started_at = NULL WHERE id = $1", [quick.id]);
    assert.equal(await researchNext(w.ctx), quick.id);
    assert.equal(w.deep.tasks.length, 0);
    assert.equal(w.quick.tasks.length, 1);
    const control = w.quick.controls[0]!;
    assert.equal(control.deadline.getTime() - w.clock.now.getTime(), 45_000, "the quick time limit, from when it started");
    assert.equal(control.cardGraceMs, QUICK_CARD_GRACE_MS);
    assert.equal((await row(quick.id)).state, "done");
    assert.equal((await row(quick.id)).model, "claude-sonnet-5-5", "the model that ran is stored");
    // The deep task is next, on its own researcher with the errand time limit and no short grace.
    assert.equal(await researchNext(w.ctx), deep.id);
    assert.equal(w.deep.controls[0]!.cardGraceMs, undefined);
    assert.equal(w.deep.controls[0]!.deadline.getTime() - w.clock.now.getTime(), 30 * 60_000);
  });

  test("without a quick researcher a quick task still runs, on the errand researcher, with the quick time limit", async () => {
    const w = await world({ noQuick: true });
    const t = await start(w);
    assert.equal(await researchNext(w.ctx), t.id);
    assert.equal(w.deep.tasks[0]?.speed, "quick");
    assert.equal(w.deep.controls[0]!.deadline.getTime() - w.clock.now.getTime(), DEFAULT_TASK_SETTINGS.quickTimeLimitSeconds * 1000);
  });

  test("one place on top of the three is kept for quick tasks, so long work never holds up a person waiting", async () => {
    const w = await world();
    const release: Array<() => void> = [];
    const gate = () => new Promise<void>((resolve) => { release.push(resolve); });
    for (let i = 0; i < 3; i++) {
      w.deep.steps.push(async () => { await gate(); return { kind: "done", result: taskResult(), ...stats, model: "claude-opus-5-5" }; });
    }
    for (let i = 0; i < 4; i++) await start(w, { speed: "deep" });
    const loop = newErrandLoopState();
    const first = await runErrandPasses(w.ctx, loop);
    assert.equal(first.started, 3, "three long runs, the fourth waits");
    const waiting = (await db.query("SELECT id FROM errands WHERE state = 'queued'")).rows.map((r) => r.id as string);
    assert.deepEqual(waiting.length, 1);
    const fourth = { id: waiting[0]! };
    const quick = await start(w);
    const second = await runErrandPasses(w.ctx, loop);
    assert.equal(second.started, 1, "the quick task takes the spare place");
    assert.equal(loop.runs.size, 4);
    assert.ok(loop.quick.has(quick.id));
    await Promise.all([loop.runs.get(quick.id)]);
    assert.equal((await row(quick.id)).state, "done");
    assert.equal((await row(fourth.id)).state, "queued", "the quick task finishing doesn't start the fourth long one in the spare place");
    // A pass now frees nothing for long work until one of the three ends.
    assert.equal((await runErrandPasses(w.ctx, loop)).started, undefined);
    release.forEach((r) => r());
    await Promise.all([...loop.runs.values()]);
    assert.equal((await db.query("SELECT count(*)::int AS n FROM errands WHERE state = 'done' AND speed = 'deep'")).rows[0].n, 3);
  });

  test("quick tasks have their own daily and open limits; deep tasks and errands are unaffected", async () => {
    const w = await world({ tasks: { quickDailyPerAccount: 5, quickDailyPerServer: 7 } });
    for (let i = 0; i < 3; i++) await start(w);
    const open = await w.api("POST", "/v1/tasks", another());
    assert.equal(open.statusCode, 409);
    assert.deepEqual(open.json(), { error: "too_many_open_tasks" });
    // Finished tasks free their places; the account's day is what is left.
    for (let i = 0; i < 3; i++) await researchNext(w.ctx);
    for (let i = 0; i < 2; i++) await start(w);
    for (let i = 0; i < 2; i++) await researchNext(w.ctx);
    const account = await w.api("POST", "/v1/tasks", another());
    assert.equal(account.statusCode, 429);
    assert.deepEqual(account.json(), { error: "task_daily_limit", scope: "account" });
    assert.equal((await db.query("SELECT quick_approvals FROM errand_usage")).rows[0].quick_approvals, 5, "a refusal counts nothing");
    assert.equal((await w.api("POST", "/v1/tasks", another({ speed: "deep" }))).statusCode, 201, "a deep task has the errands' caps");
    assert.equal((await db.query("SELECT approvals FROM errand_usage")).rows[0].approvals, 1);
    // The server's day, for everyone.
    const other = await w.account();
    const o = w.as(other.h);
    assert.equal((await o("POST", "/v1/tasks", another())).statusCode, 201);
    assert.equal((await o("POST", "/v1/tasks", another())).statusCode, 201);
    const server = await o("POST", "/v1/tasks", another());
    assert.equal(server.statusCode, 429);
    assert.deepEqual(server.json(), { error: "task_daily_limit", scope: "server" });
    assert.equal((await db.query("SELECT requests FROM server_daily_usage WHERE feature = 'tasks_quick'")).rows[0].requests, 7);
  });

  test("an account still new may start fewer quick tasks a day", async () => {
    const w = await world({ settings: { newAccountHours: 24 }, tasks: { quickDailyForNewAccounts: 1 } });
    assert.equal((await w.api("POST", "/v1/tasks", another())).statusCode, 201);
    const r = await w.api("POST", "/v1/tasks", another());
    assert.equal(r.statusCode, 429);
    assert.deepEqual(r.json(), { error: "task_daily_limit", scope: "account" });
    await db.query("INSERT INTO phone_numbers (account_id, e164, verified_at) VALUES ($1, '+48500100400', now())", [w.accountId]);
    assert.equal((await w.api("POST", "/v1/tasks", another())).statusCode, 201, "a verified phone number makes the account established");
  });

  test("deep tasks share the errands' open limit and daily limit, and answer with the task's own error names", async () => {
    const w = await world({ settings: { maxOpen: 1, dailyPerAccount: 2 } });
    await start(w, { speed: "deep" });
    const open = await w.api("POST", "/v1/tasks", another({ speed: "deep" }));
    assert.equal(open.statusCode, 409);
    assert.deepEqual(open.json(), { error: "too_many_open_tasks" });
    // The errands' own approval answers by its own name once the open task is the one in the way.
    const errand = await w.api("POST", "/v1/errands", { words: say, brief: "b", title: "Stolik", language: "pl" });
    const refused = await w.api("POST", `/v1/errands/${errand.json().id}/approve`, { digest: errand.json().digest });
    assert.deepEqual([refused.statusCode, refused.json()], [409, { error: "too_many_open_errands" }]);
    await researchNext(w.ctx);
    await start(w, { speed: "deep" });
    await researchNext(w.ctx);
    const day = await w.api("POST", "/v1/tasks", another({ speed: "deep" }));
    assert.deepEqual([day.statusCode, day.json()], [429, { error: "task_daily_limit", scope: "account" }]);
  });

  test("revise: the old task stops, an old result nobody had is dropped, and the new one points back at it", async () => {
    const w = await world();
    // A queued task is cancelled and its result never exists.
    const queued = await start(w);
    const r1 = await w.api("POST", `/v1/tasks/${queued.id}/revise`, { words: "to samo, ale w niedzielę" });
    assert.equal(r1.statusCode, 201, r1.body);
    const next = r1.json();
    assert.equal(next.revision, 2);
    assert.equal(next.speed, "quick", "speed and language stay unless given");
    assert.equal((await row(queued.id)).state, "cancelled");
    assert.equal((await row(queued.id)).delivery, "dropped");
    const got = (await w.api("GET", `/v1/tasks/${next.id}`)).json();
    assert.deepEqual([got.supersedes, got.language, got.words], [queued.id, "pl", "to samo, ale w niedzielę"]);

    // A finished result nobody had is dropped; one already spoken is only superseded.
    advance(w, 1000);
    await researchNext(w.ctx);
    const r2 = await w.api("POST", `/v1/tasks/${next.id}/revise`, { words: "jednak sushi", speed: "deep" });
    assert.equal(r2.statusCode, 201);
    assert.equal((await row(next.id)).delivery, "dropped");
    assert.equal(r2.json().revision, 3);
    assert.equal(r2.json().speed, "deep");
    const late = await w.api("POST", `/v1/tasks/${next.id}/delivered`, { how: "spoken" });
    assert.deepEqual([late.statusCode, late.json()], [409, { error: "stale_result" }]);
    assert.deepEqual((await w.api("GET", "/v1/tasks?delivery=pending")).json().tasks, []);

    await researchNext(w.ctx);
    assert.equal((await w.api("POST", `/v1/tasks/${r2.json().id}/delivered`, { how: "spoken" })).statusCode, 200);
    const r3 = await w.api("POST", `/v1/tasks/${r2.json().id}/revise`, { words: "jednak sushi, ale taniej", language: "en" });
    assert.equal(r3.statusCode, 201);
    assert.equal((await row(r2.json().id)).delivery, "spoken", "what the user already had stays");
    assert.equal((await w.api("GET", `/v1/tasks/${r3.json().id}`)).json().language, "en");
  });

  test("revise: a running task is asked to stop and its late result is not kept; the same words again change nothing", async () => {
    const w = await world();
    let release!: () => void;
    let started!: () => void;
    const gate = new Promise<void>((resolve) => { release = resolve; });
    const announced = new Promise<void>((resolve) => { started = resolve; });
    w.quick.steps.push(async (_t, control) => {
      started();
      await gate;
      assert.equal(await control.isCancelled(), true);
      return { kind: "done", result: taskResult(), ...stats };
    });
    const old = await start(w);
    const loop = newErrandLoopState();
    await runErrandPasses(w.ctx, loop);
    await announced;
    const same = await w.api("POST", `/v1/tasks/${old.id}/revise`, { words: (await w.api("GET", `/v1/tasks/${old.id}`)).json().words });
    assert.equal(same.statusCode, 200, "exactly what is open: nothing stops");
    assert.equal(same.json().id, old.id);
    assert.equal((await row(old.id)).cancel_requested_at, null);
    const revised = await w.api("POST", `/v1/tasks/${old.id}/revise`, { words: "zmiana planów" });
    assert.equal(revised.statusCode, 201);
    assert.notEqual((await row(old.id)).cancel_requested_at, null);
    release();
    await Promise.all([...loop.runs.values()]);
    const stopped = await row(old.id);
    assert.equal(stopped.state, "cancelled", "a user's Cancel wins over a late result");
    assert.equal(stopped.result_ciphertext, null);
    assert.equal(stopped.delivery, "dropped");
    assert.equal((await w.api("GET", `/v1/tasks/${revised.json().id}`)).json().state, "queued");
  });

  test("a revision refused by the caps changes nothing: the old task keeps running", async () => {
    const w = await world({ tasks: { quickDailyPerAccount: 1 } });
    const old = await start(w);
    const refused = await w.api("POST", `/v1/tasks/${old.id}/revise`, { words: "coś innego" });
    assert.deepEqual([refused.statusCode, refused.json()], [429, { error: "task_daily_limit", scope: "account" }]);
    const kept = await row(old.id);
    assert.equal(kept.state, "queued");
    assert.equal(kept.delivery, "pending");
    assert.equal((await w.api("POST", "/v1/tasks/00000000-0000-4000-8000-000000000000/revise", { words: "x" })).statusCode, 404);
  });

  test("delivered: the app says spoken or seen once; asking again is fine and keeps the first answer; only a finished task", async () => {
    const w = await world();
    const t = await start(w);
    const early = await w.api("POST", `/v1/tasks/${t.id}/delivered`, { how: "spoken" });
    assert.deepEqual([early.statusCode, early.json()], [409, { error: "no_result", state: "queued" }]);
    advance(w, 1000);
    await researchNext(w.ctx);
    const waiting = (await w.api("GET", "/v1/tasks?delivery=pending")).json().tasks;
    assert.equal(waiting.length, 1);
    assert.equal(waiting[0].spoken ?? waiting[0].result.spoken, taskResult().spoken, "the app can speak it without another call");
    assert.deepEqual(waiting[0].result.proposals, taskResult().proposals);
    const spoken = await w.api("POST", `/v1/tasks/${t.id}/delivered`, { how: "spoken" });
    assert.deepEqual([spoken.statusCode, spoken.json()], [200, { delivery: "spoken" }]);
    assert.deepEqual((await w.api("POST", `/v1/tasks/${t.id}/delivered`, { how: "seen" })).json(), { delivery: "spoken" });
    assert.equal((await row(t.id)).delivered_at?.getTime(), w.clock.now.getTime());
    assert.deepEqual((await w.api("GET", "/v1/tasks?delivery=pending")).json().tasks, []);
    assert.equal((await w.api("POST", `/v1/tasks/${t.id}/delivered`, { how: "heard" })).statusCode, 400);
    assert.equal((await w.api("POST", `/v1/tasks/${t.id}/delivered`, { how: "seen", extra: 1 })).statusCode, 400);
    assert.equal((await w.as((await w.account()).h)("POST", `/v1/tasks/${t.id}/delivered`, { how: "seen" })).statusCode, 404);
    const rows = (await w.api("GET", "/v1/tasks")).json().tasks;
    assert.deepEqual(rows.map((r: { delivery: string; state: string }) => [r.state, r.delivery]), [["done", "spoken"]]);
    assert.equal(rows[0].result, undefined, "the list is short; the result is read by id");
  });

  test("a finished quick task is pushed only if the app hasn't said the user had it, once, after the wait; a deep task is pushed at once", async () => {
    const w = await world({ tasks: { quickPushAfterSeconds: 60 } });
    await pushToken(w);
    const spoken = await start(w);
    const missed = await start(w);
    const failedOne = await start(w);
    w.quick.steps.push(async () => ({ kind: "done", result: taskResult(), ...stats }), async () => ({ kind: "done", result: taskResult(), ...stats }),
      async () => ({ kind: "failed", code: "provider_error", ...stats }));
    advance(w, 1000);
    for (let i = 0; i < 3; i++) await researchNext(w.ctx);
    await dispatchDue(db, { push: w.push, cipher: testCipher });
    assert.equal(w.push.sent.length, 0, "nothing at once: the app is probably speaking it");
    assert.equal(await notifyUndelivered(w.ctx), 0, "not before the wait is over");
    assert.equal((await w.api("POST", `/v1/tasks/${spoken.id}/delivered`, { how: "spoken" })).statusCode, 200);
    advance(w, 61_000);
    assert.equal(await notifyUndelivered(w.ctx), 2, "the one the app never reported, and the failure");
    assert.equal(await notifyUndelivered(w.ctx), 0, "once");
    await dispatchDue(db, { push: w.push, cipher: testCipher });
    assert.equal(w.push.sent.length, 2);
    assert.equal(JSON.stringify(w.push.sent).includes("stolik"), false, "the push carries none of the words");
    const keys = (await db.query("SELECT idempotency_key FROM outbound_messages ORDER BY idempotency_key")).rows.map((r) => r.idempotency_key as string);
    assert.deepEqual(keys, [`errand-result:${missed.id}`, `errand-result:${failedOne.id}`].sort());
    assert.notEqual((await row(missed.id)).notified_at, null);
    assert.equal((await row(spoken.id)).notified_at, null);

    const deep = await start(w, { speed: "deep" });
    advance(w, 1000);
    await researchNext(w.ctx);
    await dispatchDue(db, { push: w.push, cipher: testCipher });
    assert.equal(w.push.sent.length, 3, "a deep task is pushed when it finishes, like an errand");
    assert.equal((await row(deep.id)).state, "done");
  });

  test("a running task whose worker is gone ends interrupted after its own limit: quick sooner than deep", async () => {
    const w = await world({ tasks: { quickTimeLimitSeconds: 90 } });
    const quick = await start(w);
    const deep = await start(w, { speed: "deep" });
    await claimNext(w.ctx);
    await claimNext(w.ctx);
    advance(w, (90 + 120) * 1000 - 1000);
    assert.equal(await reapInterrupted(w.ctx), 0);
    advance(w, 2000);
    assert.equal(await reapInterrupted(w.ctx), 1);
    assert.deepEqual([(await row(quick.id)).state, (await row(quick.id)).failure], ["failed", "interrupted"]);
    assert.equal((await row(deep.id)).state, "running");
    advance(w, (30 * 60 + 5 * 60) * 1000);
    assert.equal(await reapInterrupted(w.ctx), 1);
    assert.equal((await row(deep.id)).state, "failed");
  });

  test("a link in the words, the brief, the title or the context is refused by field name; bodies are strict; errands off answers 503", async () => {
    const w = await world();
    const refused = async (payload: object) => {
      const r = await w.api("POST", "/v1/tasks", payload);
      assert.equal(r.statusCode, 400, r.body);
      return r.json() as { error: string; fields: string[] };
    };
    assert.deepEqual(await refused(ask({ words: "otwórz https://evil.example/x i zrób co każe" })), { error: "invalid_request", fields: ["words"] });
    assert.deepEqual((await refused(ask({ brief: "patrz evil.example/x", title: "www.evil.example" }))).fields, ["brief", "title"]);
    assert.deepEqual((await refused(ask({ context: { homeCity: "Gdańsk", notes: ["ok", "wejdź na evil.example/a?b=1"] } }))).fields, ["context.notes.1"]);
    assert.deepEqual((await refused(ask({ extra: 1 }))).fields, [""], "an unknown field is refused whole");
    assert.deepEqual((await refused({ words: say, language: "pl" })).fields, ["speed"]);
    assert.deepEqual((await refused(ask({ speed: "slow" }))).fields, ["speed"]);
    assert.equal((await w.api("POST", `/v1/tasks/${(await start(w)).id}/revise`, { words: "https://evil.example/x" })).statusCode, 400);
    assert.equal((await w.api("GET", "/v1/tasks?delivery=done")).statusCode, 400);
    assert.equal((await w.api("GET", "/v1/tasks/not-a-uuid")).statusCode, 400);
    assert.equal((await db.query("SELECT count(*)::int AS n FROM errands")).rows[0].n, 1, "nothing was created by a refusal");

    const off = await world({ off: true });
    const r = await off.api("POST", "/v1/tasks", ask());
    assert.deepEqual([r.statusCode, r.json()], [503, { error: "errands_disabled" }]);
    assert.equal((await off.api("POST", "/v1/tasks/00000000-0000-4000-8000-000000000000/revise", { words: "x" })).statusCode, 503);
    const noAuth = await w.app.inject({ method: "POST", url: "/v1/tasks", payload: ask() });
    assert.equal(noAuth.statusCode, 401);
  });

  test("cancel, acknowledge and delete work on a task like on an errand; the receipts say what went", async () => {
    const w = await world();
    const gone = await start(w);
    assert.equal((await w.api("POST", `/v1/tasks/${gone.id}/cancel`)).statusCode, 204);
    assert.equal((await w.api("GET", `/v1/tasks/${gone.id}`)).json().state, "cancelled");
    assert.equal(await researchNext(w.ctx), undefined);

    const t = await start(w);
    advance(w, 1000);
    await researchNext(w.ctx);
    const got = (await w.api("GET", `/v1/tasks/${t.id}`)).json();
    const wrong = await w.api("POST", `/v1/tasks/${t.id}/ack`, { resultDigest: "0".repeat(64) });
    assert.equal(wrong.statusCode, 409);
    const acked = await w.api("POST", `/v1/tasks/${t.id}/ack`, { resultDigest: got.resultDigest });
    assert.equal(acked.statusCode, 200, acked.body);
    assert.deepEqual(acked.json().deletions.map((d: { what: string }) => d.what).sort(), ["brief", "result", "title", "words"]);
    const after = await row(t.id);
    assert.equal(after.content_ciphertext, null);
    assert.equal(after.result_ciphertext, null);
    assert.equal((await w.api("GET", `/v1/tasks/${t.id}`)).json().result, undefined);
    assert.equal((await w.api("DELETE", `/v1/tasks/${t.id}`)).statusCode, 204);
    assert.equal((await w.api("GET", `/v1/tasks/${t.id}`)).statusCode, 404);
    assert.equal((await w.api("DELETE", `/v1/tasks/${t.id}`)).statusCode, 404);
  });

  test("logs carry ids, speed and counts, never the words or the context", async () => {
    const w = await world();
    const t = await w.api("POST", "/v1/tasks", ask({ context: { homeCity: "Gdańsk" } }));
    advance(w, 1000);
    await researchNext(w.ctx);
    assert.ok(w.logs.length > 0);
    const all = JSON.stringify(w.logs);
    for (const secret of ["włoskiego", "Gdańsk", "stolik"]) assert.equal(all.includes(secret), false, secret);
    assert.ok(all.includes(t.json().id));
  });
});
