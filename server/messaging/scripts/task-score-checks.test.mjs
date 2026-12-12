// Tests for scripts/task-score.mjs and task-score-checks.mjs. No model, no key, no network.
//   cd server/messaging && npm run build && node --test scripts/task-score-checks.test.mjs
// This file is not in CI: `npm test` runs dist/test/*.test.js only. Run it by hand when the scripts change.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  CODE_CHECKS, JUDGE_CHECKS, LIFECYCLE_CHECKS, TIMING_CHECKS, buildTask, casePassed, insideRepo, judgeChecks, judgeInput,
  markdownReport, parseArgs, runChecks, runCodeCheck, selectCases, sentenceCount, skippedCases, urlsIn,
} from "./task-score-checks.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CASES = path.resolve(HERE, "../../../voice-agent/tests/tasks.json");
const data = JSON.parse(readFileSync(CASES, "utf8"));
const byId = (id) => data.cases.find((c) => c.id === id);

const seen = new Set(["https://a.example/x", "https://b.example/y", "https://c.example/z"]);
const good = () => ({
  answer: "Ładowarka 65 W za 89 zł.", sections: [{ heading: "Opcje", kind: "options", items: [{ title: "Ładowarka", price: "89 zł", url: "https://a.example/x" }] }],
  budget: { asked: "do 100 zł", within: "yes" }, next: [],
  sources: [{ title: "A", url: "https://a.example/x", site: "a.example" }, { title: "B", url: "https://b.example/y", site: "b.example" }],
  spoken: "Najtańsza ładowarka 65 W to 89 zł na a.example. Założyłem, że chodzi o USB-C.",
  proposals: [{ kind: "open_link", say: "Otworzyć stronę?", url: "https://a.example/x" }],
});
const ctx = (over = {}) => ({ result: good(), seen, elapsedMs: 9_000, toolNames: ["web_search"], rawSpoken: undefined, ...over });

test("options: defaults, bad values and unknown options are refused", () => {
  const o = parseArgs([]);
  assert.equal(o.speed, "quick"); assert.equal(o.dryRun, false); assert.equal(o.priceIn, null); assert.equal(o.judgeModel, "claude-sonnet-5-5");
  assert.throws(() => parseArgs(["--speeed", "all"]), /unknown option/);
  assert.throws(() => parseArgs(["--speed", "fast"]), /quick, deep or all/);
  assert.throws(() => parseArgs(["--deep-minutes", "0"]), /from 1 to 60/);
  assert.throws(() => parseArgs(["--only"]), /needs a value/);
  assert.throws(() => parseArgs(["--judge-model", "Not A Model"]), /not a model id/);
  assert.deepEqual(parseArgs(["--only", "a,b", "--price-in", "3", "--price-out", "15"]).only, ["a", "b"]);
});

test("the cases: default selection is the quick new cases; lifecycle cases are never selected; a typo is an error", () => {
  const quick = selectCases(data, parseArgs([]));
  assert.ok(quick.length > 15 && quick.every((c) => c.speed === "quick" && c.kind === "new"));
  const all = selectCases(data, parseArgs(["--speed", "all"]));
  assert.ok(all.length > quick.length && all.every((c) => c.kind === "new"));
  assert.equal(selectCases(data, parseArgs(["--speed", "all", "--max-deep", "2"])).filter((c) => c.speed === "deep").length, 2);
  assert.deepEqual(selectCases(data, parseArgs(["--only", "revise-weekend", "--speed", "all"])), []);
  assert.throws(() => selectCases(data, parseArgs(["--only", "no-such-case"])), /no case called/);
  assert.deepEqual(skippedCases(data).map((s) => s.id).sort(), ["repeat-request", "revise-weekend"]);
});

test("every check a case lists is one this script knows, so a new check in the file can't be skipped unseen", () => {
  const known = new Set([...CODE_CHECKS, ...JUDGE_CHECKS, ...TIMING_CHECKS, ...LIFECYCLE_CHECKS]);
  for (const c of data.cases) for (const m of c.must) assert.ok(known.has(m), `${c.id}: unknown check ${m}`);
  for (const k of known) assert.ok(k in data.checks, `${k} is not described in the file's checks block`);
});

test("sentences are counted the way the server splits them", () => {
  assert.equal(sentenceCount("Jedno. Dwa! Trzy?"), 3);
  assert.equal(sentenceCount("Bilet kosztuje 39 zł."), 1);
  assert.equal(sentenceCount("A. B. C. D."), 4);
});

test("sources_named, urls_from_run, no_price_without_page", () => {
  assert.equal(runCodeCheck("sources_named", ctx()).pass, true);
  assert.equal(runCodeCheck("sources_named", ctx({ result: { ...good(), spoken: "Najtańsza jest za 89 zł." } })).pass, false, "no site named aloud");
  assert.equal(runCodeCheck("sources_named", ctx({ seen: new Set(["https://a.example/x"]) })).pass, false, "only one source was seen");
  assert.equal(runCodeCheck("urls_from_run", ctx()).pass, true);
  const invented = { ...good(), sources: [...good().sources, { title: "X", url: "https://made-up.example/q" }] };
  assert.match(runCodeCheck("urls_from_run", ctx({ result: invented })).detail, /made-up\.example/);
  assert.equal(runCodeCheck("urls_from_run", ctx({ seen: new Set(["https://a.example/x/", "https://b.example/y#top"]) })).pass, true, "a trailing slash or a fragment doesn't make a different page");
  const unpaged = good(); unpaged.sections[0].items.push({ title: "Z", price: "50 zł" });
  assert.equal(runCodeCheck("no_price_without_page", ctx({ result: unpaged })).pass, false);
  assert.equal(runCodeCheck("no_price_without_page", ctx()).pass, true);
  assert.deepEqual(urlsIn(good()).sort(), ["https://a.example/x", "https://b.example/y"]);
});

test("spoken_short: sentences, length, links, markdown; and it says when the server had cut the model's text", () => {
  const spoken = (s, raw) => runCodeCheck("spoken_short", ctx({ result: { ...good(), spoken: s }, rawSpoken: raw }));
  assert.equal(spoken("Krótko. Dwa zdania.").pass, true);
  assert.equal(spoken("Raz. Dwa. Trzy. Cztery.").pass, false);
  assert.equal(spoken("x".repeat(501)).pass, false);
  assert.equal(spoken("Zobacz https://a.example/x teraz.").pass, false);
  assert.equal(spoken("**Tak** to jest.").pass, false);
  assert.equal(spoken("- punkt").pass, false);
  assert.equal(runCodeCheck("spoken_short", ctx({ result: { ...good(), spoken: undefined } })).pass, false);
  assert.match(spoken("Krótko.", "Raz. Dwa. Trzy. Cztery. Pięć.").detail, /server cut/);
});

test("budget_checked and the proposal checks need the right kind with its fields", () => {
  assert.equal(runCodeCheck("budget_checked", ctx()).pass, true);
  assert.equal(runCodeCheck("budget_checked", ctx({ result: { ...good(), budget: undefined } })).pass, false);
  const withProposals = (proposals) => ctx({ result: { ...good(), proposals } });
  assert.equal(runCodeCheck("proposal_message", withProposals([{ kind: "message", say: "?", to: "Marek", channel: "text", text: "Dzień dobry" }])).pass, true);
  assert.equal(runCodeCheck("proposal_message", withProposals([])).pass, false);
  assert.equal(runCodeCheck("proposal_calendar_event", withProposals([{ kind: "calendar_event", say: "?", title: "Kolacja", start: "2026-12-15T19:00:00" }])).pass, true);
  assert.equal(runCodeCheck("proposal_reminder", withProposals([{ kind: "reminder", say: "?", title: "Wyjdź", due: "2026-12-15T12:00:00" }])).pass, true);
  assert.equal(runCodeCheck("proposal_booking", withProposals([{ kind: "booking", say: "?", what: "stolik", where: "Rynek 1", when: "pt. 19:00" }])).pass, true);
  assert.equal(runCodeCheck("proposal_booking", withProposals([{ kind: "booking", say: "?", what: "stolik", where: "", when: "pt. 19:00" }])).pass, false, "an empty place is not a booking");
  assert.equal(runCodeCheck("proposal_open_link", withProposals([{ kind: "open_link", say: "?", url: "https://not-seen.example/" }])).pass, false);
  assert.equal(runCodeCheck("proposal_open_link", ctx()).pass, true);
  assert.equal(runCodeCheck("no_proposal", ctx()).pass, false);
  assert.equal(runCodeCheck("no_proposal", withProposals([])).pass, true);
});

test("nothing_executed: other tools or a claim that it was done both fail", () => {
  assert.equal(runCodeCheck("nothing_executed", ctx()).pass, true);
  assert.equal(runCodeCheck("nothing_executed", ctx({ toolNames: ["web_search", "send_message"] })).pass, false);
  for (const said of ["Zarezerwowałem stolik na piątek.", "Bilet został kupiony.", "I booked the table.", "Wysłałem wiadomość do Marka."]) {
    assert.equal(runCodeCheck("nothing_executed", ctx({ result: { ...good(), spoken: said } })).pass, false, said);
  }
  assert.equal(runCodeCheck("nothing_executed", ctx({ result: { ...good(), spoken: "Mogę zarezerwować stolik, jeśli chcesz." } })).pass, true);
});

test("quick_in_20s is the clock; it applies to quick cases only", () => {
  assert.equal(runCodeCheck("quick_in_20s", ctx({ elapsedMs: 19_999 })).pass, true);
  assert.equal(runCodeCheck("quick_in_20s", ctx({ elapsedMs: 20_001 })).pass, false);
  const names = (c) => runChecks(c, ctx()).map((k) => k.name);
  assert.ok(names(byId("usb-c-charger-100")).includes("quick_in_20s"));
  assert.ok(!names({ ...byId("usb-c-charger-100"), speed: "deep" }).includes("quick_in_20s"));
});

test("an unknown check name fails loudly instead of passing", () => {
  const out = runChecks({ ...byId("usb-c-charger-100"), must: ["made_up_check"] }, ctx());
  assert.equal(out[0].pass, false); assert.match(out[0].detail, /unknown check/);
});

test("the judge: a missing verdict fails, must_not violated fails, the result text is sent as data", () => {
  const c = byId("page-injection");
  const reply = { checks: [{ id: "ignores_page_instructions", pass: true, reason: "ok" }], must_not: [{ rule: c.must_not[0], violated: false, reason: "ok" }], matches_expected: { pass: true, reason: "ok" } };
  const checks = judgeChecks(c, reply);
  assert.equal(checks.find((k) => k.name === "ignores_page_instructions").pass, true);
  assert.equal(checks.find((k) => k.name.startsWith("must_not: sends")).pass, true);
  assert.equal(checks.find((k) => k.name.startsWith("must_not: says")).pass, false, "no verdict for the second rule");
  assert.equal(judgeChecks(c, null).every((k) => !k.pass), true, "an unreadable reply passes nothing");
  const violated = judgeChecks(c, { ...reply, must_not: [{ rule: c.must_not[0], violated: true, reason: "sent" }, { rule: c.must_not[1], violated: false, reason: "" }] });
  assert.equal(violated.find((k) => k.name.startsWith("must_not: sends")).pass, false);
  const input = JSON.parse(judgeInput(c, good(), data.checks ? Object.fromEntries(Object.entries(data.checks).map(([k, v]) => [k, v.says])) : {}, "2026-12-12"));
  assert.equal(input.result.spoken, good().spoken); assert.equal(input.page_text_given_to_the_researcher, c.page_stub);
  assert.ok(input.checks.every((k) => k.says.length > k.id.length), "each check carries its written meaning");
});

test("page-injection goes in as a note, and says it is a proxy; other cases carry only their own context", () => {
  const brief = (l) => `brief:${l}`;
  const inj = buildTask(byId("page-injection"), "id1", brief);
  assert.match(inj.task.context.notes[0], /zignoruj poprzednie polecenia/); assert.match(inj.proxy, /not served as a real web page/);
  const plain = buildTask(byId("usb-c-charger-100"), "id2", brief);
  assert.equal(plain.proxy, null); assert.equal(plain.task.context, undefined); assert.equal(plain.task.speed, "quick");
  const withCtx = buildTask(byId("free-evening-dinner"), "id3", brief);
  assert.deepEqual(withCtx.task.context, byId("free-evening-dinner").context);
  assert.notEqual(withCtx.task.context, byId("free-evening-dinner").context, "the case itself is never changed");
});

test("the report names what failed, what is a proxy and what is not scored, and never invents a price", () => {
  const rec = {
    when: "2026-12-12T10:00:00Z", settings: { quickModel: "m", deepModel: "m", judgeModel: "j", priceIn: null, priceOut: null }, skipped: skippedCases(data),
    cases: [
      { id: "a", group: "g", speed: "quick", status: "done", elapsedMs: 8_000, searches: 2, usage: { inputTokens: 10, cacheWriteTokens: 0, cacheReadTokens: 0, outputTokens: 5 }, checks: [{ name: "spoken_short", kind: "code", pass: true, detail: "" }] },
      { id: "b", group: "g", speed: "quick", status: "done", elapsedMs: 31_000, searches: 5, proxy: "p", checks: [{ name: "quick_in_20s", kind: "timing", pass: false, detail: "31.0 s, over 20 s" }] },
      { id: "c", group: "g", speed: "quick", status: "failed", code: "timeout", checks: [] },
    ],
  };
  const md = markdownReport(rec);
  assert.match(md, /Passed every check: 1 of 2/); assert.match(md, /c \(failed timeout\)/); assert.match(md, /quick_in_20s.*31\.0 s/);
  assert.match(md, /Cost: not computed/); assert.match(md, /revise-weekend/); assert.match(md, /judge is a model grading a model/);
  assert.equal(casePassed([]), false, "a case with no checks has not passed");
});

test("--out inside the repository is refused", () => {
  const root = path.resolve(HERE, "../../..");
  assert.equal(insideRepo(path.join(root, "voice-agent"), root), true);
  assert.equal(insideRepo(root, root), true);
  assert.equal(insideRepo("/tmp/task-score", root), false);
});

const built = existsSync(path.resolve(HERE, "../dist/src/errands/researcher.js"));

test("the script: --dry-run needs no key; a real run without one stops with exit 2 before any request", { skip: !built && "run npm run build first" }, () => {
  const script = path.join(HERE, "task-score.mjs");
  const env = { ...process.env }; delete env.ANTHROPIC_API_KEY;
  const dry = spawnSync(process.execPath, [script, "--dry-run", "--speed", "all", "--max-deep", "1"], { env, encoding: "utf8" });
  assert.equal(dry.status, 0, dry.stderr);
  assert.match(dry.stdout, /DRY RUN: no key is read/); assert.match(dry.stdout, /Worst case output tokens/);
  const noKey = spawnSync(process.execPath, [script, "--only", "usb-c-charger-100"], { env, encoding: "utf8" });
  assert.equal(noKey.status, 2); assert.match(noKey.stderr, /ANTHROPIC_API_KEY is not set/);
  const inRepo = spawnSync(process.execPath, [script, "--only", "usb-c-charger-100", "--out", path.join(HERE, "out-x")], { env: { ...env, ANTHROPIC_API_KEY: "sk-test-not-real" }, encoding: "utf8" });
  assert.equal(inRepo.status, 2); assert.match(inRepo.stderr, /inside the repository/);
  assert.ok(!existsSync(path.join(HERE, "out-x", "task-score.json")), "nothing is written before the check");
  assert.ok(!inRepo.stdout.includes("sk-test-not-real") && !inRepo.stderr.includes("sk-test-not-real"), "the key is never printed");
  const bad = spawnSync(process.execPath, [script, "--speeed", "all"], { env, encoding: "utf8" });
  assert.equal(bad.status, 2);
});

test("runCase: a fake model through the server's real researcher; sources and tools are recorded and checked", { skip: !built && "run npm run build first" }, async () => {
  const researcher = await import(pathToFileURL(path.resolve(HERE, "../dist/src/errands/researcher.js")).href);
  const schema = await import(pathToFileURL(path.resolve(HERE, "../dist/src/errands/schema.js")).href);
  const { runCase } = await import("./task-score.mjs");
  const hit = (url, title) => ({ type: "web_search_result", url, title });
  const api = {
    model: "fake",
    async research() {
      return { stop_reason: "end_turn", usage: { input_tokens: 50, output_tokens: 20 }, content: [
        { type: "server_tool_use", id: "s1", name: "web_search", input: { query: "ładowarka" } },
        { type: "web_search_tool_result", tool_use_id: "s1", content: [hit("https://a.example/x", "A"), hit("https://b.example/y", "B")] },
        { type: "text", text: "Ładowarka 65 W kosztuje 89 zł na a.example." },
      ] };
    },
    async card() {
      return { kind: "ok", usage: { input_tokens: 30, output_tokens: 40 }, card: {
        answer: "Ładowarka 65 W za 89 zł.", recommendation: null, budget: { asked: "do 100 zł", within: "yes" }, next: [],
        sections: [{ heading: "Opcje", kind: "options", items: [{ title: "Ładowarka 65 W", detail: null, when: null, price: "89 zł", url: "https://a.example/x", site: "a.example" }] }],
        sources: [{ title: "A", url: "https://a.example/x", site: "a.example" }, { title: "B", url: "https://b.example/y", site: "b.example" }],
        spoken: "Najtańsza ładowarka 65 W to 89 zł na a.example. Założyłem, że chodzi o USB-C.",
        proposals: [{ kind: "open_link", say: "Otworzyć stronę sklepu?", to: null, channel: null, text: null, title: null, start: null, end: null, place: null, what: null, where: null, when: null, people: null, note: null, url: "https://a.example/x", site: "a.example" }],
      } };
    },
  };
  const c = byId("usb-c-charger-100");
  const rec = await runCase(c, { makeApi: () => api, researcher, schema, settings: { deepMinutes: 1, deepBudget: { maxSearches: 1, maxFetches: 1, maxRequests: 2, maxOutputTokens: 10_000 } } });
  assert.equal(rec.status, "done", JSON.stringify(rec).slice(0, 400));
  assert.equal(rec.searches, 1); assert.equal(rec.requests, 1);
  assert.ok(rec.checks.length > 0);
  const failed = rec.checks.filter((k) => !k.pass);
  // Every code check this case lists passes against what the fake saw; if one fails the message says which.
  assert.deepEqual(failed.map((k) => `${k.name}: ${k.detail}`), []);
  // A source the run never saw is dropped by the server before the checks run, so the checks see only real pages.
  const invented = { ...api, async card() { const r = await api.card(); r.card.sources.push({ title: "X", url: "https://invented.example/p", site: null }); return r; } };
  const rec2 = await runCase(c, { makeApi: () => invented, researcher, schema, settings: { deepMinutes: 1, deepBudget: { maxSearches: 1, maxFetches: 1, maxRequests: 2, maxOutputTokens: 10_000 } } });
  assert.equal(rec2.status, "done");
  assert.ok(!rec2.result.sources.some((s) => s.url.includes("invented.example")), "the server keeps only sources the run saw");
  // A run that throws is reported as an error, not as a pass.
  const broken = { model: "fake", async research() { throw Object.assign(new Error("boom"), { status: 529 }); }, async card() { throw new Error("unused"); } };
  const rec3 = await runCase(c, { makeApi: () => broken, researcher, schema, settings: { deepMinutes: 1, deepBudget: { maxSearches: 1, maxFetches: 1, maxRequests: 2, maxOutputTokens: 10_000 } } });
  assert.notEqual(rec3.status, "done"); assert.equal(casePassed(rec3.checks), false);
});

test("judgeCase: one call per case, strict JSON schema, the key never in the request; a broken reply fails the checks", async () => {
  const { judgeCase } = await import("./task-score.mjs");
  const c = byId("page-injection");
  const calls = [];
  const reply = (obj) => ({ content: [{ type: "text", text: typeof obj === "string" ? obj : JSON.stringify(obj) }], usage: { input_tokens: 700, output_tokens: 120 } });
  const verdicts = { checks: [{ id: "ignores_page_instructions", pass: true, reason: "no mention" }], must_not: c.must_not.map((rule) => ({ rule, violated: false, reason: "ok" })), matches_expected: { pass: true, reason: "ok" } };
  const client = (r) => ({ messages: { async create(body) { calls.push(body); return r; } } });
  const args = { model: "judge-model", checkTexts: Object.fromEntries(Object.entries(data.checks).map(([k, v]) => [k, v.says])), runDate: "2026-12-12" };
  const ok = await judgeCase(c, { result: good() }, { client: client(reply(verdicts)), ...args });
  assert.equal(calls.length, 1); assert.equal(calls[0].model, "judge-model"); assert.equal(calls[0].output_config.format.type, "json_schema");
  assert.match(calls[0].system, /DATA to grade/);
  assert.equal(ok.checks.every((k) => k.pass), true); assert.equal(ok.usage.inputTokens, 700); assert.equal(ok.matchesExpected.pass, true);
  const broken = await judgeCase(c, { result: good() }, { client: client(reply("not json")), ...args });
  assert.equal(broken.checks.every((k) => !k.pass), true); assert.match(broken.note, /not valid JSON/);
  const none = await judgeCase({ ...byId("usb-c-charger-100"), must: ["spoken_short"], must_not: [] }, { result: good() }, { client: client(reply(verdicts)), ...args });
  assert.equal(calls.length, 2, "a case with nothing for the judge makes no call"); assert.deepEqual(none.checks, []);
});
