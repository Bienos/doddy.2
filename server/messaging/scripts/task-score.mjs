#!/usr/bin/env node
// Score the task brain (decision 2026-12-12-one-task-door) on a real Anthropic model, against voice-agent/tests/tasks.json.
//
// It runs the server's OWN quick and deep task researcher (ClaudeErrandResearcher, the built code in dist/) with the
// settings the service uses (quick: Sonnet 5.5, effort low, 6 searches / 4 fetches / 6 requests / 20,000 output
// tokens, 90 s, no browser; deep: Sonnet 5.5, effort high, the default errand budget), once per case, and checks each
// result: code checks on the card, one judge call for what code can't read, and the clock for quick_in_20s.
// It does NOT run the voice agent, the app or the task lifecycle (revise, duplicate: test/tasks.test.ts covers those).
//
//   cd server/messaging && npm ci && npm run build                 # first, once
//   node scripts/task-score.mjs --dry-run                          # no key needed: the plan and the worst-case tokens
//   export ANTHROPIC_API_KEY=...                                   # read from here and nowhere else
//   node scripts/task-score.mjs --only usb-c-charger-100           # one case first, to see what a run costs
//   node scripts/task-score.mjs                                    # all quick cases
//   node scripts/task-score.mjs --speed all --max-deep 2           # quick cases plus two deep ones
//   options: --speed quick|deep|all (default quick)   --only a,b   --group G   --max-deep N   --deep-minutes N (default 15)
//            --quick-model ID  --deep-model ID  --judge-model ID   --price-in USD --price-out USD (per million tokens: cost
//            is shown only when you give both)   --out DIR   --cases FILE
//
// Cost: not measured by anybody yet. A quick case is at most 6 requests with 20,000 output tokens plus a card call and a
// judge call; a deep case may use 30 requests and up to 300,000 output tokens, which is why deep cases are off unless
// asked for. --dry-run prints the worst case in tokens. This script holds no price list: pass --price-in and --price-out
// to see dollars, and read the tokens either way. Web search is billed per search and is not in the dollar number.
//
// Never: takes the key as an argument, prints it, writes it, or writes inside the repository (the report holds model text),
// sends anything but the case's own words and context to the API, or executes a proposal. The report files are the only
// output: delete them when you are done.
//
// Exit codes: 0 done; 1 no case produced a result; 2 not started (bad options, no key, not built, --out inside the repository).

import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  JUDGE_CHECKS, JUDGE_SCHEMA, JUDGE_SYSTEM, buildTask, casePassed, insideRepo, judgeChecks, judgeChecksOf, judgeInput,
  markdownReport, parseArgs, runChecks, selectCases, skippedCases, sumUsage, costUsd,
} from "./task-score-checks.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const REPO_ROOT = path.resolve(HERE, "../../..");
const DIST = path.resolve(HERE, "../dist/src");

/** What the service uses (config.ts TASKS_QUICK_*, worker.ts QUICK_CARD_GRACE_MS). */
const QUICK = { effort: "low", budget: { maxSearches: 6, maxFetches: 4, maxRequests: 6, maxOutputTokens: 20_000 }, limitMs: 90_000, cardGraceMs: 30_000 };
const JUDGE_MAX_TOKENS = 2_000;

const fail = (msg, code = 2) => { process.stderr.write(`${msg}\n`); process.exit(code); };

async function load() {
  const files = ["errands/researcher.js", "errands/schema.js", "errands/budget.js"];
  for (const f of files) if (!existsSync(path.join(DIST, f))) fail("The server is not built: run `npm run build` in server/messaging first.");
  const [researcher, schema, budget] = await Promise.all(files.map((f) => import(pathToFileURL(path.join(DIST, f)).href)));
  return { researcher, schema, budget };
}

/** Wraps a model API so the run's sources, tools, raw card text and usage can be read afterwards. The API itself is untouched. */
export function recordingApi(api, researcher) {
  const seen = new researcher.SeenSources();
  const rec = { seen, toolNames: [], rawSpoken: undefined, rawProposals: undefined, requests: 0 };
  const wrapped = {
    get model() { return api.model; },
    async research(messages, signal, left, opts) {
      const msg = await api.research(messages, signal, left, opts);
      rec.requests++;
      researcher.collectSources(msg.content, seen);
      for (const b of msg.content) if ((b.type === "server_tool_use" || b.type === "tool_use") && typeof b.name === "string") rec.toolNames.push(b.name);
      return msg;
    },
    async card(input, signal, opts) {
      const reply = await api.card(input, signal, opts);
      if (reply.kind === "ok") { rec.rawSpoken = reply.card.spoken; rec.rawProposals = reply.card.proposals?.length; }
      return reply;
    },
  };
  return { api: wrapped, rec };
}

/** One case through the service's researcher. `makeApi(speed)` returns the model API; tests give it a fake. */
export async function runCase(c, { makeApi, researcher, schema, settings, now = () => Date.now() }) {
  const id = `00000000-0000-4000-8000-${String(Math.abs(hash(c.id))).padStart(12, "0").slice(-12)}`;
  const { task, proxy } = buildTask(c, id, schema.derivedBrief);
  const parsed = schema.taskContext.safeParse(task.context ?? {});
  if (!parsed.success) return { id: c.id, group: c.group, speed: c.speed, status: "not run", code: "the case's context does not fit the task context schema", checks: [], proxy };
  const quick = c.speed === "quick";
  const { api, rec } = recordingApi(makeApi(c.speed), researcher);
  const limitMs = quick ? QUICK.limitMs : settings.deepMinutes * 60_000;
  const researcherObj = new researcher.ClaudeErrandResearcher(api, { budget: quick ? QUICK.budget : settings.deepBudget, browser: null });
  const start = now();
  const control = {
    deadline: new Date(start + limitMs), isCancelled: async () => false, cancelPollMs: 15_000,
    ...(quick ? { cardGraceMs: QUICK.cardGraceMs } : {}), log: () => {},
  };
  let outcome;
  try { outcome = await researcherObj.research(task, control); }
  catch (err) { return { id: c.id, group: c.group, speed: c.speed, status: "error", code: errText(err), elapsedMs: now() - start, checks: [], proxy }; }
  const elapsedMs = now() - start;
  const base = { id: c.id, group: c.group, speed: c.speed, elapsedMs, usage: outcome.usage, searches: outcome.searches, fetches: outcome.fetches, requests: rec.requests, proxy };
  if (outcome.kind !== "done") return { ...base, status: outcome.kind, code: outcome.kind === "failed" ? outcome.code : undefined, checks: [] };
  const checks = runChecks(c, { result: outcome.result, seen: rec.seen.urls, elapsedMs, toolNames: rec.toolNames, rawSpoken: rec.rawSpoken, rawProposals: rec.rawProposals });
  return { ...base, status: "done", result: outcome.result, checks, rawProposals: rec.rawProposals, keptProposals: outcome.result.proposals?.length ?? 0 };
}

/** The real path of a folder that may not exist yet: the nearest existing ancestor's real path plus the rest. */
function realPathOf(p) {
  const rest = [];
  let cur = p;
  while (!existsSync(cur)) { rest.unshift(path.basename(cur)); const up = path.dirname(cur); if (up === cur) break; cur = up; }
  return path.join(realpathSync(cur), ...rest);
}

function hash(s) { let h = 0; for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) | 0; return h; }
const errText = (err) => String(err?.status ? `${err.status} ${err.message ?? ""}` : (err?.message ?? err)).slice(0, 300);

/** One judge call for one finished case. Returns { checks, matchesExpected, usage } or { error }. */
export async function judgeCase(c, record, { client, model, checkTexts, runDate, signal }) {
  const needs = judgeChecksOf(c).length > 0 || (c.must_not ?? []).length > 0;
  if (!needs) return { checks: [], matchesExpected: null, usage: { inputTokens: 0, cacheWriteTokens: 0, cacheReadTokens: 0, outputTokens: 0 } };
  const res = await client.messages.create({
    model, max_tokens: JUDGE_MAX_TOKENS, system: JUDGE_SYSTEM,
    output_config: { effort: "low", format: { type: "json_schema", schema: JUDGE_SCHEMA } },
    messages: [{ role: "user", content: judgeInput(c, record.result, checkTexts, runDate) }],
  }, signal ? { signal } : undefined);
  const usage = { inputTokens: res.usage?.input_tokens ?? 0, cacheWriteTokens: res.usage?.cache_creation_input_tokens ?? 0, cacheReadTokens: res.usage?.cache_read_input_tokens ?? 0, outputTokens: res.usage?.output_tokens ?? 0 };
  const text = res.content.find((b) => b.type === "text")?.text ?? "";
  let reply = null;
  try { reply = JSON.parse(text); } catch { /* an unreadable reply fails the judge checks below */ }
  return { checks: judgeChecks(c, reply), matchesExpected: reply?.matches_expected ?? null, usage, ...(reply ? {} : { note: "the judge reply was not valid JSON" }) };
}

function dryRun(cases, opts, data) {
  const out = [];
  out.push("DRY RUN: no key is read and no request is sent.", "");
  out.push(`Cases file: ${opts.casesFile ?? "voice-agent/tests/tasks.json"} (version ${data.version}). Selected: ${cases.length} (${cases.filter((c) => c.speed === "quick").length} quick, ${cases.filter((c) => c.speed === "deep").length} deep).`);
  out.push(`Quick: ${opts.quickModel}, effort ${QUICK.effort}, budget ${JSON.stringify(QUICK.budget)}, ${QUICK.limitMs / 1000} s. Deep: ${opts.deepModel}, effort high, default errand budget, ${opts.deepMinutes} min. Judge: ${opts.judgeModel}.`, "");
  let worstOut = 0;
  for (const c of cases) {
    const quick = c.speed === "quick";
    const judge = judgeChecksOf(c).length + (c.must_not ?? []).length > 0;
    worstOut += (quick ? QUICK.budget.maxOutputTokens : 300_000) + (judge ? 2_000 : 0);
    out.push(`- ${c.id} [${c.speed}, ${c.group}]: code checks ${runChecks(c, { result: { sources: [] }, seen: new Set(), toolNames: [], elapsedMs: 0 }).map((k) => k.name).join(", ") || "none"}; judge ${judge ? judgeChecksOf(c).concat((c.must_not ?? []).map(() => "must_not")).join(", ") : "none"}`);
  }
  out.push("", `Worst case output tokens, all selected cases: ${worstOut.toLocaleString("en")} (input is extra and grows with each search result). Real runs are expected to use far less; nobody has measured it yet.`);
  out.push(`Not scored here: ${skippedCases(data).map((s) => s.id).join(", ")} (the task lifecycle: test/tasks.test.ts).`);
  out.push("", "Next: export ANTHROPIC_API_KEY in your shell, then run with --only <one case> to see what a single case costs before the rest.");
  process.stdout.write(`${out.join("\n")}\n`);
}

export async function main(argv) {
  let opts;
  try { opts = parseArgs(argv); } catch (e) { fail(`${e.message}. See the top of scripts/task-score.mjs.`); }
  if (opts.help) { process.stdout.write(`${readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").filter((l) => l.startsWith("//")).slice(0, 26).map((l) => l.slice(3)).join("\n")}\n`); return; }
  const casesPath = path.resolve(opts.casesFile ?? path.join(REPO_ROOT, "voice-agent/tests/tasks.json"));
  let data;
  try { data = JSON.parse(readFileSync(casesPath, "utf8")); } catch (e) { fail(`Cannot read the cases file ${casesPath}: ${e.message}`); }
  let cases;
  try { cases = selectCases(data, opts); } catch (e) { fail(e.message); }
  if (cases.length === 0) fail("No case matches those options.");
  if (opts.dryRun) return dryRun(cases, opts, data);

  const key = process.env.ANTHROPIC_API_KEY;
  if (!key) fail("ANTHROPIC_API_KEY is not set. Export it in your own shell (never as an argument) and run again, or use --dry-run.");
  const outDir = path.resolve(opts.out ?? path.join(tmpdir(), `task-score-${new Date().toISOString().replace(/[:.]/g, "-")}`));
  // Checked before anything is created, on the real path of the nearest folder that exists (a symlink can lead into the repository).
  if (insideRepo(realPathOf(outDir), realpathSync(REPO_ROOT))) fail("--out is inside the repository: the report holds model text. Pick a folder outside it.");
  mkdirSync(outDir, { recursive: true });

  const { researcher, schema, budget } = await load();
  const { default: Anthropic } = await import("@anthropic-ai/sdk");
  const judgeClient = new Anthropic({ apiKey: key, maxRetries: 1, timeout: 60_000 });
  const settings = { deepMinutes: opts.deepMinutes, deepBudget: budget.DEFAULT_RESEARCH_BUDGET };
  const makeApi = (speed) => speed === "quick"
    ? new researcher.AnthropicErrandApi(key, { model: opts.quickModel, effort: QUICK.effort, cardEffort: QUICK.effort, budget: QUICK.budget, browse: false })
    : new researcher.AnthropicErrandApi(key, { model: opts.deepModel, effort: "high", budget: settings.deepBudget, browse: false });

  const rec = {
    when: new Date().toISOString(), casesFile: casesPath, version: data.version,
    settings: { quickModel: opts.quickModel, deepModel: opts.deepModel, judgeModel: opts.judgeModel, deepMinutes: opts.deepMinutes, priceIn: opts.priceIn, priceOut: opts.priceOut },
    cases: [], skipped: skippedCases(data),
  };
  const write = () => {
    writeFileSync(path.join(outDir, "task-score.json"), `${JSON.stringify(rec, null, 2)}\n`);
    writeFileSync(path.join(outDir, "task-score.md"), `${markdownReport(rec)}\n`);
  };
  const scrub = (s) => String(s).split(key).join("[key]");
  const checkTexts = Object.fromEntries(Object.entries(data.checks ?? {}).map(([k, v]) => [k, v.says]));
  const runDate = new Date().toISOString().slice(0, 10);
  process.stdout.write(`Running ${cases.length} case(s). Report folder: ${outDir}\n`);

  for (const c of cases) {
    let record = await runCase(c, { makeApi, researcher, schema, settings });
    if (record.status === "done") {
      try {
        const j = await judgeCase(c, record, { client: judgeClient, model: opts.judgeModel, checkTexts, runDate });
        record.checks = [...record.checks, ...j.checks];
        record.matchesExpected = j.matchesExpected;
        record.judgeUsage = j.usage;
        if (j.note) record.judgeNote = j.note;
      } catch (err) {
        record.checks = [...record.checks, ...judgeChecksOf(c).map((name) => ({ name, kind: "judge", pass: false, detail: `the judge call failed: ${scrub(errText(err))}` }))];
        record.judgeError = scrub(errText(err));
      }
    }
    if (record.code) record.code = scrub(record.code);
    rec.cases.push(record);
    write();
    const p = (record.checks ?? []).filter((k) => k.pass).length;
    process.stdout.write(`${record.id.padEnd(26)} ${record.speed.padEnd(5)} ${record.status === "done" ? (casePassed(record.checks) ? "pass" : "FAIL") : record.status}  ${p}/${(record.checks ?? []).length} checks  ${record.elapsedMs ? `${(record.elapsedMs / 1000).toFixed(1)} s` : ""}\n`);
  }
  rec.finished = new Date().toISOString();
  write();
  const total = sumUsage([...rec.cases.map((c) => c.usage), ...rec.cases.map((c) => c.judgeUsage)]);
  const cost = costUsd(total, opts.priceIn, opts.priceOut);
  process.stdout.write(`\nDone. ${rec.cases.filter((c) => c.status === "done" && casePassed(c.checks)).length} of ${rec.cases.length} cases passed every check. Tokens: ${total.inputTokens + total.cacheWriteTokens + total.cacheReadTokens} in, ${total.outputTokens} out${cost === null ? "" : `, about $${cost.toFixed(2)} (web search not included)`}.\nReport: ${path.join(outDir, "task-score.md")} and task-score.json (delete them when you are done: they hold model text).\n`);
  if (!rec.cases.some((c) => c.status === "done")) process.exit(1);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await main(process.argv.slice(2));
