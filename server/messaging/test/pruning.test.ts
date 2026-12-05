// The worker's hourly clean-ups that used to run in the news, radar and file-watch loops (database load review,
// 5 Dec 2026), the indexes of 046_prune_indexes.sql that serve them, and the pool's statement limits. Real Postgres.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { after, before, describe, test } from "node:test";
import { createPool, migrate, type Db } from "../src/db.js";
import { pruneFileWatches } from "../src/fileWatches.js";
import { pruneNews } from "../src/news/digest.js";
import { KEEP_HITS_DAYS, pruneRadarHits } from "../src/news/radar.js";
import { dbSkip, freshDb, TEST_DATABASE_URL } from "./helpers.js";

const DAY = 86_400_000;

describe("hourly clean-ups and their indexes", { skip: dbSkip }, () => {
  let db: Db;
  let account: string;
  before(async () => {
    db = await freshDb();
    account = randomUUID();
    await db.query("INSERT INTO accounts (id) VALUES ($1)", [account]);
  });
  after(async () => { await db?.end(); });

  test("pruneNews: sent stories past 14 days and digests past 30 days go, newer ones stay", async () => {
    const ago = (days: number) => new Date(Date.now() - days * DAY);
    for (const [hash, days] of [["01", 15], ["02", 13]] as const) {
      await db.query("INSERT INTO news_sent (account_id, url_hash, sent_at) VALUES ($1, $2, $3)", [account, Buffer.from(hash, "hex"), ago(days)]);
    }
    for (const days of [31, 29]) {
      await db.query(
        "INSERT INTO news_digests (id, account_id, kind, local_date, status, created_at) VALUES ($1, $2, 'manual', $3::timestamptz::date, 'queued', $3::timestamptz)",
        [randomUUID(), account, ago(days)]);
    }
    assert.equal(await pruneNews(db), 2);
    assert.deepEqual((await db.query("SELECT encode(url_hash, 'hex') AS h FROM news_sent")).rows, [{ h: "02" }]);
    assert.equal((await db.query("SELECT 1 FROM news_digests")).rowCount, 1);
  });

  test("pruneRadarHits: stories found more than KEEP_HITS_DAYS ago go", async () => {
    const now = new Date();
    const alert = randomUUID();
    await db.query(
      `INSERT INTO radar_alerts (id, account_id, follow_key, label, keywords, mode, time_zone, language, watch_from, next_check_at)
       VALUES ($1, $2, 'words:x', 'X', '{x}', 'instant', 'UTC', 'en', $3, $3)`, [alert, account, now]);
    for (const [hash, days] of [["01", KEEP_HITS_DAYS + 1], ["02", KEEP_HITS_DAYS - 1]] as const) {
      await db.query(
        `INSERT INTO radar_hits (id, account_id, alert_id, url_hash, title, url, source, published_at, found_at)
         VALUES ($1, $2, $3, $4, 't', 'https://news.example/a', 's', $5, $5)`,
        [randomUUID(), account, alert, Buffer.from(hash, "hex"), new Date(now.getTime() - days * DAY)]);
    }
    assert.equal(await pruneRadarHits(db, now), 1);
    assert.deepEqual((await db.query("SELECT encode(url_hash, 'hex') AS h FROM radar_hits")).rows, [{ h: "02" }]);
  });

  test("pruneFileWatches: finished more than a day ago goes; a watch still watching never does", async () => {
    const now = new Date();
    const row = async (n: number, state: string, finishedHoursAgo: number | null) => db.query(
      `INSERT INTO file_watches (id, account_id, document_id, link_ciphertext, language, state, created_at, expires_at, finished_at)
       VALUES ($1, $2, $3, '\\x00', 'en', $4, $5, $5, $6)`,
      [randomUUID(), account, String(n).padStart(24, "a"), state, new Date(now.getTime() - 3 * DAY),
        finishedHoursAgo === null ? null : new Date(now.getTime() - finishedHoursAgo * 3_600_000)]);
    await row(1, "notified", 25);
    await row(2, "gone", 23);
    await row(3, "watching", null);
    assert.equal(await pruneFileWatches(db, now), 1);
    assert.deepEqual((await db.query("SELECT document_id FROM file_watches ORDER BY document_id")).rows.map((r) => r.document_id.at(-1)),
      ["2", "3"]);
  });

  test("each clean-up can use its index (046) instead of reading the whole table", async () => {
    const client = await db.connect();
    try {
      // On a near-empty table a sequential scan is cheapest, so it is ruled out here to see which index is chosen.
      await client.query("BEGIN; SET LOCAL enable_seqscan = off");
      const plan = async (sql: string) =>
        (await client.query(`EXPLAIN ${sql}`)).rows.map((r: { "QUERY PLAN": string }) => r["QUERY PLAN"]).join("\n");
      assert.match(await plan("DELETE FROM news_sent WHERE sent_at < now() - interval '14 days'"), /news_sent_sent_at/);
      assert.match(await plan("DELETE FROM news_digests WHERE created_at < now() - interval '30 days'"), /news_digests_created_at/);
      assert.match(await plan(
        "UPDATE news_digests SET status = 'failed', error_code = 'interrupted' WHERE status = 'building' AND created_at < now() - interval '15 minutes'"),
      /news_digests_building/);
      assert.match(await plan("DELETE FROM radar_hits WHERE found_at < now()"), /radar_hits_found_at/);
      assert.match(await plan("DELETE FROM file_watches WHERE state <> 'watching' AND finished_at < now()"), /file_watches_finished/);
    } finally {
      await client.query("ROLLBACK");
      client.release();
    }
  });

  test("the pool limits statements and idle transactions; migrate lifts both for its own transactions", async () => {
    assert.deepEqual((await db.query("SHOW statement_timeout")).rows, [{ statement_timeout: "15s" }]);
    assert.deepEqual((await db.query("SHOW idle_in_transaction_session_timeout")).rows, [{ idle_in_transaction_session_timeout: "30s" }]);
    // The same limits, short enough to test: a slow statement is cancelled (57014, query_canceled)...
    const holder = await db.connect();
    const other = createPool(TEST_DATABASE_URL!, undefined, { statementMs: 200, idleInTransactionMs: 200 });
    try {
      await assert.rejects(other.query("SELECT pg_sleep(1)"), (err: { code?: string }) => err.code === "57014");
      // ...but a migration that waits longer than that for another process's lock still runs.
      await holder.query("SELECT pg_advisory_lock(4242001)");
      const waiting = migrate(other);
      await new Promise((r) => setTimeout(r, 600));
      await holder.query("SELECT pg_advisory_unlock(4242001)");
      assert.deepEqual(await waiting, []);
    } finally {
      holder.release();
      await other.end();
    }
  });
});
