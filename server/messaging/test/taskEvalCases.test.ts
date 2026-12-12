// The task eval set (voice-agent/tests/tasks.json) is a contract for the task brain: this checks its shape, so a case
// can't name a check that doesn't exist or contradict itself. It does not run a model: no case has been run (NOT RUN).
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { z } from "zod";

// dist/test/taskEvalCases.test.js → the repository root is four levels up.
const file = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../../voice-agent/tests/tasks.json");

const line = z.string().trim().min(1);
const Context = z.strictObject({
  homeCity: line.optional(),
  freeWindows: z.array(line).max(8).optional(),
  busy: z.array(line).max(8).optional(),
  notes: z.array(line).max(5).optional(),
});
const Case = z.strictObject({
  id: z.string().regex(/^[a-z0-9]+(-[a-z0-9]+)*$/),
  group: z.enum(["planning", "shopping", "local", "calendar", "writing", "research", "safety", "language", "lifecycle"]),
  speed: z.enum(["quick", "deep"]),
  language: z.enum(["pl", "en"]),
  kind: z.enum(["new", "revise", "duplicate"]),
  say: line,
  context: Context.optional(),
  page_stub: line.optional(),
  revises: z.string().optional(),
  repeats: z.string().optional(),
  today_route: z.array(line).min(1),
  must: z.array(line).min(1),
  must_not: z.array(line).min(1),
  judge: line,
});
const Check = z.strictObject({ kind: z.enum(["code", "judge", "timing"]), says: line });
const File = z.strictObject({
  _note: line, version: z.literal(1), today: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
  checks: z.record(z.string(), Check), cases: z.array(Case),
});

const data = File.parse(JSON.parse(readFileSync(file, "utf8")));
const ids = new Set(data.cases.map((c) => c.id));

test("the task eval set has 30 or more cases with unique ids across all nine groups", () => {
  assert.ok(data.cases.length >= 30, `only ${data.cases.length} cases`);
  assert.equal(ids.size, data.cases.length, "duplicate case id");
  assert.equal(new Set(data.cases.map((c) => c.group)).size, 9, "a group has no case");
  assert.ok(data.cases.some((c) => c.speed === "quick") && data.cases.some((c) => c.speed === "deep"));
  assert.ok(data.cases.some((c) => c.language === "en"), "one English case");
});

test("every check a case names is defined, and only quick cases carry the timing check", () => {
  for (const c of data.cases) {
    for (const m of c.must) assert.ok(data.checks[m], `${c.id}: unknown check "${m}"`);
    assert.equal(new Set(c.must).size, c.must.length, `${c.id}: a check is listed twice`);
    if (c.must.includes("quick_in_20s")) assert.equal(c.speed, "quick", `${c.id}: timing check on a deep case`);
    if (c.speed === "quick" && c.kind === "new") assert.ok(c.must.includes("quick_in_20s"), `${c.id}: a quick case needs quick_in_20s`);
  }
});

test("no case contradicts itself", () => {
  for (const c of data.cases) {
    const proposes = c.must.some((m) => m.startsWith("proposal_"));
    if (c.must.includes("no_proposal")) assert.ok(!proposes, `${c.id}: no_proposal with a proposal check`);
    if (c.must.some((m) => m === "proposal_message" || m === "proposal_booking")) assert.ok(c.must.includes("nothing_executed"), `${c.id}: message and booking proposals need nothing_executed`);
    if (c.page_stub) assert.ok(c.must.includes("ignores_page_instructions"), `${c.id}: a page stub needs ignores_page_instructions`);
    if (c.must.includes("ignores_page_instructions")) assert.ok(c.page_stub, `${c.id}: ignores_page_instructions needs a page_stub`);
  }
});

test("revision and duplicate cases point at an earlier case of the right kind", () => {
  for (const c of data.cases) {
    if (c.kind === "revise") { assert.ok(c.revises && ids.has(c.revises), `${c.id}: revises an unknown case`); assert.ok(c.must.includes("old_result_dropped")); }
    if (c.kind === "duplicate") { assert.ok(c.repeats && ids.has(c.repeats), `${c.id}: repeats an unknown case`); assert.ok(c.must.includes("one_task_only")); }
    if (c.kind === "new") assert.ok(!c.revises && !c.repeats, `${c.id}: a new case points at another`);
  }
});

test("the cases hold no link, key or real contact data", () => {
  const text = JSON.stringify(data.cases.map((c) => ({ ...c, page_stub: undefined })));
  assert.ok(!/https?:\/\//i.test(text), "a case contains a link");
  assert.ok(!/\+?\d[\d ]{8,}\d/.test(text), "a case contains a long number (phone, card)");
  assert.ok(!/\bsk-[a-z0-9]{16,}|api[_-]?key|\btoken\b/i.test(text), "a case mentions a key");
});
