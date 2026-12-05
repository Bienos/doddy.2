import assert from "node:assert/strict";
import { test } from "node:test";
import { runHousekeeping } from "../src/housekeeping.js";
import { DOCUMENT_KEPT_DAYS, PRUNE_BATCH, Store } from "../src/store.js";

/**
 * The hourly housekeeping (`app.ts`, `housekeeping.ts`): every step runs even when an earlier one fails, each failure is
 * logged by name without the error's text, and the large retention deletes go in batches that still remove every old row.
 */

const DAY = 86_400_000;
const NOW = Date.parse("2026-12-05T10:00:00Z");
const PRIVATE = "a row's private words";

test("a failing step doesn't stop the later ones; it is logged by name and code, never by its message", async () => {
  const lines: Record<string, unknown>[] = [];
  const ran: string[] = [];
  const timeout = Object.assign(new Error(`canceling statement: ${PRIVATE}`), { code: "57014" });
  const result = await runHousekeeping(
    [
      ["prune", async () => (ran.push("prune"), Promise.reject(timeout))],
      ["documents", async () => (ran.push("documents"), 3)],
      ["logbook", async () => (ran.push("logbook"), { a: 1, b: 2 })],
      ["web", async () => (ran.push("web"), Promise.reject("not an Error"))],
      ["devices", async () => (ran.push("devices"), 0)],
    ],
    (line) => lines.push(line),
  );
  assert.deepEqual(ran, ["prune", "documents", "logbook", "web", "devices"], "every step ran, in order");
  assert.deepEqual(result, { failed: ["prune", "web"], rows: { documents: 3, logbook: 3 } });
  assert.deepEqual(lines, [
    { level: "warn", event: "housekeeping_step_failed", step: "prune", kind: "Error", code: "57014" },
    { level: "warn", event: "housekeeping_step_failed", step: "web", kind: "string" },
    { level: "warn", event: "housekeeping", steps: 5, failed: ["prune", "web"], rows: { documents: 3, logbook: 3 } },
  ]);
  assert.ok(!JSON.stringify(lines).includes(PRIVATE), "no error message reaches the log");
});

test("a clean run logs one info summary; a run whose server closed stops quietly", async () => {
  const lines: Record<string, unknown>[] = [];
  await runHousekeeping([["prune", async () => ({ usage: 0 })]], (line) => lines.push(line));
  assert.deepEqual(lines, [{ level: "info", event: "housekeeping", steps: 1, failed: [], rows: {} }]);

  const quiet: Record<string, unknown>[] = [];
  let closed = false;
  const ran: string[] = [];
  await runHousekeeping(
    [
      ["prune", async () => ((closed = true), ran.push("prune"), Promise.reject(new Error("store closed")))],
      ["documents", async () => ran.push("documents")],
    ],
    (line) => quiet.push(line),
    () => closed,
  );
  assert.deepEqual(ran, ["prune"]);
  assert.deepEqual(quiet, [], "nothing logged once the store is gone");
});

test("batched prunes remove every old row past several batches and keep the new ones", async () => {
  const store = await Store.memoryForTests();
  try {
    const many = 2 * PRUNE_BATCH + 7;
    const old = NOW - 500 * DAY;
    const q = (sql: string, params: unknown[] = []) => store.db.query(sql, params);
    const count = async (table: string) => Number((await q(`SELECT count(*) AS n FROM ${table}`)).rows[0]!.n);
    await q(
      `INSERT INTO claude_usage (created_at, user_id, provider, model, feature, request_id, seq, kind, outcome, usage_known)
       SELECT $1, 'u', 'anthropic', 'm', 'f', 'r' || i, 0, 'initial', 'failed', false FROM generate_series(1, $2) AS i`,
      [old, many],
    );
    await q(
      `INSERT INTO claude_usage (created_at, user_id, provider, model, feature, request_id, seq, kind, outcome, usage_known)
       VALUES ($1, 'u', 'anthropic', 'm', 'f', 'new', 0, 'initial', 'failed', false)`,
      [NOW],
    );
    await q("INSERT INTO logbook_days (user_id, day, summary, received_at) SELECT 'u' || i, '2025-01-01', 's', 0 FROM generate_series(1, $1) AS i", [many]);
    await q("INSERT INTO logbook_days (user_id, day, summary, received_at) VALUES ('u1', '2026-12-04', 's', 0)");
    await q("INSERT INTO documents (id, user_id, status, name, mime, created_at) SELECT 'd' || i, 'u', 'failed', '', 'text/plain', $1 FROM generate_series(1, $2) AS i", [
      old,
      many,
    ]);
    await q("INSERT INTO documents (id, user_id, status, name, mime, created_at) VALUES ('new', 'u', 'failed', '', 'text/plain', $1)", [NOW - (DOCUMENT_KEPT_DAYS - 1) * DAY]);
    await q("INSERT INTO usage (counter, period, count) SELECT 'c' || i, 'day:2025-01-01', 1 FROM generate_series(1, $1) AS i", [many]);
    await q("INSERT INTO usage (counter, period, count) VALUES ('c1', 'day:2026-12-05', 1)");
    // One person with far more than the newest 200 receipts, all recent, so the newest-200 rule runs in batches too.
    await q("INSERT INTO receipts (operation_id, user_id, created_at, body) SELECT 'op' || i, 'u', $1::bigint + i, '{}' FROM generate_series(1, $2) AS i", [NOW - DAY, many]);

    assert.equal(await store.pruneClaudeUsage(NOW - 400 * DAY), many);
    assert.equal(await store.pruneLogbook("2026-06-01"), many);
    assert.equal(await store.pruneDocuments(NOW), many);
    const gone = await store.prune(NOW);
    assert.equal(gone.usage, many);
    assert.equal(gone.receipts, many - 200);

    assert.equal(await count("claude_usage"), 1);
    assert.equal(await count("logbook_days"), 1);
    assert.equal(await count("documents"), 1);
    assert.equal(await count("usage"), 1);
    assert.equal(await count("receipts"), 200);
    const newest = (await q("SELECT count(*) AS n FROM receipts WHERE created_at > $1", [NOW - DAY + many - 200])).rows[0]!;
    assert.equal(Number(newest.n), 200, "the newest 200 are the ones kept");
    const again = await store.prune(NOW);
    assert.equal(again.receipts, 0, "a second run finds nothing");
    assert.equal(again.usage, 0);
  } finally {
    await store.close();
  }
});

test("the retention deletes have an index on the column they filter by", async () => {
  const store = await Store.memoryForTests();
  try {
    const names = new Set((await store.db.query<{ indexname: string }>("SELECT indexname FROM pg_indexes")).rows.map((r) => r.indexname));
    for (const index of ["usage_period", "receipts_age", "tool_receipts_age", "payment_receipts_age", "payments_age", "documents_age", "logbook_days_day", "claude_usage_age"]) {
      assert.ok(names.has(index), index);
    }
  } finally {
    await store.close();
  }
});
