// Errands, the app's side (ERRANDS.md "Server API"): create a draft, approve it by its digest, read,
// cancel, acknowledge (which deletes the server's copy, with receipts) and delete. The rules:
//   - a draft stores the words, brief and title encrypted, exactly as sent, with their SHA-256;
//   - only a draft can be approved, only with its own digest, only within 10 minutes, and only
//     while the account has fewer than ERRANDS_MAX_OPEN queued or running errands (counted under an
//     advisory lock, so two approvals can't both take the last place);
//   - at most ERRANDS_DAILY_PER_ACCOUNT approvals a UTC day per account and ERRANDS_DAILY_PER_SERVER for
//     the server (ADR-673; 429 errand_daily_limit, nothing queued); the server's count survives
//     deleting the account; accounts still new (no verified phone number, under a day old) share a small
//     pool inside the server's count, so mass-made accounts can't use it all up (ADR-702);
//   - a create request whose words, brief, title or priorities hold a link is refused (ADR-703);
//   - nothing is created or approved while errands are off or not set up (503 errands_disabled).
// Tasks (decision 2026-12-12-one-task-door) are errand rows with origin 'task', created and queued by one call:
//   - POST /v1/tasks needs no approval (nothing it does reaches outside: it only reads the web and proposes), so the
//     caps are the only gate: queued or running tasks per account, and a daily count per account and per server;
//   - a quick task counts apart (cheap, answered while the person waits); a deep task shares the errands' caps;
//   - the same words asked again while the task is still open return that task instead of starting another;
//   - changing a task starts a new revision that points at the old one; an old result nobody has had is dropped;
//   - only the app says a result was spoken or seen; until it does, a finished quick task is `pending`.
import { randomUUID } from "node:crypto";
import type pg from "pg";
import { sameBytes } from "../crypto.js";
import { inTransaction, type Db } from "../db.js";
import { isEstablished, returnServerSlot, takeServerSlot, takeServerSlots } from "../serverUsage.js";
import { contentAad, resultAad, type ErrandContext } from "./context.js";
import { linkFields, textLinkFields } from "./links.js";
import {
  contentDigest, contentJson, contextTexts, createBody, derivedBrief, derivedTitle, reviseBody, storedContent, taskBody,
  type ErrandResult, type StoredContent, type TaskSpeed,
} from "./schema.js";
import type { ErrandProgress } from "./progress.js";

export const DRAFT_MINUTES = 10;
export const LIST_LIMIT = 50;
/** Quick tasks queued or running at once per account (they last seconds; deep tasks use ERRANDS_MAX_OPEN). */
export const QUICK_MAX_OPEN = 3;

type Q = Pick<pg.PoolClient, "query"> | Db;

export type Refusal =
  | { status: 400; error: "invalid_request"; fields: string[] }
  | { status: 404; error: "not_found" }
  | { status: 409; error: "not_approvable" | "not_cancellable" | "no_result"; state: string }
  | { status: 409; error: "digest_mismatch" | "too_many_open_errands" | "too_many_open_tasks" | "result_mismatch" | "stale_result" }
  | { status: 429; error: "errand_daily_limit" | "task_daily_limit"; scope: "account" | "server" }
  | { status: 503; error: "errands_disabled" };

const refuse = (r: Refusal) => ({ refusal: r });

export interface ErrandRow {
  progress?: ErrandProgress | null;
  origin: "errand" | "task"; speed: TaskSpeed; revision: number; supersedes: string | null;
  delivery: "pending" | "spoken" | "seen" | "dropped"; delivered_at: Date | null; notified_at: Date | null;
  id: string; account_id: string; state: string; language: string;
  content_ciphertext: Buffer | null; payload_digest: Buffer;
  result_ciphertext: Buffer | null; result_digest: Buffer | null; failure: string | null;
  searches: number; fetches: number; cancel_requested_at: Date | null;
  created_at: Date; expires_at: Date; approved_at: Date | null; started_at: Date | null; finished_at: Date | null;
  acknowledged_at: Date | null;
}

export function decryptContent(ctx: ErrandContext, accountId: string, id: string, blob: Buffer): StoredContent | undefined {
  try {
    return storedContent.parse(JSON.parse(ctx.cipher.decrypt(blob, contentAad(accountId, id))));
  } catch {
    return undefined; // a key this server doesn't have, or a tampered row
  }
}

function decryptResult(ctx: ErrandContext, accountId: string, id: string, blob: Buffer): ErrandResult | undefined {
  try {
    return JSON.parse(ctx.cipher.decrypt(blob, resultAad(accountId, id))) as ErrandResult;
  } catch {
    return undefined;
  }
}

// ---------- create ----------

export async function createErrand(ctx: ErrandContext, accountId: string, body: unknown) {
  if (!ctx.enabled) return refuse({ status: 503, error: "errands_disabled" });
  const parsed = createBody.safeParse(body);
  if (!parsed.success) return refuse({ status: 400, error: "invalid_request", fields: parsed.error.issues.map((i) => i.path.join(".")) });
  const content = parsed.data;
  // No link in anything the researcher is given (ADR-703). The field names are answered, never the text.
  const links = linkFields(content);
  if (links.length) return refuse({ status: 400, error: "invalid_request", fields: links });
  const now = ctx.now();
  const id = randomUUID();
  const digest = contentDigest(content);
  const expiresAt = new Date(now.getTime() + DRAFT_MINUTES * 60_000);
  await ctx.db.query(
    `INSERT INTO errands (id, account_id, state, language, content_key_version, content_ciphertext, payload_digest, created_at, expires_at)
     VALUES ($1, $2, 'draft', $3, $4, $5, $6, $7, $8)`,
    [id, accountId, content.language, ctx.cipher.keyVersion, ctx.cipher.encrypt(contentJson(content), contentAad(accountId, id)),
      digest, now, expiresAt]);
  ctx.log("errand drafted", { errandId: id });
  return {
    draft: {
      id, digest: digest.toString("hex"), title: content.title, words: content.words, brief: content.brief,
      language: content.language, expiresAt: expiresAt.toISOString(),
      ...(content.kind ? { kind: content.kind, priorities: content.priorities ?? [] } : {}),
    },
  };
}

// ---------- the caps, shared by approving an errand and starting a task ----------

/**
 * Takes a place for one more queued or running piece of work, in the caller's transaction (the account's advisory lock
 * is already held, so two requests can't both take the last place). Answers a refusal, or undefined when it is taken.
 *   - deep (errands and deep tasks): ERRANDS_MAX_OPEN open, then the day's caps of ADR-673 (the server's, with the pool
 *     accounts still new share inside it, ADR-702, and the account's);
 *   - quick: QUICK_MAX_OPEN open, then the day's quick caps: the server's, and the account's (lower while it is new).
 * `task`: the refusals are the task routes' (`too_many_open_tasks`, `task_daily_limit`), not the errand routes'.
 * `ignoreStopping`: a task being replaced is already asked to stop, so it doesn't take a place from its replacement.
 */
async function reserveSlot(c: pg.PoolClient, ctx: ErrandContext, accountId: string, speed: TaskSpeed, now: Date,
  how: { task: boolean; ignoreStopping: boolean }): Promise<Refusal | undefined> {
  const { task, ignoreStopping } = how;
  const { rows: open } = await c.query<{ n: number }>(
    `SELECT count(*)::int AS n FROM errands WHERE account_id = $1 AND speed = $2 AND state IN ('queued', 'running')
       ${ignoreStopping ? "AND cancel_requested_at IS NULL" : ""}`, [accountId, speed]);
  const day = now.toISOString().slice(0, 10);
  if (speed === "quick") {
    if ((open[0]?.n ?? 0) >= QUICK_MAX_OPEN) return { status: 409, error: "too_many_open_tasks" };
    if (!(await takeServerSlot(c, "tasks_quick", ctx.tasks.quickDailyPerServer, day))) return { status: 429, error: "task_daily_limit", scope: "server" };
    const established = await isEstablished(c, accountId, ctx.settings.newAccountHours ?? 24);
    const cap = established ? ctx.tasks.quickDailyPerAccount : Math.min(ctx.tasks.quickDailyForNewAccounts, ctx.tasks.quickDailyPerAccount);
    const { rowCount } = await c.query(
      `INSERT INTO errand_usage (account_id, day, quick_approvals) VALUES ($1, $2, 1)
       ON CONFLICT (account_id, day) DO UPDATE SET quick_approvals = errand_usage.quick_approvals + 1
         WHERE errand_usage.quick_approvals < $3`, [accountId, day, cap]);
    if (rowCount !== 1) {
      await returnServerSlot(c, "tasks_quick", day);
      return { status: 429, error: "task_daily_limit", scope: "account" };
    }
    return undefined;
  }
  if ((open[0]?.n ?? 0) >= ctx.settings.maxOpen) return { status: 409, error: task ? "too_many_open_tasks" : "too_many_open_errands" };
  // The day's caps (ADR-673), counted with the approval in this transaction: a refusal queues nothing.
  // An account still new draws from the new-account pool inside the server's count (ADR-702); a refusal by the
  // pool is answered like the server's own cap, because it is one: the pool is the server's limit for new accounts.
  const slots = await takeServerSlots(c, "errands", accountId, {
    perServer: ctx.settings.dailyPerServer, newAccountPool: ctx.settings.dailyForNewAccounts, newAccountHours: ctx.settings.newAccountHours,
  }, day);
  if (!slots.ok) return { status: 429, error: task ? "task_daily_limit" : "errand_daily_limit", scope: "server" };
  const { rowCount } = await c.query(
    `INSERT INTO errand_usage (account_id, day, approvals) VALUES ($1, $2, 1)
     ON CONFLICT (account_id, day) DO UPDATE SET approvals = errand_usage.approvals + 1
       WHERE errand_usage.approvals < $3`, [accountId, day, ctx.settings.dailyPerAccount]);
  if (rowCount !== 1) {
    await slots.giveBack();
    return { status: 429, error: task ? "task_daily_limit" : "errand_daily_limit", scope: "account" };
  }
  return undefined;
}

// ---------- approve ----------

export async function approveErrand(ctx: ErrandContext, accountId: string, id: string, digestHex: string) {
  if (!ctx.enabled) return refuse({ status: 503, error: "errands_disabled" });
  const now = ctx.now();
  const given = Buffer.from(digestHex, "hex");
  const r = await inTransaction(ctx.db, async (c) => {
    await c.query("SELECT pg_advisory_xact_lock(hashtext('errands:' || $1))", [accountId]);
    const { rows } = await c.query<{ state: string; payload_digest: Buffer; expires_at: Date }>(
      "SELECT state, payload_digest, expires_at FROM errands WHERE id = $1 AND account_id = $2 FOR UPDATE", [id, accountId]);
    const e = rows[0];
    if (!e) return refuse({ status: 404, error: "not_found" });
    if (e.state !== "draft" || e.expires_at <= now) return refuse({ status: 409, error: "not_approvable", state: e.state === "draft" ? "expired" : e.state });
    if (!sameBytes(e.payload_digest, given)) return refuse({ status: 409, error: "digest_mismatch" });
    const reserved = await reserveSlot(c, ctx, accountId, "deep", now, { task: false, ignoreStopping: false });
    if (reserved) return refuse(reserved);
    await c.query("UPDATE errands SET state = 'queued', approved_at = $2 WHERE id = $1", [id, now]);
    return { approved: { id, state: "queued" as const } };
  });
  if ("approved" in r) ctx.log("errand approved", { errandId: id });
  return r;
}

// ---------- reads ----------

const iso = (d: Date | null) => (d ? d.toISOString() : null);

function view(ctx: ErrandContext, e: ErrandRow) {
  const content = e.content_ciphertext ? decryptContent(ctx, e.account_id, e.id, e.content_ciphertext) : undefined;
  const result = e.state === "done" && e.result_ciphertext ? decryptResult(ctx, e.account_id, e.id, e.result_ciphertext) : undefined;
  return {
    id: e.id,
    // Content fields exist only while the server holds the content (gone after ack, DELETE or 30 days).
    ...(content ? { title: content.title, words: content.words, brief: content.brief, digest: e.payload_digest.toString("hex") } : {}),
    ...(content?.kind ? { kind: content.kind, priorities: content.priorities ?? [] } : {}),
    ...(e.origin === "task" ? taskFields(e, content) : {}),
    language: e.language,
    state: e.state,
    createdAt: iso(e.created_at),
    ...(e.state === "draft" ? { expiresAt: iso(e.expires_at) } : {}),
    approvedAt: iso(e.approved_at),
    startedAt: iso(e.started_at),
    finishedAt: iso(e.finished_at),
    acknowledgedAt: iso(e.acknowledged_at),
    cancelRequested: e.cancel_requested_at !== null,
    ...(e.progress ? { progress: e.progress } : {}),
    searches: e.searches,
    fetches: e.fetches,
    ...(result && e.result_digest ? { result, resultDigest: e.result_digest.toString("hex") } : {}),
    ...(e.failure ? { failure: e.failure } : {}),
  };
}

/** What a task row adds to the errand's view: how it was asked, which revision it is, and whether the user has had it. */
function taskFields(e: ErrandRow, content: StoredContent | undefined) {
  return {
    speed: e.speed,
    revision: e.revision,
    ...(e.supersedes ? { supersedes: e.supersedes } : {}),
    delivery: e.delivery,
    deliveredAt: iso(e.delivered_at),
    ...(content?.context ? { context: content.context } : {}),
  };
}

// The errand routes never show a task (its result has more in it than an errand's, and the app that reads errands may
// check the result against its digest); the task routes never show an errand.
export async function getErrand(ctx: ErrandContext, accountId: string, id: string) {
  const { rows } = await ctx.db.query<ErrandRow>("SELECT * FROM errands WHERE id = $1 AND account_id = $2 AND origin = 'errand'", [id, accountId]);
  return rows[0] ? view(ctx, rows[0]) : undefined;
}

/** Newest first, drafts left out. The title is null once the server's copy is deleted. */
export async function listErrands(ctx: ErrandContext, accountId: string) {
  const { rows } = await ctx.db.query<ErrandRow>(
    `SELECT * FROM errands WHERE account_id = $1 AND state <> 'draft' AND origin = 'errand' ORDER BY created_at DESC, id LIMIT ${LIST_LIMIT}`, [accountId]);
  return rows.map((e) => ({
    id: e.id,
    title: e.content_ciphertext ? decryptContent(ctx, accountId, e.id, e.content_ciphertext)?.title ?? null : null,
    state: e.state,
    createdAt: iso(e.created_at),
    finishedAt: iso(e.finished_at),
    failure: e.failure,
    ...(e.progress ? { progress: e.progress } : {}),
  }));
}

// ---------- cancel ----------

/**
 * A draft is deleted (it was never approved); a queued errand is cancelled and never starts; a
 * running one is marked and the runner stops at its next step. Cancelling again is fine.
 */
export async function cancelErrand(ctx: ErrandContext, accountId: string, id: string) {
  const now = ctx.now();
  return inTransaction(ctx.db, async (c) => {
    const { rows } = await c.query<{ state: string }>("SELECT state FROM errands WHERE id = $1 AND account_id = $2 FOR UPDATE", [id, accountId]);
    const e = rows[0];
    if (!e) return refuse({ status: 404, error: "not_found" });
    switch (e.state) {
      case "draft":
        await c.query("DELETE FROM errands WHERE id = $1", [id]);
        return { ok: "deleted" as const };
      case "queued":
        await c.query("UPDATE errands SET state = 'cancelled', finished_at = $2 WHERE id = $1", [id, now]);
        return { ok: "cancelled" as const };
      case "running":
        await c.query("UPDATE errands SET cancel_requested_at = coalesce(cancel_requested_at, $2) WHERE id = $1", [id, now]);
        return { ok: "stopping" as const };
      case "cancelled":
        return { ok: "cancelled" as const };
      default:
        return refuse({ status: 409, error: "not_cancellable", state: e.state });
    }
  });
}

// ---------- ack and delete ----------

type Item = "words" | "brief" | "title" | "result";

export async function writeReceipts(c: Q, accountId: string, id: string, items: Item[], reason: "acked" | "expired" | "deleted", now: Date) {
  for (const item of items) {
    await c.query(
      "INSERT INTO errand_deletions (id, account_id, errand_id, item, reason, deleted_at) VALUES ($1, $2, $3, $4, $5, $6)",
      [randomUUID(), accountId, id, item, reason, now]);
  }
}

export async function receiptsFor(c: Q, id: string) {
  const { rows } = await c.query<{ item: string; reason: string; deleted_at: Date }>(
    "SELECT item, reason, deleted_at FROM errand_deletions WHERE errand_id = $1 ORDER BY deleted_at, item", [id]);
  return rows.map((r) => ({ what: r.item, reason: r.reason, deletedAt: r.deleted_at.toISOString() }));
}

/** Wipes the words, brief, title and result of one errand row (already locked) and writes the receipts. */
export async function wipeContent(c: Q, accountId: string, id: string, hadResult: boolean, reason: "acked" | "expired", now: Date) {
  const { rowCount } = await c.query(
    `UPDATE errands SET content_ciphertext = NULL, content_key_version = NULL, content_deleted_at = $2,
       result_ciphertext = NULL, result_key_version = NULL,
       acknowledged_at = CASE WHEN $3 THEN $2::timestamptz ELSE acknowledged_at END
     WHERE id = $1 AND content_ciphertext IS NOT NULL`, [id, now, reason === "acked"]);
  if (rowCount) await writeReceipts(c, accountId, id, hadResult ? ["words", "brief", "title", "result"] : ["words", "brief", "title"], reason, now);
  return (rowCount ?? 0) > 0;
}

/**
 * The app saved the result on the iPhone: the server deletes the words, brief, title and result and
 * keeps the id, state and times. Says what it deleted. Idempotent with the same digest.
 */
export async function ackErrand(ctx: ErrandContext, accountId: string, id: string, resultDigestHex: string) {
  const now = ctx.now();
  return inTransaction(ctx.db, async (c) => {
    const { rows } = await c.query<{ state: string; result_digest: Buffer | null; result_ciphertext: Buffer | null; acknowledged_at: Date | null }>(
      "SELECT state, result_digest, result_ciphertext, acknowledged_at FROM errands WHERE id = $1 AND account_id = $2 FOR UPDATE", [id, accountId]);
    const e = rows[0];
    if (!e) return refuse({ status: 404, error: "not_found" });
    if (e.state !== "done" || !e.result_digest) return refuse({ status: 409, error: "no_result", state: e.state });
    if (!sameBytes(e.result_digest, Buffer.from(resultDigestHex, "hex"))) return refuse({ status: 409, error: "result_mismatch" });
    if (e.result_ciphertext) await wipeContent(c, accountId, id, true, "acked", now);
    else if (!e.acknowledged_at) await c.query("UPDATE errands SET acknowledged_at = $2 WHERE id = $1", [id, now]);
    return { deletions: await receiptsFor(c, id) };
  });
}

/** Deletes the row. A running errand notices at its next step and stops; nothing is stored or pushed. */
export async function deleteErrand(ctx: ErrandContext, accountId: string, id: string) {
  const now = ctx.now();
  return inTransaction(ctx.db, async (c) => {
    const { rows } = await c.query<{ content_ciphertext: Buffer | null; result_ciphertext: Buffer | null }>(
      "SELECT content_ciphertext, result_ciphertext FROM errands WHERE id = $1 AND account_id = $2 FOR UPDATE", [id, accountId]);
    const e = rows[0];
    if (!e) return refuse({ status: 404, error: "not_found" });
    if (e.content_ciphertext) {
      await writeReceipts(c, accountId, id, e.result_ciphertext ? ["words", "brief", "title", "result"] : ["words", "brief", "title"], "deleted", now);
    }
    await c.query("DELETE FROM errands WHERE id = $1", [id]);
    return { ok: true as const };
  });
}

// ---------- tasks ----------

/** The title and brief the caller left out come from the words and the language; nothing else is added or changed. */
function completeTask(b: { words: string; brief?: string; title?: string; language: string; speed: TaskSpeed; context?: StoredContent["context"] }): StoredContent {
  return {
    words: b.words, brief: b.brief ?? derivedBrief(b.language), title: b.title ?? derivedTitle(b.words),
    language: b.language, speed: b.speed, ...(b.context ? { context: b.context } : {}),
  };
}

/** The names of the fields of a task request that hold a link (ADR-703), as given: a field the caller left out isn't checked. */
function taskLinks(b: { words: string; brief?: string; title?: string; context?: StoredContent["context"] }): string[] {
  const texts = Object.fromEntries([
    ["words", b.words], ["brief", b.brief], ["title", b.title], ...contextTexts(b.context),
  ]) as Record<string, string | undefined>;
  return textLinkFields(texts);
}

export interface TaskStarted { id: string; state: "queued" | "running"; speed: TaskSpeed; revision: number; duplicate: boolean }

/**
 * Creates and queues one task in the caller's transaction, after the caps took their place. If the same task is
 * already open for this account, that one is returned and nothing is created or counted (`duplicate`).
 */
async function startTask(c: pg.PoolClient, ctx: ErrandContext, accountId: string, content: StoredContent, now: Date,
  from?: { id: string; revision: number }): Promise<{ started: TaskStarted } | { refusal: Refusal }> {
  const digest = contentDigest(content);
  const speed = content.speed ?? "deep";
  const same = await openDuplicate(c, accountId, digest);
  if (same) return { started: same };
  const reserved = await reserveSlot(c, ctx, accountId, speed, now, { task: true, ignoreStopping: from !== undefined });
  if (reserved) return refuse(reserved);
  const id = randomUUID();
  const revision = (from?.revision ?? 0) + 1;
  await c.query(
    `INSERT INTO errands (id, account_id, state, language, content_key_version, content_ciphertext, payload_digest, created_at, expires_at, approved_at,
                          origin, speed, revision, supersedes)
     VALUES ($1, $2, 'queued', $3, $4, $5, $6, $7, $7::timestamptz + interval '10 minutes', $7, 'task', $8, $9, $10)`,
    [id, accountId, content.language, ctx.cipher.keyVersion, ctx.cipher.encrypt(contentJson(content), contentAad(accountId, id)),
      digest, now, speed, revision, from?.id ?? null]);
  return { started: { id, state: "queued", speed, revision, duplicate: false } };
}

/** The open task (queued or running, not being stopped) with exactly this content, if there is one. */
async function openDuplicate(c: pg.PoolClient, accountId: string, digest: Buffer): Promise<TaskStarted | undefined> {
  const { rows } = await c.query<{ id: string; state: "queued" | "running"; speed: TaskSpeed; revision: number }>(
    `SELECT id, state, speed, revision FROM errands
     WHERE account_id = $1 AND origin = 'task' AND payload_digest = $2 AND state IN ('queued', 'running') AND cancel_requested_at IS NULL
     ORDER BY created_at LIMIT 1`, [accountId, digest]);
  return rows[0] ? { ...rows[0], duplicate: true } : undefined;
}

const TASK_LOCK = "SELECT pg_advisory_xact_lock(hashtext('errands:' || $1))";

/** POST /v1/tasks: validates, takes a place under the caps, and queues the task. No approval step (see the top of this file). */
export async function createTask(ctx: ErrandContext, accountId: string, body: unknown) {
  if (!ctx.enabled) return refuse({ status: 503, error: "errands_disabled" });
  const parsed = taskBody.safeParse(body);
  if (!parsed.success) return refuse({ status: 400, error: "invalid_request", fields: parsed.error.issues.map((i) => i.path.join(".")) });
  const links = taskLinks(parsed.data);
  if (links.length) return refuse({ status: 400, error: "invalid_request", fields: links });
  const content = completeTask(parsed.data);
  const now = ctx.now();
  const r = await inTransaction(ctx.db, async (c) => {
    await c.query(TASK_LOCK, [accountId]);
    return startTask(c, ctx, accountId, content, now);
  });
  if ("refusal" in r) return r;
  ctx.log(r.started.duplicate ? "task repeated; the open one returned" : "task queued", { errandId: r.started.id, speed: r.started.speed });
  return r;
}

/**
 * POST /v1/tasks/:id/revise: the user changed their mind about a task. The old one stops (a queued one is cancelled, a
 * running one is asked to stop) and a result nobody has had is dropped, so an old answer can't be spoken after the new
 * request; the new one is a task of its own with `supersedes` pointing at the old. Asking for exactly what is already open
 * changes nothing.
 */
export async function reviseTask(ctx: ErrandContext, accountId: string, id: string, body: unknown) {
  if (!ctx.enabled) return refuse({ status: 503, error: "errands_disabled" });
  const parsed = reviseBody.safeParse(body);
  if (!parsed.success) return refuse({ status: 400, error: "invalid_request", fields: parsed.error.issues.map((i) => i.path.join(".")) });
  const links = taskLinks(parsed.data);
  if (links.length) return refuse({ status: 400, error: "invalid_request", fields: links });
  const now = ctx.now();
  const r = await inTransaction(ctx.db, async (c) => {
    await c.query(TASK_LOCK, [accountId]);
    const { rows } = await c.query<{ state: string; language: string; speed: TaskSpeed; revision: number; delivery: string }>(
      "SELECT state, language, speed, revision, delivery FROM errands WHERE id = $1 AND account_id = $2 AND origin = 'task' FOR UPDATE", [id, accountId]);
    const old = rows[0];
    if (!old) return refuse({ status: 404, error: "not_found" });
    const language = parsed.data.language ?? old.language;
    const content = completeTask({ ...parsed.data, language, speed: parsed.data.speed ?? old.speed });
    // Exactly what is already open: nothing stops and nothing starts.
    const same = await openDuplicate(c, accountId, contentDigest(content));
    if (same) return { started: same };
    // The old task stops first, so its place isn't counted against its replacement; a refusal rolls all of it back.
    if (old.state === "queued") {
      await c.query("UPDATE errands SET state = 'cancelled', finished_at = $2, delivery = 'dropped' WHERE id = $1", [id, now]);
    } else if (old.state === "running") {
      await c.query("UPDATE errands SET cancel_requested_at = coalesce(cancel_requested_at, $2), delivery = 'dropped' WHERE id = $1", [id, now]);
    } else if (old.state === "done" && old.delivery === "pending") {
      await c.query("UPDATE errands SET delivery = 'dropped' WHERE id = $1", [id]);
    }
    const started = await startTask(c, ctx, accountId, content, now, { id, revision: old.revision });
    if ("refusal" in started) throw new RolledBack(started.refusal);
    return started;
  }).catch((err: unknown) => {
    if (err instanceof RolledBack) return refuse(err.refusal);
    throw err;
  });
  if ("started" in r && !r.started.duplicate) ctx.log("task revised", { errandId: r.started.id, supersedes: id, revision: r.started.revision });
  return r;
}

/** Thrown inside a transaction to roll it back and carry the refusal out (a refused revision changes nothing). */
class RolledBack extends Error {
  constructor(readonly refusal: Refusal) { super("rolled back"); }
}

/**
 * POST /v1/tasks/:id/delivered: the app says the user has had the result of a task, by voice or on screen. Idempotent.
 * A result already dropped (a newer revision replaced it) answers 409 stale_result: it must not be spoken.
 */
export async function markDelivered(ctx: ErrandContext, accountId: string, id: string, how: "spoken" | "seen") {
  const now = ctx.now();
  return inTransaction(ctx.db, async (c) => {
    const { rows } = await c.query<{ state: string; delivery: string }>(
      "SELECT state, delivery FROM errands WHERE id = $1 AND account_id = $2 AND origin = 'task' FOR UPDATE", [id, accountId]);
    const e = rows[0];
    if (!e) return refuse({ status: 404, error: "not_found" });
    if (e.delivery === "dropped") return refuse({ status: 409, error: "stale_result" });
    if (e.state !== "done" && e.state !== "failed") return refuse({ status: 409, error: "no_result", state: e.state });
    if (e.delivery === "pending") {
      await c.query("UPDATE errands SET delivery = $2, delivered_at = $3 WHERE id = $1", [id, how, now]);
      return { delivery: how };
    }
    return { delivery: e.delivery as "spoken" | "seen" };
  });
}

export async function getTask(ctx: ErrandContext, accountId: string, id: string) {
  const { rows } = await ctx.db.query<ErrandRow>("SELECT * FROM errands WHERE id = $1 AND account_id = $2 AND origin = 'task'", [id, accountId]);
  return rows[0] ? view(ctx, rows[0]) : undefined;
}

/**
 * Newest first. With `pending`, only finished tasks nobody has had yet, each with its result, so the app can say what is
 * waiting without a call per task. Without it, a short row per task.
 */
export async function listTasks(ctx: ErrandContext, accountId: string, opts: { pending?: boolean } = {}) {
  const { rows } = await ctx.db.query<ErrandRow>(
    `SELECT * FROM errands WHERE account_id = $1 AND origin = 'task'
       ${opts.pending ? "AND state IN ('done', 'failed') AND delivery = 'pending'" : ""}
     ORDER BY created_at DESC, id LIMIT ${LIST_LIMIT}`, [accountId]);
  if (opts.pending) return rows.map((e) => view(ctx, e));
  return rows.map((e) => ({
    id: e.id,
    title: e.content_ciphertext ? decryptContent(ctx, accountId, e.id, e.content_ciphertext)?.title ?? null : null,
    state: e.state,
    speed: e.speed,
    revision: e.revision,
    ...(e.supersedes ? { supersedes: e.supersedes } : {}),
    delivery: e.delivery,
    createdAt: iso(e.created_at),
    finishedAt: iso(e.finished_at),
    failure: e.failure,
    ...(e.progress ? { progress: e.progress } : {}),
  }));
}
