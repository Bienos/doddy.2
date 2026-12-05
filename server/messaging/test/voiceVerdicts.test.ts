// The main voice agent's scoring verdicts (src/voiceVerdicts.ts): read from the workspace post-call webhook without the
// rationale or any words, only the main agent's, once per conversation and criterion, pruned after 30 days, and summed
// up for the owner. Real Postgres and the real route.
import assert from "node:assert/strict";
import { after, before, beforeEach, describe, test } from "node:test";
import type { Db } from "../src/db.js";
import { signElevenLabs } from "../src/taskCalls/elevenLabsSignature.js";
import {
  digestMarkdown, durationBucket, onVerdictsPostCall, pruneVoiceVerdicts, readVerdicts, voiceVerdictDigest, type VoiceVerdictDeps,
} from "../src/voiceVerdicts.js";
import { dbSkip, EL_WEBHOOK_SECRET, freshDb, testApp } from "./helpers.js";

const MAIN = "agent_main_test";
const NOW = new Date("2026-12-05T12:00:00Z");
const RATIONALE = "The user said: zapłać za mój czynsz Jan Kowalski 600123456";
const USER_WORDS = "Przypomnij mi o czynszu, mój numer to 600 123 456";

function payload(over: { agent?: string; conv?: string; results?: Record<string, string>; analysis?: unknown; start?: number; duration?: number;
  tools?: string[]; type?: string } = {}) {
  const results = over.results ?? { doddy_did_the_task: "failure", doddy_tools_worked: "success", __system_eval_criteria_frustration: "unknown" };
  return {
    type: over.type ?? "post_call_transcription",
    event_timestamp: Math.floor(NOW.getTime() / 1000),
    data: {
      agent_id: over.agent ?? MAIN,
      conversation_id: over.conv ?? "conv_001",
      status: "done",
      user_id: "account-should-not-be-kept",
      transcript: [
        { role: "user", message: USER_WORDS, time_in_call_secs: 1 },
        { role: "agent", message: "Dodaję przypomnienie.", time_in_call_secs: 3,
          tool_calls: (over.tools ?? ["create_reminder", "read_calendar", "create_reminder"]).map((tool_name) => ({
            tool_name, params_as_json: JSON.stringify({ title: USER_WORDS }) })),
          tool_results: [{ tool_name: "create_reminder", result_value: USER_WORDS }] },
      ],
      metadata: {
        start_time_unix_secs: over.start ?? Math.floor(NOW.getTime() / 1000) - 3600,
        call_duration_secs: over.duration ?? 95,
        termination_reason: "end_call tool was called.",
        phone_call: { external_number: "+48600123456" },
      },
      analysis: over.analysis !== undefined ? over.analysis : {
        call_successful: "failure",
        transcript_summary: `Summary: ${USER_WORDS}`,
        evaluation_criteria_results: Object.fromEntries(Object.entries(results).map(([id, result]) => [id, { criteria_id: id, result, rationale: RATIONALE }])),
        data_collection_results: { failed_request: { value: USER_WORDS } },
      },
    },
  };
}

describe("reading the verdicts (no database)", () => {
  test("only ids, results and coarse facts are read; the rationale, words, account and number are not", () => {
    const v = readVerdicts(payload(), NOW)!;
    assert.deepEqual(v, {
      agentId: MAIN, conversationId: "conv_001", day: "2026-12-05", callSuccessful: "failure", durationBucket: "30s_to_2m",
      terminationReason: "end_call tool was called.", toolNames: ["create_reminder", "read_calendar"],
      criteria: [
        { id: "doddy_did_the_task", result: "failure" }, { id: "doddy_tools_worked", result: "success" },
        { id: "__system_eval_criteria_frustration", result: "unknown" },
      ],
    });
    const text = JSON.stringify(v);
    for (const secret of [RATIONALE, USER_WORDS, "600", "account-should-not-be-kept", "Summary"]) assert.ok(!text.includes(secret), secret);
  });

  test("a list of results is read too; bad ids and results are skipped; anything else is unreadable", () => {
    const list = readVerdicts(payload({ analysis: { evaluation_criteria_results: [
      { criteria_id: "a_ok", result: "Success" }, { criteria_id: "bad id; DROP", result: "failure" }, { criteria_id: "b", result: "maybe" },
    ] } }), NOW)!;
    assert.deepEqual(list.criteria, [{ id: "a_ok", result: "success" }]);
    assert.equal(list.callSuccessful, null);
    assert.equal(readVerdicts(payload({ analysis: { evaluation_criteria_results: "nope" } }), NOW), null);
    assert.equal(readVerdicts(payload({ analysis: null }), NOW), null);
    assert.equal(readVerdicts(payload({ type: "post_call_audio" }), NOW), null);
    assert.equal(readVerdicts(payload({ conv: "../../etc" }), NOW), null);
    assert.equal(readVerdicts(null, NOW), null);
  });

  test("the digest script: its options, and no database address means no run", async () => {
    const script = (await import(new URL("../../scripts/verdicts-digest.mjs", import.meta.url).href)) as {
      parseArgs(argv: string[]): { days?: number; ids?: number; error?: string };
      run(argv: string[], io: { env: Record<string, string | undefined>; stdout: (s: string) => void; stderr: (s: string) => void }): Promise<number>;
    };
    assert.deepEqual(script.parseArgs([]), { days: 7, ids: 5 });
    assert.deepEqual(script.parseArgs(["--days", "14", "--ids", "0"]), { days: 14, ids: 0 });
    for (const bad of [["--days", "31"], ["--days", "0"], ["--ids", "51"], ["--ids"], ["--rationale"]]) assert.ok(script.parseArgs(bad).error, bad.join(" "));
    const err: string[] = [];
    assert.equal(await script.run(["--days", "x"], { env: {}, stdout: () => {}, stderr: (s) => err.push(s) }), 64);
    assert.equal(await script.run([], { env: {}, stdout: () => {}, stderr: (s) => err.push(s) }), 2);
    assert.match(err.join("\n"), /DATABASE_URL is not set/);
  });

  test("duration buckets", () => {
    assert.deepEqual([undefined, -1, 0, 29.9, 30, 119, 120, 299, 300, 899, 900, 5000].map(durationBucket),
      ["unknown", "unknown", "under_30s", "under_30s", "30s_to_2m", "30s_to_2m", "2m_to_5m", "2m_to_5m", "5m_to_15m", "5m_to_15m",
        "over_15m", "over_15m"]);
  });
});

describe("storing, pruning and the digest", { skip: dbSkip }, () => {
  let db: Db;
  const deps: VoiceVerdictDeps = { mainAgentId: MAIN, webhookSecret: EL_WEBHOOK_SECRET, now: () => NOW };
  before(async () => { db = await freshDb(); });
  beforeEach(async () => { await db.query("DELETE FROM voice_verdicts"); });
  after(async () => { await db?.end(); });

  const rows = async () => (await db.query("SELECT * FROM voice_verdicts ORDER BY conversation_id, criterion_id")).rows;

  test("a main-agent conversation is stored, one row per criterion, without the rationale or any words", async () => {
    assert.equal(await onVerdictsPostCall(db, deps, payload()), "stored");
    const stored = await rows();
    assert.equal(stored.length, 3);
    assert.deepEqual(Object.keys(stored[0]).sort(), ["agent_id", "call_successful", "conversation_id", "criterion_id", "day",
      "duration_bucket", "received_at", "result", "termination_reason", "tool_names"], "no column for a rationale or words");
    const r = stored.find((x) => x.criterion_id === "doddy_did_the_task")!;
    assert.equal(r.result, "failure");
    assert.equal(r.call_successful, "failure");
    assert.equal(r.duration_bucket, "30s_to_2m");
    assert.deepEqual(r.tool_names, ["create_reminder", "read_calendar"]);
    const text = JSON.stringify(stored);
    for (const secret of [RATIONALE, USER_WORDS, "600123456", "account-should-not-be-kept"]) assert.ok(!text.includes(secret), secret);
  });

  test("another agent's payload is ignored; without a main agent nothing is stored", async () => {
    assert.equal(await onVerdictsPostCall(db, deps, payload({ agent: "agent_phone_test" })), "ignored");
    assert.equal(await onVerdictsPostCall(db, { ...deps, mainAgentId: undefined }, payload()), "ignored");
    assert.equal((await rows()).length, 0);
  });

  test("the same conversation delivered twice is counted once, with its latest verdicts", async () => {
    await onVerdictsPostCall(db, deps, payload());
    await onVerdictsPostCall(db, deps, payload({ results: { doddy_did_the_task: "success", doddy_tools_worked: "success",
      __system_eval_criteria_frustration: "unknown" } }));
    const stored = await rows();
    assert.equal(stored.length, 3);
    assert.equal(stored.find((x) => x.criterion_id === "doddy_did_the_task")!.result, "success");
  });

  test("an unreadable analysis or one without criteria is skipped", async () => {
    assert.equal(await onVerdictsPostCall(db, deps, payload({ analysis: { evaluation_criteria_results: 7 } })), "unreadable");
    assert.equal(await onVerdictsPostCall(db, deps, payload({ analysis: {} })), "noCriteria");
    assert.equal((await rows()).length, 0);
  });

  test("the hourly prune deletes verdicts more than 30 days old", async () => {
    const day = (n: number) => Math.floor(NOW.getTime() / 1000) - n * 86_400;
    await onVerdictsPostCall(db, deps, payload({ conv: "conv_old", start: day(31) }));
    await onVerdictsPostCall(db, deps, payload({ conv: "conv_30", start: day(30) }));
    await onVerdictsPostCall(db, deps, payload({ conv: "conv_new", start: day(1) }));
    assert.equal(await pruneVoiceVerdicts(db, NOW), 3);
    assert.deepEqual([...new Set((await rows()).map((r) => r.conversation_id))], ["conv_30", "conv_new"]);
  });

  test("the digest: counts per criterion over 7 days, failure rate, tools in failures, ids, and drafts without words", async () => {
    const day = (n: number) => Math.floor(NOW.getTime() / 1000) - n * 86_400;
    const store = (conv: string, results: Record<string, string>, tools: string[], daysAgo = 0) =>
      onVerdictsPostCall(db, deps, payload({ conv, results, tools, start: day(daysAgo) }));
    await store("conv_a", { doddy_did_the_task: "failure", doddy_tools_worked: "failure" }, ["find_places", "web_search"], 1);
    await store("conv_b", { doddy_did_the_task: "failure", doddy_tools_worked: "success" }, ["find_places"], 2);
    await store("conv_c", { doddy_did_the_task: "success", doddy_tools_worked: "unknown" }, ["read_calendar"], 3);
    await store("conv_d", { doddy_did_the_task: "success", doddy_tools_worked: "success" }, ["read_calendar"], 0);
    await store("conv_8days", { doddy_did_the_task: "failure" }, ["call_places"], 8); // outside the week

    const d = await voiceVerdictDigest(db, { now: NOW, ids: 1 });
    assert.equal(d.from, "2026-11-29");
    assert.equal(d.to, "2026-12-05");
    assert.equal(d.conversations, 4);
    assert.equal(d.failedConversations, 2);
    assert.deepEqual(d.criteria, [
      { id: "doddy_did_the_task", success: 2, failure: 2, unknown: 0, failureRate: 0.5, failedConversations: ["conv_a"] },
      { id: "doddy_tools_worked", success: 2, failure: 1, unknown: 1, failureRate: 1 / 3, failedConversations: ["conv_a"] },
    ]);
    assert.deepEqual(d.toolsInFailures, [["find_places", 2], ["web_search", 1]]);

    const md = digestMarkdown(d);
    assert.match(md, /\| `doddy_did_the_task` \| 2 \| 0 \| 2 \| 50% \|/);
    assert.match(md, /\| `doddy_tools_worked` \| 1 \| 1 \| 2 \| 33% \|/);
    assert.match(md, /draft, owner approves/);
    assert.match(md, /"say": "<OWNER: the user's words, written from the conversation>"/);
    assert.ok(!md.includes("conv_8days") && !md.includes("call_places"), "older than the week");
    for (const secret of [RATIONALE, USER_WORDS]) assert.ok(!md.includes(secret));
    const drafts = JSON.parse(md.split("```json\n")[1]!.split("```")[0]!) as { id: string; say: string; tool: string }[];
    assert.deepEqual(drafts.map((x) => x.id), ["verdict-doddy-did-the-task-2026-12-05", "verdict-doddy-tools-worked-2026-12-05"]);
  });

  test("an empty week says why nothing may be there", async () => {
    const md = digestMarkdown(await voiceVerdictDigest(db, { now: NOW }));
    assert.match(md, /No verdicts stored/);
    assert.match(md, /webhook is disabled/);
  });
});

describe("the workspace webhook's third consumer", { skip: dbSkip }, () => {
  let db: Db;
  before(async () => { db = await freshDb(); });
  after(async () => { await db?.end(); });

  const post = (app: Awaited<ReturnType<typeof testApp>>["app"], body: unknown) => {
    const raw = JSON.stringify(body);
    return app.inject({ method: "POST", url: "/webhooks/elevenlabs/post-call", payload: raw,
      headers: { "content-type": "application/json", "elevenlabs-signature": signElevenLabs(EL_WEBHOOK_SECRET, raw) } });
  };

  test("signed main-agent payloads are stored and always answered 200; unsigned ones are refused", async () => {
    const { app } = await testApp(db, { voiceVerdicts: { mainAgentId: MAIN, webhookSecret: EL_WEBHOOK_SECRET, now: () => NOW } });
    try {
      const raw = JSON.stringify(payload({ conv: "conv_route" }));
      const unsigned = await app.inject({ method: "POST", url: "/webhooks/elevenlabs/post-call", payload: raw, headers: { "content-type": "application/json" } });
      assert.equal(unsigned.statusCode, 401);
      assert.equal((await post(app, payload({ conv: "conv_route" }))).statusCode, 200);
      assert.equal((await post(app, payload({ conv: "conv_route" }))).statusCode, 200, "a replay");
      assert.equal((await db.query("SELECT 1 FROM voice_verdicts WHERE conversation_id = 'conv_route'")).rowCount, 3);
      assert.equal((await post(app, payload({ conv: "conv_bad", analysis: { evaluation_criteria_results: "x" } }))).statusCode, 200);
      assert.equal((await post(app, payload({ agent: "agent_other", conv: "conv_other" }))).statusCode, 200);
      assert.equal((await db.query("SELECT 1 FROM voice_verdicts WHERE conversation_id IN ('conv_bad', 'conv_other')")).rowCount, 0);
    } finally {
      await app.close();
    }
  });

  test("a failing verdict store doesn't break the answer or the phone agent's consumer", async () => {
    const phoneAgentId = "agent_phone_test";
    const { app } = await testApp(db, {
      voiceVerdicts: { mainAgentId: MAIN, webhookSecret: EL_WEBHOOK_SECRET, now: () => NOW },
      phoneRecaps: { phoneAgentId, webhookSecret: EL_WEBHOOK_SECRET, settings: {} as never },
    });
    await db.query("ALTER TABLE voice_verdicts RENAME TO voice_verdicts_away");
    try {
      assert.equal((await post(app, payload({ conv: "conv_broken" }))).statusCode, 200, "the store throws; the answer is still 200");
      // The phone agent's consumer still keeps the conversation id on its call (src/phoneRecaps.ts).
      const account = (await app.inject({ method: "POST", url: "/v1/accounts" })).json().accountId as string;
      await db.query(
        `INSERT INTO calls (id, account_id, direction, status, call_sid)
         VALUES (gen_random_uuid(), $1, 'inbound', 'started', 'CA0000000000000000000000000000beef')`, [account]);
      const phone = payload({ agent: phoneAgentId, conv: "conv_phone" });
      (phone.data.metadata as Record<string, unknown>).phone_call = { call_sid: "CA0000000000000000000000000000beef" };
      assert.equal((await post(app, phone)).statusCode, 200);
      let kept = 0;
      for (let i = 0; i < 50 && !kept; i++) {
        kept = (await db.query("SELECT 1 FROM calls WHERE conversation_id = 'conv_phone'")).rowCount ?? 0;
        if (!kept) await new Promise((r) => setTimeout(r, 40));
      }
      assert.equal(kept, 1);
    } finally {
      await db.query("ALTER TABLE voice_verdicts_away RENAME TO voice_verdicts");
      await app.close();
    }
  });
});
