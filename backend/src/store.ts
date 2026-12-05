import { createHash, randomBytes, randomUUID } from "node:crypto";
import type { ConnectionReason, ConnectionStatus, Receipt } from "./contracts.js";
import { type Database, type DatabaseOptions, openDatabase, type Queryable, SCHEMA } from "./db.js";
import type { DocumentSeal } from "./documents.js";
import { AppError } from "./errors.js";
import { SEAL_OVERHEAD } from "./memory/crypto.js";
import { requestCredential } from "./requestCredential.js";
import type { LedgerEvent } from "./usageLedger.js";

/** How long a document Doddy made is kept: 30 days since 25 Nov 2026 (a week before, ADR-564). The web list says so. */
export const DOCUMENT_KEPT_DAYS = 30;

/**
 * Small durable store (Postgres, ADR-525). Holds only what the backend needs: the internal-user →
 * Composio-user mapping, connection attempts, one connection per user, sanitized receipts, usage
 * counters and confirmation approvals. No calendar content, memories, chat or contacts.
 * Ownership changes, nonce consumption and usage reservations run inside SERIALIZABLE transactions.
 */

export interface AttemptRow {
  attempt_id: string;
  user_id: string;
  provider: string;
  auth_config_id: string;
  pending_connection_id: string | null;
  nonce_hash: string;
  created_at: number;
  expires_at: number;
  consumed_at: number | null;
  status_checks: number;
}

export interface ConnectionRow {
  user_id: string;
  provider: string;
  connection_id: string;
  status: ConnectionStatus;
  reason: ConnectionReason | null;
  account_label: string | null;
  scopes_json: string | null;
  connected_at: number;
  last_checked_at: number | null;
}

/** What the owner panel showed (`owner_audit.action`): the totals, the list of accounts, or one account's own Logbook. */
export type OwnerAction = "overview" | "accounts" | "account_logbook";

/** A remote connection Doddy queued for removal, and whose it is. */
export interface QueuedCleanup {
  connectionId: string;
  userId: string;
  provider: string;
}

/** One account's Claude calls for one feature and model (`claudeUsageByAccount`). Cost is nano-US-dollars. */
export interface ClaudeUsageSummary {
  feature: string;
  model: string;
  calls: number;
  failedCalls: number;
  retryCalls: number;
  unknownUsageCalls: number;
  unpricedCalls: number;
  inputTokens: number;
  outputTokens: number;
  cacheCreationTokens: number;
  cacheReadTokens: number;
  costNanoUsd: number;
}

export interface CleanupRow {
  connection_id: string;
  user_id: string;
  provider: string;
  state: "pending" | "failed";
  attempts: number;
  last_error: string | null;
  created_at: number;
  /** When the sweep may try again (ms); null: at the next sweep. */
  next_try_at: number | null;
  /** When it was reported stuck (ms; CLEANUP_RETRY.stuckAfter failures, or no way to remove it here); null: not stuck. */
  stuck_at: number | null;
}

/** One failed try at a queued removal: what kind it is, how many tries so far, when the next is due, and whether this failure made it stuck. */
export interface CleanupFailure {
  provider: string;
  attempts: number;
  nextTryAt: number;
  /** True only on the failure that made it stuck, so it is reported once. */
  stuckNow: boolean;
  reason: string;
}

/**
 * The warning a stuck removal gets, once: its kind, tries and reason, never an id. The operator lists
 * stuck removals with `npm run cleanups:stuck` (`Store.stuckCleanups`).
 */
export function stuckCleanupLine(failure: CleanupFailure): Record<string, unknown> {
  return {
    level: "warn",
    event: "cleanup_stuck",
    provider: failure.provider,
    attempts: failure.attempts,
    reason: failure.reason,
    action:
      failure.reason === "no_remover"
        ? "This server has no way to remove this kind of account at its provider (for supabase_auth: SUPABASE_SECRET_KEY). Set it; the sweep keeps trying."
        : "A removal owed at a provider keeps failing. The sweep keeps trying; run `npm run cleanups:stuck` to see which.",
  };
}

/** What linking an account to an iPhone's earlier data did (decision 2026-11-08-required-account). */
export type AccountLinkOutcome = "linked" | "already" | "subject_taken" | "user_taken" | "account_has_data";

/** An account that took over an iPhone's data: the account (a Supabase user id), the data's user id, and when. */
export interface AccountLinkRow {
  subject: string;
  user_id: string;
  linked_at: number;
}

/** Ways into the data that ended with a link: browser sessions, Apple or Google sign-ins, joined iPhones, unused codes. */
export interface LinkEnded {
  webSessions: number;
  webIdentities: number;
  deviceJoins: number;
  pending: number;
}

const sha256 = (s: string) => createHash("sha256").update(s).digest("hex");

/**
 * Every table that holds one person's rows, by `user_id` (ADR-674). `eraseUser` empties each, in
 * this order (`users` last: attempts and connections refer to it). A test reads the live schema and
 * fails when a table with a `user_id` column is in neither this list nor `KEPT_ON_ERASE`.
 */
export const ERASED_TABLES = [
  "attempts",
  "connections",
  "receipts",
  "approvals",
  "tool_switches",
  "tool_receipts",
  "payment_receipts",
  "payments",
  "documents",
  "claude_usage",
  "web_link_codes",
  "web_sessions",
  "web_identities",
  "web_oauth_states",
  "web_link_pending",
  "web_accounts",
  "device_joins",
  "device_cutoffs",
  "account_links",
  "account_link_codes",
  "logbook_state",
  "logbook_days",
  "memory_state",
  "memory_notes",
  "memory_conversations",
  "message_threads",
  "invite_devices",
  "users",
] as const;

/**
 * `user_id` tables erasure keeps on purpose, and why. None holds anything the person said or did:
 * - `cleanups`: a removal still owed at the provider (a connection id and its kind). It goes when the
 *   provider confirms; until then it is what lets the hourly sweep keep trying.
 * - `device_owner`: who this server belongs to. Clearing it would let the next caller claim it
 *   (ADR-563); the same iPhone signs in again to the same id and is still the owner.
 * - `token_floor`: one number per person, the second before which their earlier sign-in tokens no
 *   longer work (ADR-709). It is written by the erasure itself; deleting it would bring back the
 *   very tokens the person just cut off. It is also the erasure's tombstone: a request let in before
 *   the cut-off can't write the person's rows back (`refuseIfCutOff`). It is dropped once every token
 *   it covers has expired.
 * Usage counters (`usage`) have no `user_id` column. A person's own counters stay until their day or
 * month is pruned: counts only, and erasing must not reset a daily cap. Server-wide ones are never touched.
 */
export const KEPT_ON_ERASE = ["cleanups", "device_owner", "token_floor"] as const;

/** The `cleanups.provider` of a Supabase Auth user owed a removal (a linked Google or Apple sign-in, ADR-818). */
export const SUPABASE_AUTH_CLEANUP = "supabase_auth";

/**
 * The `cleanups.provider` of a copy of a person's document at Anthropic (`connection_id` is the file id,
 * nothing else about it). Written when the file is first seen, removed only when the provider confirms
 * the deletion, and kept through account erasure until then (`KEPT_ON_ERASE`).
 */
export const ANTHROPIC_FILE_CLEANUP = "anthropic_file";

/** A device session token lives 30 days at most; a cut-off older than this covers no live token any more (ADR-709). */
const TOKEN_FLOOR_KEPT_DAYS = 31;

/**
 * The large retention deletes go this many rows per statement, so none comes near the 10 s statement_timeout (`db.ts`)
 * however big a table grows. At most `PRUNE_MAX_BATCHES` per table (per person, for the newest-200 receipts rule) in one
 * run: whatever is left goes in the next hourly run.
 */
export const PRUNE_BATCH = 5_000;
const PRUNE_MAX_BATCHES = 100;

/**
 * What `eraseUser` did: rows deleted per table, rows still found after (0 when complete), removals
 * owed, and the second (since 1970) before which the person's earlier sign-in tokens stopped working.
 */
export interface UserErasure {
  deleted: Record<(typeof ERASED_TABLES)[number], number>;
  remaining: number;
  cleanups: QueuedCleanup[];
  tokensValidAfter: number;
  /** The Supabase users behind the account, queued for removal there and cut off here (decision 2026-11-08-required-account). */
  subjects: string[];
}

/**
 * The hourly sweep's retry of queued remote removals (each one is a live grant at a provider, or a
 * Supabase user with a name and email, so it is never given up):
 * - only rows older than five minutes (`afterMs`: a request may still be working on a newer one);
 * - at most 20 a sweep, the most overdue first;
 * - after each failure the next try waits longer: 5 minutes, then twice as long each time, at most a
 *   day (`retryDelayMs`). The sweep runs hourly, so the first few tries are an hour apart, then 3, 5,
 *   11 and 21 hours, then daily. There is no last try;
 * - after `stuckAfter` failures (about 15 hours of failing) a row is reported stuck once (`cleanup_stuck`
 *   in the log, `stuck_at` for `npm run cleanups:stuck`), and keeps being retried.
 */
export const CLEANUP_RETRY = { afterMs: 5 * 60_000, perSweep: 20, firstDelayMs: 5 * 60_000, maxDelayMs: 24 * 3_600_000, stuckAfter: 8 } as const;

/** How long after its `failures`-th failure a queued removal is tried again. */
export function retryDelayMs(failures: number): number {
  return Math.min(CLEANUP_RETRY.maxDelayMs, CLEANUP_RETRY.firstDelayMs * 2 ** Math.max(0, failures - 1));
}

/**
 * The schema, idempotent. Timestamps are milliseconds since 1970 (BIGINT). `seq` gives receipts a
 * stable order for rows written in the same millisecond.
 */
export const SCHEMA_SQL = `
  CREATE TABLE IF NOT EXISTS users (
    user_id TEXT PRIMARY KEY,
    composio_user_id TEXT NOT NULL UNIQUE,
    created_at BIGINT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS attempts (
    attempt_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users(user_id),
    provider TEXT NOT NULL,
    auth_config_id TEXT NOT NULL,
    pending_connection_id TEXT,
    nonce_hash TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    consumed_at BIGINT,
    status_checks INTEGER NOT NULL DEFAULT 0
  );
  CREATE INDEX IF NOT EXISTS attempts_open ON attempts(user_id, provider) WHERE consumed_at IS NULL;
  CREATE TABLE IF NOT EXISTS connections (
    user_id TEXT NOT NULL REFERENCES users(user_id),
    provider TEXT NOT NULL,
    connection_id TEXT NOT NULL UNIQUE,
    status TEXT NOT NULL,
    reason TEXT,
    account_label TEXT,
    scopes_json TEXT,
    connected_at BIGINT NOT NULL,
    last_checked_at BIGINT,
    PRIMARY KEY (user_id, provider)
  );
  CREATE TABLE IF NOT EXISTS cleanups (
    connection_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('pending', 'failed')),
    attempts INTEGER NOT NULL,
    last_error TEXT,
    created_at BIGINT NOT NULL
  );
  -- Retried without a last try (CLEANUP_RETRY): when the next try is due, and when it was reported stuck.
  ALTER TABLE cleanups ADD COLUMN IF NOT EXISTS next_try_at BIGINT;
  ALTER TABLE cleanups ADD COLUMN IF NOT EXISTS stuck_at BIGINT;
  CREATE TABLE IF NOT EXISTS receipts (
    operation_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    body TEXT NOT NULL,
    seq BIGINT GENERATED ALWAYS AS IDENTITY
  );
  CREATE INDEX IF NOT EXISTS receipts_user ON receipts(user_id, created_at);
  CREATE TABLE IF NOT EXISTS usage (
    counter TEXT NOT NULL,
    period TEXT NOT NULL,
    count INTEGER NOT NULL,
    PRIMARY KEY (counter, period)
  );
  CREATE TABLE IF NOT EXISTS approvals (
    approval_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    capability TEXT NOT NULL,
    account_id TEXT NOT NULL,
    args_digest TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    consumed_at BIGINT,
    outcome TEXT,
    external_id TEXT,
    finished_at BIGINT
  );
  CREATE INDEX IF NOT EXISTS approvals_writes ON approvals(user_id, capability, args_digest, finished_at);
  ALTER TABLE approvals ADD COLUMN IF NOT EXISTS started_at BIGINT;
  ALTER TABLE approvals ADD COLUMN IF NOT EXISTS request_digest TEXT;
  ALTER TABLE approvals ADD COLUMN IF NOT EXISTS result_word TEXT;
  ALTER TABLE approvals ADD COLUMN IF NOT EXISTS result_summary TEXT;
  CREATE TABLE IF NOT EXISTS tool_switches (
    user_id TEXT NOT NULL,
    tool TEXT NOT NULL,
    enabled INTEGER NOT NULL,
    changed_at BIGINT NOT NULL,
    PRIMARY KEY (user_id, tool)
  );
  CREATE TABLE IF NOT EXISTS tool_receipts (
    operation_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    body TEXT NOT NULL,
    seq BIGINT GENERATED ALWAYS AS IDENTITY
  );
  CREATE INDEX IF NOT EXISTS tool_receipts_user ON tool_receipts(user_id, created_at);
  CREATE TABLE IF NOT EXISTS payment_receipts (
    operation_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    body TEXT NOT NULL,
    seq BIGINT GENERATED ALWAYS AS IDENTITY
  );
  CREATE INDEX IF NOT EXISTS payment_receipts_user ON payment_receipts(user_id, created_at);
  -- One row per payment attempt, written BEFORE anything is sent, so a crash leaves a visible
  -- "unconfirmed" row instead of nothing. Host and amount only: never the page path or query.
  CREATE TABLE IF NOT EXISTS payments (
    payment_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    host TEXT NOT NULL,
    amount BIGINT NOT NULL,
    network TEXT NOT NULL,
    url_hash TEXT NOT NULL,
    valid_before BIGINT NOT NULL,
    status TEXT NOT NULL,
    transaction_hash TEXT
  );
  CREATE INDEX IF NOT EXISTS payments_user ON payments(user_id, created_at);
  CREATE TABLE IF NOT EXISTS device_owner (
    slot INTEGER PRIMARY KEY CHECK (slot = 1),
    user_id TEXT NOT NULL,
    claimed_at BIGINT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS token_floor (
    user_id TEXT PRIMARY KEY,
    valid_after BIGINT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS invite_devices (
    code_id TEXT NOT NULL,
    user_id TEXT NOT NULL,
    first_used_at BIGINT NOT NULL,
    PRIMARY KEY (code_id, user_id)
  );
  CREATE TABLE IF NOT EXISTS documents (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    status TEXT NOT NULL,
    name TEXT NOT NULL,
    mime TEXT NOT NULL,
    body BYTEA,
    created_at BIGINT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS documents_user ON documents(user_id, created_at);
  CREATE TABLE IF NOT EXISTS web_link_codes (
    code_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    consumed_at BIGINT
  );
  CREATE TABLE IF NOT EXISTS web_accounts (
    user_id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    created_at BIGINT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS web_signup_pending (
    code_hash TEXT PRIMARY KEY,
    identity_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    consumed_at BIGINT
  );
  -- Decision 2026-11-08-required-account: a Doddy account (a Supabase user, \`subject\`) that took over
  -- an iPhone's earlier data (\`user_id\`, the device's own user id), one each way and never merged.
  CREATE TABLE IF NOT EXISTS account_links (
    subject TEXT PRIMARY KEY,
    user_id TEXT NOT NULL UNIQUE,
    linked_at BIGINT NOT NULL
  );
  -- A one-time code the iPhone's own device session asked for (\`POST /v1/account/link-device/start\`),
  -- so an account takes over that iPhone's data only when the iPhone itself started it a moment ago.
  -- Only its hash is kept. The link uses it up, and an unused one goes when it expires.
  CREATE TABLE IF NOT EXISTS account_link_codes (
    code_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS account_link_codes_user ON account_link_codes(user_id);
  CREATE TABLE IF NOT EXISTS device_joins (
    device_user_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    created_at BIGINT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS device_joins_user ON device_joins(user_id);
  -- Decision 2026-11-12-account-and-device-tokens (c): every iPhone that signed in with its device id, kept so its account
  -- can list it and revoke it. Ids and times only: no token, no hash of one, no content. device_id is random and is what a
  -- token and the list name. device_user_id is the iPhone's own user id. The account it uses now is its join in device_joins
  -- (while that is on), else its own user id. revoked_at is set once and never cleared: a revoked iPhone stays revoked
  CREATE TABLE IF NOT EXISTS devices (
    device_id TEXT PRIMARY KEY,
    device_user_id TEXT NOT NULL UNIQUE,
    first_seen_at BIGINT NOT NULL,
    last_seen_at BIGINT NOT NULL,
    revoked_at BIGINT
  );
  -- Decision 2026-11-12-one-token-per-server: an iPhone's account session (POST /v1/session/account) is a row here too.
  -- account_id is the Doddy account (its Supabase user id) the session is for, null for a row the device sign-in made. For an
  -- account row device_user_id is derived from the account and the device id together, so one iPhone has one row per account
  -- and never shares a row with the device-session path. Ids and times only, as above
  ALTER TABLE devices ADD COLUMN IF NOT EXISTS account_id TEXT;
  CREATE INDEX IF NOT EXISTS devices_account ON devices(account_id) WHERE account_id IS NOT NULL;
  -- One number per account: the second before which a device token that names no iPhone (one made before iPhones were
  -- stored, 30 days at most) no longer works. Written by a revoke and by an unlink that ends joins. Dropped after 31 days
  CREATE TABLE IF NOT EXISTS device_cutoffs (
    user_id TEXT PRIMARY KEY,
    valid_after BIGINT NOT NULL
  );
  -- The linked sign-in a join was made with (a web_identities id, null for a join made before this was kept) and when the
  -- join was last made. A join lasts DODDY_DEVICE_JOIN_DAYS from then unless the iPhone signs in with it again
  ALTER TABLE device_joins ADD COLUMN IF NOT EXISTS identity_id TEXT;
  ALTER TABLE device_joins ADD COLUMN IF NOT EXISTS renewed_at BIGINT;
  -- The first start of this version over an earlier database: an iPhone that already joined an account gets its row, with
  -- first and last seen set to now, and every earlier join counts from now, so nobody is cut off the day this ships.
  -- Later starts find nothing to do. Everyone else gets a row at their next sign-in
  INSERT INTO devices (device_id, device_user_id, first_seen_at, last_seen_at)
    SELECT gen_random_uuid()::text, device_user_id, (extract(epoch FROM now()) * 1000)::bigint, (extract(epoch FROM now()) * 1000)::bigint
    FROM device_joins WHERE renewed_at IS NULL
    ON CONFLICT (device_user_id) DO NOTHING;
  UPDATE device_joins SET renewed_at = (extract(epoch FROM now()) * 1000)::bigint WHERE renewed_at IS NULL;
  CREATE TABLE IF NOT EXISTS web_link_pending (
    code_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    identity_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    intent TEXT NOT NULL DEFAULT 'link',
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    consumed_at BIGINT
  );
  CREATE INDEX IF NOT EXISTS web_link_codes_user ON web_link_codes(user_id);
  CREATE TABLE IF NOT EXISTS web_sessions (
    session_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    browser TEXT NOT NULL,
    os TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    last_seen_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    revoked_at BIGINT
  );
  CREATE INDEX IF NOT EXISTS web_sessions_user ON web_sessions(user_id, created_at);
  CREATE TABLE IF NOT EXISTS web_identities (
    identity_id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    created_at BIGINT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS web_identities_user ON web_identities(user_id);
  CREATE TABLE IF NOT EXISTS web_oauth_states (
    state_hash TEXT PRIMARY KEY,
    user_id TEXT,
    provider TEXT NOT NULL,
    intent TEXT NOT NULL,
    return_to TEXT NOT NULL,
    verifier TEXT NOT NULL,
    created_at BIGINT NOT NULL,
    expires_at BIGINT NOT NULL,
    consumed_at BIGINT
  );
  CREATE TABLE IF NOT EXISTS logbook_state (
    user_id TEXT PRIMARY KEY,
    enabled BOOLEAN NOT NULL,
    changed_at BIGINT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS logbook_days (
    user_id TEXT NOT NULL,
    day TEXT NOT NULL CHECK (day ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'),
    summary TEXT NOT NULL,
    received_at BIGINT NOT NULL,
    PRIMARY KEY (user_id, day)
  );
  CREATE TABLE IF NOT EXISTS memory_state (
    user_id TEXT PRIMARY KEY,
    notes BOOLEAN NOT NULL,
    conversations BOOLEAN NOT NULL,
    changed_at BIGINT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS memory_notes (
    user_id TEXT NOT NULL,
    note_id TEXT NOT NULL CHECK (note_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    key_version SMALLINT NOT NULL,
    ciphertext BYTEA NOT NULL,
    captured_at BIGINT,
    received_at BIGINT NOT NULL,
    PRIMARY KEY (user_id, note_id)
  );
  CREATE TABLE IF NOT EXISTS memory_conversations (
    user_id TEXT NOT NULL,
    conversation_id TEXT NOT NULL CHECK (conversation_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    started_at BIGINT NOT NULL,
    ended_at BIGINT NOT NULL,
    turn_count INTEGER NOT NULL,
    key_version SMALLINT NOT NULL,
    ciphertext BYTEA NOT NULL,
    received_at BIGINT NOT NULL,
    PRIMARY KEY (user_id, conversation_id)
  );
  CREATE INDEX IF NOT EXISTS memory_conversations_started ON memory_conversations(user_id, started_at);
  CREATE INDEX IF NOT EXISTS memory_conversations_age ON memory_conversations(started_at);
  CREATE INDEX IF NOT EXISTS memory_notes_age ON memory_notes(received_at);
  CREATE TABLE IF NOT EXISTS message_threads (
    user_id TEXT PRIMARY KEY,
    key_version SMALLINT NOT NULL,
    ciphertext BYTEA NOT NULL,
    message_count INTEGER NOT NULL CHECK (message_count BETWEEN 1 AND 200),
    received_at BIGINT NOT NULL
  );
  CREATE INDEX IF NOT EXISTS message_threads_age ON message_threads(received_at);
  -- Documents encrypted at rest (decision 2026-11-12-documents-at-rest). A row with a key_version holds its file
  -- encrypted in body and its name in name_ciphertext, with name left empty. NULL: a row written before, in plain
  -- text, until the hourly sweep encrypts it (Store.sealPlaintextDocuments) or its week is over.
  ALTER TABLE documents ADD COLUMN IF NOT EXISTS key_version SMALLINT;
  ALTER TABLE documents ADD COLUMN IF NOT EXISTS name_ciphertext BYTEA;
  -- One row each time the owner panel showed something (web/owner.ts). Ids, a word for what was
  -- opened and a time only: no email, name, count, word or credential, and no column that could hold one.
  -- The ids are opaque and the rows are pruned after a year (OWNER_AUDIT_KEPT_DAYS). Account erasure does not
  -- touch them, so an erased account id can stay in a row until then (decision 2026-11-14-owner-panel-fresh-sign-in).
  -- No semicolons in these comments: SCHEMA_SQL is split on them.
  CREATE TABLE IF NOT EXISTS owner_audit (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at BIGINT NOT NULL,
    actor_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    action TEXT NOT NULL CHECK (action IN ('overview', 'accounts', 'account_logbook')),
    target_id TEXT
  );
  CREATE INDEX IF NOT EXISTS owner_audit_at ON owner_audit(at);
  CREATE TABLE IF NOT EXISTS claude_usage (
    id BIGSERIAL PRIMARY KEY,
    created_at BIGINT NOT NULL,
    user_id TEXT NOT NULL,
    provider TEXT NOT NULL,
    model TEXT NOT NULL,
    feature TEXT NOT NULL,
    request_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('initial', 'continuation', 'retry')),
    outcome TEXT NOT NULL CHECK (outcome IN ('succeeded', 'failed')),
    error_code TEXT,
    stop_reason TEXT,
    usage_known BOOLEAN NOT NULL,
    input_tokens BIGINT,
    output_tokens BIGINT,
    cache_creation_tokens BIGINT,
    cache_creation_1h_tokens BIGINT,
    cache_read_tokens BIGINT,
    cost_nano_usd BIGINT,
    price_version TEXT,
    CHECK (usage_known = (input_tokens IS NOT NULL AND output_tokens IS NOT NULL AND cache_creation_tokens IS NOT NULL AND cache_creation_1h_tokens IS NOT NULL AND cache_read_tokens IS NOT NULL)),
    CHECK (cost_nano_usd IS NULL OR usage_known)
  );
  CREATE INDEX IF NOT EXISTS claude_usage_user ON claude_usage(user_id, created_at);
  CREATE INDEX IF NOT EXISTS claude_usage_request ON claude_usage(user_id, request_id);
  CREATE INDEX IF NOT EXISTS claude_usage_age ON claude_usage(created_at);
  -- For the hourly retention deletes (Store.prune and the prune* steps), which filter on these columns alone.
  CREATE INDEX IF NOT EXISTS usage_period ON usage(period);
  CREATE INDEX IF NOT EXISTS receipts_age ON receipts(created_at);
  CREATE INDEX IF NOT EXISTS tool_receipts_age ON tool_receipts(created_at);
  CREATE INDEX IF NOT EXISTS payment_receipts_age ON payment_receipts(created_at);
  CREATE INDEX IF NOT EXISTS payments_age ON payments(created_at);
  CREATE INDEX IF NOT EXISTS documents_age ON documents(created_at);
  CREATE INDEX IF NOT EXISTS logbook_days_day ON logbook_days(day);
`;

/**
 * Row level security on the backend's schema, and no use of it by Supabase's API roles (decision
 * 2026-11-12-backend-schema-not-exposed). Run after SCHEMA_SQL on every start, in the same transaction,
 * one whole statement each (the DO blocks hold semicolons, so they aren't split like SCHEMA_SQL):
 * - every table in the schema that the backend's role owns gets row level security, with no policies
 *   and NOT forced. A table's owner isn't held to it unless it is forced, so the backend (the owner:
 *   `doddy_backend` on Supabase, `postgres` in PGlite) reads and writes as before; any other role that
 *   isn't BYPASSRLS sees no rows. Only tables without it are altered, so a start after the first changes
 *   nothing, and a table added later gets it at the next start;
 * - `anon` and `authenticated`, where they exist (Supabase; not PGlite or a plain Postgres), lose what
 *   they hold on the schema and its tables. On Supabase the schema is owned by `postgres`, so the backend's
 *   role can take back only what it granted itself; a refused change is a notice, never a failed start.
 */
export const SCHEMA_GUARDS: readonly string[] = [
  `DO $$
  DECLARE t record;
  BEGIN
    FOR t IN
      SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = '${SCHEMA}' AND c.relkind IN ('r', 'p') AND NOT c.relrowsecurity AND pg_has_role(c.relowner, 'USAGE')
    LOOP
      EXECUTE format('ALTER TABLE %I.%I ENABLE ROW LEVEL SECURITY', '${SCHEMA}', t.relname);
    END LOOP;
  END $$`,
  `DO $$
  DECLARE r text;
  BEGIN
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
      CONTINUE WHEN NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r);
      IF has_schema_privilege(r, '${SCHEMA}', 'USAGE') OR has_schema_privilege(r, '${SCHEMA}', 'CREATE') THEN
        EXECUTE format('REVOKE ALL ON SCHEMA %I FROM %I', '${SCHEMA}', r);
      END IF;
      IF EXISTS (
        SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = '${SCHEMA}' AND c.relkind IN ('r', 'p')
          AND has_table_privilege(r, c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
      ) THEN
        EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA %I FROM %I', '${SCHEMA}', r);
      END IF;
    END LOOP;
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'privileges of the API roles on the backend schema left as they were';
  END $$`,
];

/**
 * An Apple or Google sign-in linked to a Doddy account (ADR-818). `identity_id` is the Supabase Auth
 * user's UUID; one Supabase user belongs to at most one Doddy account.
 */
export interface WebIdentityRow {
  identity_id: string;
  user_id: string;
  provider: string;
  created_at: number;
}

/** A sign-in with Apple or Google in progress (ADR-818): what the callback needs, kept ten minutes, used once. */
export interface WebOAuthStateRow {
  user_id: string | null;
  provider: string;
  intent: string;
  return_to: string;
  verifier: string;
}

/** A browser signed in to Doddy Web (ADR-600). The cookie's token is stored only as a hash. */
export interface WebSessionRow {
  session_id: string;
  user_id: string;
  browser: string;
  os: string;
  created_at: number;
  last_seen_at: number;
  expires_at: number;
}

/**
 * An iPhone of an account, as the list reads it (`devices.ts`). The `join_*` columns are the join it uses the account
 * with, and null when the account is the iPhone's own.
 */
export interface DeviceListRow {
  device_id: string;
  first_seen_at: number;
  last_seen_at: number;
  revoked_at: number | null;
  join_provider: string | null;
  join_created_at: number | null;
  join_renewed_at: number | null;
}

/** What the verifier needs to know about one stored iPhone. The join is the one it has now, expired or not. */
export interface DeviceStateRow {
  device_user_id: string;
  revoked_at: number | null;
  last_seen_at: number;
  join_user_id: string | null;
  join_renewed_at: number | null;
  /** The Doddy account an account session was made for (`registerAccountDevice`); null for a row the device sign-in made. */
  account_id: string | null;
}

/** What `Store.registerAccountDevice` needs and answers (`devices.ts`). */
export interface AccountDeviceRegistration {
  /** The Doddy account (its Supabase user id). */
  accountId: string;
  /** The derived key of this account on this iPhone (`accountSession.ts`), the row's `device_user_id`. */
  deviceKey: string;
  /** A fresh random row id, used only if a row has to be made (or a revoked one replaced). */
  id: string;
  /** When, in ms. */
  now: number;
  /** The second (since 1970) the session will be dated: refused if the account was cut off at or after it. */
  issuedAt: number;
  /** Live (not revoked) iPhones one account may have. */
  maxPerAccount: number;
}
export type AccountDeviceResult = { kind: "stored"; id: string; how: "new" | "renewed" | "returned" } | { kind: "limit" } | { kind: "cut_off" };

/** What a committed change to the iPhones tells a listener (`Store.onDevicesChanged`): cut-offs just written, for this instance to apply at once. */
export interface DeviceChange {
  cutoffs: { userId: string; validAfter: number }[];
}

/** A document without its file, for lists (ADR-600). */
export interface DocumentSummaryRow {
  id: string;
  status: DocumentRow["status"];
  name: string;
  mime: string;
  size: number | null;
  created_at: number;
}

/** A note kept on request (ADR-603): its text and provenance are one encrypted blob; the rest is what the server needs to list and sweep. */
export interface MemoryNoteRow {
  note_id: string;
  key_version: number;
  ciphertext: Buffer;
  captured_at: number | null;
  received_at: number;
}

/** A conversation kept on request (ADR-603). `ciphertext` holds the language, how it ended and every turn. */
export interface MemoryConversationRow {
  conversation_id: string;
  started_at: number;
  ended_at: number;
  turn_count: number;
  key_version: number;
  ciphertext: Buffer;
  received_at: number;
}

/** The Messages copy for Doddy Web: the thread as one encrypted snapshot per user. */
export interface MessageThreadRow {
  key_version: number;
  ciphertext: Buffer;
  message_count: number;
  received_at: number;
}

/** One stored day of Logbook (ADR-602): the day, its summary as JSON text, and when the iPhone sent it. */
export interface LogbookDayRow {
  day: string;
  summary: string;
  received_at: number;
}

/** A file Claude makes for the user (ADR-564). Kept a week, then pruned. */
export interface DocumentRow {
  id: string;
  user_id: string;
  /** `working` while Claude makes it, then `ready` (with a body) or `failed`. */
  status: "working" | "ready" | "failed";
  name: string;
  mime: string;
  body: Buffer | null;
  created_at: number;
}

/** A `documents` row as stored: `key_version` set means `name_ciphertext` and `body` are encrypted. */
interface StoredDocumentRow extends DocumentRow {
  key_version: number | null;
  name_ciphertext: Buffer | null;
}

const bytes = (value: unknown): Buffer | null => (value === null || value === undefined ? null : Buffer.from(value as Uint8Array));

/** The ready database `Store.memoryForTests()` starts from, once a first store has made it. */
let memoryTemplate: Promise<Blob | undefined> | undefined;

export class Store {
  private constructor(readonly db: Database) {}

  private readonly deviceListeners = new Set<(change: DeviceChange) => void>();

  /**
   * Told once a change to which iPhones may sign in, or to which account one uses, has committed: a revoke, a join made
   * or ended, an account erased. The registry (`devices.ts`) drops what it remembered about iPhones, so the change counts
   * on the very next request. Returns the way to stop listening.
   */
  onDevicesChanged(listener: (change: DeviceChange) => void): () => void {
    this.deviceListeners.add(listener);
    return () => void this.deviceListeners.delete(listener);
  }

  private devicesChanged(cutoffs: DeviceChange["cutoffs"] = []): void {
    for (const listener of this.deviceListeners) {
      try {
        listener({ cutoffs });
      } catch {
        // What a listener does with the news can't undo a change that has committed.
      }
    }
  }

  /** Encrypts documents' names and files (decision 2026-11-12-documents-at-rest). Null: no files are made or read. */
  private documentSeal: DocumentSeal | null = null;

  /** Set once at start with the memory key (DODDY_MEMORY_KEY). Without it the server makes no files. */
  sealDocumentsWith(seal: DocumentSeal | null): void {
    this.documentSeal = seal;
  }

  /** Whether files can be made here: only encrypted, so only with the key. */
  get keepsDocuments(): boolean {
    return this.documentSeal !== null;
  }

  /** One round trip to the database, for `GET /v1/health`. Throws when the database doesn't answer. */
  async ping(): Promise<void> {
    await this.db.query("SELECT 1");
  }

  /** Opens the database and makes sure every table exists, with row level security on (SCHEMA_GUARDS). */
  static async open(options: DatabaseOptions): Promise<Store> {
    const db = await openDatabase(options);
    try {
      // A database started from a template already holds the schema and its guards.
      if (!options.template) {
        await db.transaction(async (tx) => {
          for (const statement of SCHEMA_SQL.split(";").map((s) => s.trim()).filter(Boolean)) await tx.query(statement);
          for (const statement of SCHEMA_GUARDS) await tx.query(statement);
        });
      }
    } catch (error) {
      await db.close().catch(() => {});
      throw error;
    }
    return new Store(db);
  }

  /** A fresh in-memory store (tests, mock mode). */
  static memory(): Promise<Store> {
    return Store.open({});
  }

  /**
   * A fresh in-memory store for tests, the same as `memory()` but quicker after the first one: opening
   * PGlite and applying the schema took about 1.7 s a store, so the first store in a process keeps a
   * copy of the ready database and every later one starts from that copy (about 0.3 s). Each store is
   * still its own database; nothing is shared between them. Not for mock mode: it keeps the copy
   * (about 40 MB) for the life of the process.
   */
  static memoryForTests(): Promise<Store> {
    if (memoryTemplate === undefined) {
      // The first caller builds the template; callers meanwhile wait for it (or fall back to a full open).
      let settle!: (template: Blob | undefined) => void;
      memoryTemplate = new Promise<Blob | undefined>((resolve) => (settle = resolve));
      return Store.open({}).then(
        async (store) => {
          settle(await store.db.dump?.().catch(() => undefined));
          return store;
        },
        (error: unknown) => {
          settle(undefined);
          memoryTemplate = undefined;
          throw error;
        },
      );
    }
    return memoryTemplate.then((template) => Store.open(template ? { template } : {}));
  }

  private isClosed = false;

  /** True once `close` was called: the hourly housekeeping then stops quietly (`housekeeping.ts`). */
  get closed(): boolean {
    return this.isClosed;
  }

  close(): Promise<void> {
    this.isClosed = true;
    return this.db.close();
  }

  private async one<T>(q: Queryable, sql: string, params: readonly unknown[]): Promise<T | null> {
    return ((await q.query<T>(sql, params)).rows[0] as T | undefined) ?? null;
  }

  /**
   * Refuses a write for `userId` made by a request whose sign-in dates from before the person's cut-off
   * second, i.e. a request let in just before their account was deleted (`requestCredential.ts`): the
   * same answer as a token past its cut-off. It runs inside the write's own SERIALIZABLE transaction,
   * so a deletion committing at the same moment either is seen here or sees the write and deletes it.
   * A write with no request around it (a sweep, a test) or for someone else isn't checked.
   */
  private async refuseIfCutOff(q: Queryable, userId: string): Promise<void> {
    const credential = requestCredential.getStore();
    if (!credential || credential.userId !== userId) return;
    const row = await this.one<{ valid_after: number }>(q, "SELECT valid_after FROM token_floor WHERE user_id = $1", [userId]);
    if (row && credential.issuedAt < row.valid_after) throw new AppError("unauthenticated");
  }

  // ------------------------------------------------------------ identity

  /** Stable, random Composio user ID per internal user. Never an email, never shared. */
  composioUserId(userId: string, now: number): Promise<string> {
    return this.db.transaction(async (tx) => {
      const row = await this.one<{ composio_user_id: string }>(tx, "SELECT composio_user_id FROM users WHERE user_id = $1", [userId]);
      if (row) return row.composio_user_id;
      // A deleted person's `users` row is never made again by a request that started before the deletion.
      await this.refuseIfCutOff(tx, userId);
      const id = `doddy_${randomBytes(16).toString("hex")}`;
      await tx.query("INSERT INTO users (user_id, composio_user_id, created_at) VALUES ($1, $2, $3)", [userId, id, now]);
      return id;
    });
  }

  // ------------------------------------------------------------ attempts

  async createAttempt(input: {
    userId: string;
    provider: string;
    authConfigId: string;
    now: number;
    ttlSeconds: number;
  }): Promise<{ attemptId: string; nonce: string; expiresAt: number; superseded: QueuedCleanup[] }> {
    const attemptId = randomUUID();
    const nonce = randomBytes(32).toString("base64url");
    const expiresAt = input.now + input.ttlSeconds * 1000;
    const superseded = await this.db.transaction(async (tx) => {
      // A new attempt supersedes any unfinished one for the same user and provider. Its pending
      // connection can still be finished at the provider, so it is queued for removal now.
      const open = (await tx.query<AttemptRow>(
        "SELECT * FROM attempts WHERE user_id = $1 AND provider = $2 AND consumed_at IS NULL",
        [input.userId, input.provider],
      )).rows;
      const queued = await this.endAttempts(tx, open, input.now);
      await tx.query(
        `INSERT INTO attempts (attempt_id, user_id, provider, auth_config_id, nonce_hash, created_at, expires_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7)`,
        [attemptId, input.userId, input.provider, input.authConfigId, sha256(nonce), input.now, expiresAt],
      );
      return queued;
    });
    return { attemptId, nonce, expiresAt, superseded };
  }

  /**
   * Records the pending connection the provider made for an attempt. If the attempt ended while
   * the link was being made (a newer Connect superseded it), the connection is queued for removal
   * instead and this returns false: no one can complete it through Doddy.
   */
  setPendingConnection(attemptId: string, pendingConnectionId: string | null, now: number): Promise<boolean> {
    return this.db.transaction(async (tx) => {
      const row = await this.one<AttemptRow>(tx, "SELECT * FROM attempts WHERE attempt_id = $1", [attemptId]);
      if (!row) return false;
      if (row.consumed_at !== null) {
        if (pendingConnectionId) await this.endAttempts(tx, [{ ...row, pending_connection_id: pendingConnectionId }], now);
        return false;
      }
      await tx.query("UPDATE attempts SET pending_connection_id = $1 WHERE attempt_id = $2", [pendingConnectionId, attemptId]);
      return true;
    });
  }

  /**
   * Ends every unfinished attempt of these providers that has expired (the user never came back,
   * or came back too late) and queues its pending connection for removal. Called hourly and on a
   * completion that arrives after expiry; optionally for one user only.
   */
  async expireAttempts(now: number, providers: readonly string[], userId?: string): Promise<QueuedCleanup[]> {
    if (providers.length === 0) return [];
    return this.db.transaction(async (tx) => {
      const rows = (userId === undefined
        ? await tx.query<AttemptRow>(
            "SELECT * FROM attempts WHERE consumed_at IS NULL AND expires_at <= $1 AND provider = ANY($2::text[])",
            [now, [...providers]],
          )
        : await tx.query<AttemptRow>(
            "SELECT * FROM attempts WHERE consumed_at IS NULL AND expires_at <= $1 AND user_id = $2 AND provider = ANY($3::text[])",
            [now, userId, [...providers]],
          )).rows;
      return this.endAttempts(tx, rows, now);
    });
  }

  /**
   * Marks the attempts ended and queues each pending connection for removal, unless it is a
   * connection Doddy recorded. Every pending connection was made by Doddy for this user's own
   * Composio id, so removing it never touches anyone else's. Runs inside the caller's transaction.
   */
  private async endAttempts(tx: Queryable, rows: readonly AttemptRow[], now: number): Promise<QueuedCleanup[]> {
    const queued: QueuedCleanup[] = [];
    for (const row of rows) {
      await tx.query("UPDATE attempts SET consumed_at = $1 WHERE attempt_id = $2 AND consumed_at IS NULL", [now, row.attempt_id]);
      const connectionId = row.pending_connection_id;
      if (!connectionId) continue;
      const recorded = await this.one(tx, "SELECT 1 AS one FROM connections WHERE connection_id = $1", [connectionId]);
      if (recorded) continue;
      await this.queueCleanupIn(tx, connectionId, row.user_id, row.provider, now);
      queued.push({ connectionId, userId: row.user_id, provider: row.provider });
    }
    return queued;
  }

  /**
   * Consumes the attempt exactly once. Fails for a wrong owner, provider, nonce, an expired or
   * already-consumed attempt. All checks and the consumption happen in one transaction.
   */
  consumeAttempt(input: { attemptId: string; userId: string; provider: string; nonce: string; now: number }): Promise<AttemptRow | null> {
    return this.db.transaction(async (tx) => {
      const row = await this.one<AttemptRow>(tx, "SELECT * FROM attempts WHERE attempt_id = $1", [input.attemptId]);
      if (!row) return null;
      const valid =
        row.user_id === input.userId &&
        row.provider === input.provider &&
        row.consumed_at === null &&
        row.expires_at > input.now &&
        row.nonce_hash === sha256(input.nonce);
      if (!valid) return null;
      const changed = await tx.query(
        "UPDATE attempts SET consumed_at = $1 WHERE attempt_id = $2 AND consumed_at IS NULL",
        [input.now, input.attemptId],
      );
      return changed.rowCount === 1 ? row : null;
    });
  }

  // ------------------------------------------------------------ connections

  getConnection(userId: string, provider: string): Promise<ConnectionRow | null> {
    return this.one<ConnectionRow>(this.db, "SELECT * FROM connections WHERE user_id = $1 AND provider = $2", [userId, provider]);
  }

  async upsertConnection(row: ConnectionRow): Promise<void> {
    await this.db.transaction(async (tx) => {
      // A connection ID can belong to exactly one Doddy user.
      const owner = await this.one<{ user_id: string }>(tx, "SELECT user_id FROM connections WHERE connection_id = $1", [row.connection_id]);
      if (owner && owner.user_id !== row.user_id) throw new Error("connection owned by another user");
      await tx.query(
        `INSERT INTO connections (user_id, provider, connection_id, status, reason, account_label, scopes_json, connected_at, last_checked_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
         ON CONFLICT (user_id, provider) DO UPDATE SET
           connection_id = EXCLUDED.connection_id, status = EXCLUDED.status, reason = EXCLUDED.reason,
           account_label = EXCLUDED.account_label, scopes_json = EXCLUDED.scopes_json,
           connected_at = EXCLUDED.connected_at, last_checked_at = EXCLUDED.last_checked_at`,
        [
          row.user_id,
          row.provider,
          row.connection_id,
          row.status,
          row.reason,
          row.account_label,
          row.scopes_json,
          row.connected_at,
          row.last_checked_at,
        ],
      );
    });
  }

  async updateConnectionStatus(userId: string, provider: string, status: ConnectionStatus, reason: ConnectionReason | null, now: number): Promise<void> {
    await this.db.query(
      "UPDATE connections SET status = $1, reason = $2, last_checked_at = $3 WHERE user_id = $4 AND provider = $5",
      [status, reason, now, userId, provider],
    );
  }

  async setAccountLabel(userId: string, provider: string, label: string | null): Promise<void> {
    await this.db.query("UPDATE connections SET account_label = $1 WHERE user_id = $2 AND provider = $3", [label, userId, provider]);
  }

  /** Removes the local connection (blocking new reads at once) and queues remote cleanup, atomically. */
  removeConnectionForCleanup(userId: string, provider: string, now: number): Promise<ConnectionRow | null> {
    return this.db.transaction(async (tx) => {
      const row = await this.one<ConnectionRow>(tx, "SELECT * FROM connections WHERE user_id = $1 AND provider = $2", [userId, provider]);
      if (!row) return null;
      await tx.query("DELETE FROM connections WHERE user_id = $1 AND provider = $2", [userId, provider]);
      await this.queueCleanupIn(tx, row.connection_id, userId, provider, now);
      return row;
    });
  }

  /** Queues remote removal of a connection Doddy never recorded (e.g. a completion that failed). */
  async queueCleanup(connectionId: string, userId: string, provider: string, now: number): Promise<void> {
    await this.queueCleanupIn(this.db, connectionId, userId, provider, now);
  }

  private async queueCleanupIn(q: Queryable, connectionId: string, userId: string, provider: string, now: number): Promise<void> {
    await q.query(
      `INSERT INTO cleanups (connection_id, user_id, provider, state, attempts, last_error, created_at)
       VALUES ($1, $2, $3, 'pending', 0, NULL, $4)
       ON CONFLICT (connection_id) DO UPDATE SET
         user_id = EXCLUDED.user_id, provider = EXCLUDED.provider, state = 'pending', attempts = 0,
         last_error = NULL, created_at = EXCLUDED.created_at, next_try_at = NULL, stuck_at = NULL`,
      [connectionId, userId, provider, now],
    );
  }

  async finishCleanup(connectionId: string): Promise<void> {
    await this.db.query("DELETE FROM cleanups WHERE connection_id = $1", [connectionId]);
  }

  /**
   * One more failed try: counted, the next one put off (`retryDelayMs`), and the row marked stuck on
   * the `CLEANUP_RETRY.stuckAfter`-th failure, or at once when `errorCode` is `no_remover` (this server
   * can't remove that kind at all). Null when the row is gone (removed meanwhile).
   */
  failCleanup(connectionId: string, errorCode: string, now: number): Promise<CleanupFailure | null> {
    return this.db.transaction(async (tx) => {
      const row = await this.one<{ provider: string; attempts: number; stuck_at: number | null }>(
        tx,
        "SELECT provider, attempts, stuck_at FROM cleanups WHERE connection_id = $1",
        [connectionId],
      );
      if (!row) return null;
      const attempts = row.attempts + 1;
      const nextTryAt = now + retryDelayMs(attempts);
      const stuckNow = row.stuck_at === null && (attempts >= CLEANUP_RETRY.stuckAfter || errorCode === "no_remover");
      await tx.query(
        `UPDATE cleanups SET state = 'failed', attempts = $1, last_error = $2, next_try_at = $3, stuck_at = CASE WHEN $4::boolean THEN $5::bigint ELSE stuck_at END
         WHERE connection_id = $6`,
        [attempts, errorCode, nextTryAt, stuckNow, now, connectionId],
      );
      return { provider: row.provider, attempts, nextTryAt, stuckNow, reason: errorCode };
    });
  }

  /**
   * Queued removals of these providers to try again now: queued more than CLEANUP_RETRY.afterMs ago
   * (so a request still working on one isn't raced) and due (`next_try_at`), the most overdue first.
   * However often a row failed, it comes back when due: there is no last try. `queuedBefore` moves the
   * first cut-off for a kind whose work can run longer than CLEANUP_RETRY.afterMs (a document job).
   */
  async cleanupsToRetry(providers: readonly string[], now: number, limit: number, queuedBefore = now - CLEANUP_RETRY.afterMs): Promise<QueuedCleanup[]> {
    if (providers.length === 0) return [];
    const rows = (await this.db.query<{ connection_id: string; user_id: string; provider: string }>(
      `SELECT connection_id, user_id, provider FROM cleanups
       WHERE provider = ANY($1::text[]) AND created_at < $2 AND COALESCE(next_try_at, 0) <= $3
       ORDER BY COALESCE(next_try_at, 0) ASC, created_at ASC LIMIT $4`,
      [[...providers], queuedBefore, now, limit],
    )).rows;
    return rows.map((r) => ({ connectionId: r.connection_id, userId: r.user_id, provider: r.provider }));
  }

  /** Removals reported stuck, oldest first, for the operator (`npm run cleanups:stuck`). */
  async stuckCleanups(): Promise<Omit<CleanupRow, "user_id">[]> {
    return (await this.db.query<Omit<CleanupRow, "user_id">>(
      `SELECT connection_id, provider, state, attempts, last_error, created_at, next_try_at, stuck_at FROM cleanups
       WHERE stuck_at IS NOT NULL ORDER BY stuck_at ASC, created_at ASC`,
    )).rows;
  }

  cleanupFor(userId: string, provider: string): Promise<CleanupRow | null> {
    return this.one<CleanupRow>(
      this.db,
      "SELECT * FROM cleanups WHERE user_id = $1 AND provider = $2 ORDER BY created_at DESC LIMIT 1",
      [userId, provider],
    );
  }

  // ------------------------------------------------------------ receipts

  async saveReceipt(userId: string, receipt: Receipt, now: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, userId);
      await tx.query(
        "INSERT INTO receipts (operation_id, user_id, created_at, body) VALUES ($1, $2, $3, $4)",
        [receipt.operationId, userId, now, JSON.stringify(receipt)],
      );
    });
  }

  async receipts(userId: string, limit: number): Promise<Receipt[]> {
    const rows = (await this.db.query<{ body: string }>(
      "SELECT body FROM receipts WHERE user_id = $1 ORDER BY created_at DESC, seq DESC LIMIT $2",
      [userId, limit],
    )).rows;
    return rows.map((r) => JSON.parse(r.body) as Receipt);
  }

  // ------------------------------------------------------------ online-account tools

  /** A missing row means off for an account tool; connecting writes every row on (ADR-563). Web tools read `toolSwitch` and default to on. */
  async toolEnabled(userId: string, tool: string): Promise<boolean> {
    const row = await this.one<{ enabled: number }>(this.db, "SELECT enabled FROM tool_switches WHERE user_id = $1 AND tool = $2", [userId, tool]);
    return row?.enabled === 1;
  }

  /** The switch as stored: true, false, or null when the user never touched it (ADR-563 defaults). */
  async toolSwitch(userId: string, tool: string): Promise<boolean | null> {
    const row = await this.one<{ enabled: number }>(this.db, "SELECT enabled FROM tool_switches WHERE user_id = $1 AND tool = $2", [userId, tool]);
    return row ? row.enabled === 1 : null;
  }

  async enabledTools(userId: string): Promise<Set<string>> {
    const rows = (await this.db.query<{ tool: string }>("SELECT tool FROM tool_switches WHERE user_id = $1 AND enabled = 1", [userId])).rows;
    return new Set(rows.map((r) => r.tool));
  }

  async setToolEnabled(userId: string, tool: string, enabled: boolean, now: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, userId);
      await this.setToolEnabledIn(tx, userId, tool, enabled, now);
    });
  }

  private async setToolEnabledIn(q: Queryable, userId: string, tool: string, enabled: boolean, now: number): Promise<void> {
    await q.query(
      `INSERT INTO tool_switches (user_id, tool, enabled, changed_at) VALUES ($1, $2, $3, $4)
       ON CONFLICT (user_id, tool) DO UPDATE SET enabled = EXCLUDED.enabled, changed_at = EXCLUDED.changed_at`,
      [userId, tool, enabled ? 1 : 0, now],
    );
  }

  /** Turns off every tool of the given names at once (used when an account is disconnected). */
  async disableTools(userId: string, tools: readonly string[], now: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, userId);
      for (const tool of tools) await this.setToolEnabledIn(tx, userId, tool, false, now);
    });
  }

  async saveToolReceipt(userId: string, receipt: { operationId: string }, now: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, userId);
      await tx.query(
        "INSERT INTO tool_receipts (operation_id, user_id, created_at, body) VALUES ($1, $2, $3, $4)",
        [receipt.operationId, userId, now, JSON.stringify(receipt)],
      );
    });
  }

  async toolReceipts(userId: string, limit: number): Promise<unknown[]> {
    const rows = (await this.db.query<{ body: string }>(
      "SELECT body FROM tool_receipts WHERE user_id = $1 ORDER BY created_at DESC, seq DESC LIMIT $2",
      [userId, limit],
    )).rows;
    return rows.map((r) => JSON.parse(r.body) as unknown);
  }

  // ------------------------------------------------------------ payments

  async savePaymentReceipt(userId: string, receipt: { operationId: string }, now: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, userId);
      await tx.query(
        "INSERT INTO payment_receipts (operation_id, user_id, created_at, body) VALUES ($1, $2, $3, $4)",
        [receipt.operationId, userId, now, JSON.stringify(receipt)],
      );
    });
  }

  async paymentReceipts(userId: string, limit: number): Promise<unknown[]> {
    const rows = (await this.db.query<{ body: string }>(
      "SELECT body FROM payment_receipts WHERE user_id = $1 ORDER BY created_at DESC, seq DESC LIMIT $2",
      [userId, limit],
    )).rows;
    return rows.map((r) => JSON.parse(r.body) as unknown);
  }

  /** Written before the first byte of a payment is signed or sent. */
  async insertPayment(row: { paymentId: string; userId: string; now: number; host: string; amount: number; network: string; urlHash: string; validBefore: number }): Promise<void> {
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, row.userId);
      await tx.query(
        `INSERT INTO payments (payment_id, user_id, created_at, updated_at, host, amount, network, url_hash, valid_before, status)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 'signing')`,
        [row.paymentId, row.userId, row.now, row.now, row.host, row.amount, row.network, row.urlHash, row.validBefore],
      );
    });
  }

  async setPaymentStatus(paymentId: string, status: "signing" | "sent" | "settled" | "declined" | "unknown" | "not_sent", now: number, transactionHash: string | null = null): Promise<void> {
    await this.db.query(
      "UPDATE payments SET status = $1, updated_at = $2, transaction_hash = COALESCE($3, transaction_hash) WHERE payment_id = $4",
      [status, now, transactionHash, paymentId],
    );
  }

  /**
   * Payments that were sent but never confirmed: marked unknown, or still "signing"/"sent" long after
   * they should have finished (the server stopped mid-payment).
   */
  async unresolvedPayments(userId: string, now: number, staleMs: number): Promise<number> {
    const row = await this.one<{ n: number | string }>(
      this.db,
      `SELECT COUNT(*) AS n FROM payments WHERE user_id = $1
         AND (status = 'unknown' OR (status IN ('signing', 'sent') AND updated_at < $2))`,
      [userId, now - staleMs],
    );
    return Number(row?.n ?? 0);
  }

  /** Same page paid (or maybe paid) recently and not confirmed either way: a second payment waits. */
  async hasUnconfirmedPaymentFor(userId: string, urlHash: string, since: number): Promise<boolean> {
    const row = await this.one<{ hit: number }>(
      this.db,
      "SELECT 1 AS hit FROM payments WHERE user_id = $1 AND url_hash = $2 AND created_at >= $3 AND status IN ('signing', 'sent', 'unknown') LIMIT 1",
      [userId, urlHash, since],
    );
    return row !== null;
  }

  // ------------------------------------------------------------ usage

  /**
   * Reserves `units` against every (counter, period, limit) atomically: either all counters are
   * incremented or none are. Counters live in the database, so they survive restarts.
   */
  reserveUsage(checks: readonly { counter: string; period: string; limit: number }[], units: number): Promise<boolean> {
    // Each counter is taken by one conditional upsert, which needs no SERIALIZABLE to stay under its
    // limit. READ COMMITTED spares the server-wide counters every request writes (`service:calls` and
    // the like) the aborts and retries a read-then-write gets under SERIALIZABLE.
    return this.db.transaction((tx) => this.reserveUsageIn(tx, checks, units), { isolation: "read committed" });
  }

  /** `reserveUsage` inside a transaction the caller already has, so it can be one step of a larger all-or-nothing one. */
  private async reserveUsageIn(tx: Queryable, checks: readonly { counter: string; period: string; limit: number }[], units: number): Promise<boolean> {
    // The first insert of a counter isn't conditional, so a reservation bigger than a whole limit is refused before anything is written.
    if (checks.some((c) => units > c.limit)) return false;
    const taken: { counter: string; period: string }[] = [];
    for (const c of checks) {
      // Adds the units only while the total stays within the limit; the row lock makes the check and the write one step.
      const result = await tx.query(
        `INSERT INTO usage (counter, period, count) VALUES ($1, $2, $3)
         ON CONFLICT (counter, period) DO UPDATE SET count = usage.count + EXCLUDED.count
         WHERE usage.count + EXCLUDED.count <= $4::bigint
         RETURNING count`,
        [c.counter, c.period, units, c.limit],
      );
      if (result.rows.length === 0) {
        // All or nothing: give back what this call already took, in the same transaction, so the
        // counters are unchanged whether or not the caller's larger transaction goes on to commit.
        for (const t of taken) {
          await tx.query("UPDATE usage SET count = count - $1 WHERE counter = $2 AND period = $3", [units, t.counter, t.period]);
        }
        return false;
      }
      taken.push(c);
    }
    return true;
  }

  /** Gives back a reservation that never turned into a provider call (floors at zero). */
  releaseUsage(checks: readonly { counter: string; period: string }[], units: number): Promise<void> {
    return this.db.transaction(async (tx) => {
      for (const c of checks) {
        await tx.query("UPDATE usage SET count = GREATEST(0, count - $1) WHERE counter = $2 AND period = $3", [units, c.counter, c.period]);
      }
    });
  }

  /**
   * Retention (review 2026-10-11): drops attempts and approvals a day after they expire, usage
   * periods no limit reads any more, and receipts older than 90 days or beyond the newest 200 per
   * user (per table). Returns how many rows went, per table. The large tables go in batches
   * (`deleteInBatches`), each its own statement, so this is not one transaction: what a failed or
   * capped run leaves goes in the next one.
   */
  async prune(now: number): Promise<Record<string, number>> {
    const DAY = 86_400_000;
    const dayCutoff = `day:${new Date(now - 62 * DAY).toISOString().slice(0, 10)}`;
    const monthCutoff = `month:${new Date(now - 400 * DAY).toISOString().slice(0, 7)}`;
    // `hour:` periods were written only by the account-link count before it moved to `day:`; none is read after its hour.
    const hourCutoff = `hour:${new Date(now - DAY).toISOString().slice(0, 13)}`;
    const run = async (sql: string, ...params: (string | number)[]) => (await this.db.query(sql, params)).rowCount;
    const usage = (prefix: string, cutoff: string) =>
      this.deleteInBatches("usage", "counter, period", `period LIKE '${prefix}:%' AND period < $1`, [cutoff]);
    const receipts = async (table: "receipts" | "tool_receipts" | "payment_receipts") => {
      let n = await this.deleteInBatches(table, "operation_id", "created_at < $1", [now - 90 * DAY]);
      // Beyond the newest 200 of one user: only users with more are read, one at a time.
      const over = (await this.db.query<{ user_id: string }>(`SELECT user_id FROM ${table} GROUP BY user_id HAVING count(*) > 200`)).rows;
      for (const { user_id } of over) {
        n += await this.deleteInBatches(
          table,
          "operation_id",
          `user_id = $1 AND operation_id NOT IN (SELECT operation_id FROM ${table} WHERE user_id = $1 ORDER BY created_at DESC, seq DESC LIMIT 200)`,
          [user_id],
        );
      }
      return n;
    };
    return {
      attempts: await run("DELETE FROM attempts WHERE expires_at < $1", now - DAY),
      approvals: await run("DELETE FROM approvals WHERE expires_at < $1", now - DAY),
      usage: (await usage("day", dayCutoff)) + (await usage("month", monthCutoff)) + (await usage("hour", hourCutoff)),
      receipts: await receipts("receipts"),
      toolReceipts: await receipts("tool_receipts"),
      paymentReceipts: await receipts("payment_receipts"),
      payments: await this.deleteInBatches("payments", "payment_id", "created_at < $1", [now - 90 * DAY]),
    };
  }

  /**
   * Deletes the rows of `table` that `where` picks, `PRUNE_BATCH` at a time by `key` (the primary key's columns), each batch
   * its own statement, until a batch comes back short or `PRUNE_MAX_BATCHES` ran. Returns how many went. `table`, `key`
   * and `where` are fixed strings from this file, never input.
   */
  private async deleteInBatches(table: string, key: string, where: string, params: readonly unknown[]): Promise<number> {
    let deleted = 0;
    for (let i = 0; i < PRUNE_MAX_BATCHES; i++) {
      const n = (await this.db.query(`DELETE FROM ${table} WHERE (${key}) IN (SELECT ${key} FROM ${table} WHERE ${where} LIMIT ${PRUNE_BATCH})`, params))
        .rowCount;
      deleted += n;
      if (n < PRUNE_BATCH) break;
    }
    return deleted;
  }

  // ------------------------------------------------------------ account erasure (ADR-674)

  /**
   * Deletes every row of this person in one transaction and reads back that none is left. Their
   * connections, and any connection an open sign-in left at the provider, are queued for removal there
   * first (in the same transaction), so a grant is never forgotten; the caller removes them and the
   * hourly sweeps retry what fails. Server-wide counters and the owner binding stay (`KEPT_ON_ERASE`).
   */
  async eraseUser(userId: string, now: number, accountSubjects: readonly string[] = []): Promise<UserErasure> {
    const erased = await this.eraseUserIn(userId, now, accountSubjects);
    this.devicesChanged();
    return erased;
  }

  private eraseUserIn(userId: string, now: number, accountSubjects: readonly string[]): Promise<UserErasure> {
    return this.db.transaction(async (tx) => {
      const openAttempts = (await tx.query<AttemptRow>("SELECT * FROM attempts WHERE user_id = $1 AND consumed_at IS NULL", [userId])).rows;
      await this.endAttempts(tx, openAttempts, now);
      const connections = (await tx.query<ConnectionRow>("SELECT * FROM connections WHERE user_id = $1", [userId])).rows;
      for (const c of connections) await this.queueCleanupIn(tx, c.connection_id, userId, c.provider, now);
      // ADR-818: each linked Google or Apple sign-in is a Supabase Auth user (with the person's name
      // and email), owed a removal there like any online account.
      const identities = (await tx.query<{ identity_id: string }>("SELECT identity_id FROM web_identities WHERE user_id = $1", [userId])).rows;
      for (const i of identities) await this.queueCleanupIn(tx, i.identity_id, userId, SUPABASE_AUTH_CLEANUP, now);
      // Decision 2026-11-08-required-account: the Supabase user that signs in to this account (the one
      // asking, and any that took over this iPhone's data) is removed there too, and its sign-ins end now.
      const linked = (await tx.query<{ subject: string }>("SELECT subject FROM account_links WHERE user_id = $1", [userId])).rows;
      const subjects = [...new Set([...accountSubjects, ...linked.map((l) => l.subject)])];
      for (const subject of subjects) await this.queueCleanupIn(tx, subject, userId, SUPABASE_AUTH_CLEANUP, now);
      const deleted = {} as UserErasure["deleted"];
      // ADR-819: an iPhone whose own account this is stops using another one too. Its row goes with the account;
      // another account's iPhones that used this one only lose that join (device_joins below), and keep their rows.
      await tx.query("DELETE FROM device_joins WHERE device_user_id = $1", [userId]);
      await tx.query("DELETE FROM devices WHERE device_user_id = $1", [userId]);
      // Decision 2026-11-12-one-token-per-server: the iPhones this account signed in with an account session go with it, so
      // every session that names one is refused (the cut-off below ends them too, for the ones that survive nothing else).
      for (const account of new Set([userId, ...subjects])) await tx.query("DELETE FROM devices WHERE account_id = $1", [account]);
      for (const table of ERASED_TABLES) deleted[table] = (await tx.query(`DELETE FROM ${table} WHERE user_id = $1`, [userId])).rowCount;
      let remaining = 0;
      for (const table of ERASED_TABLES) {
        const row = await this.one<{ n: number | string }>(tx, `SELECT count(*) AS n FROM ${table} WHERE user_id = $1`, [userId]);
        remaining += Number(row?.n ?? 0);
      }
      const cleanups = (await tx.query<{ connection_id: string; provider: string }>(
        "SELECT connection_id, provider FROM cleanups WHERE user_id = $1 ORDER BY created_at ASC",
        [userId],
      )).rows.map((r) => ({ connectionId: r.connection_id, userId, provider: r.provider }));
      // Cut off the person's earlier sign-in tokens in the same step (ADR-709): the second after this
      // one, so every token dated up to now stops working and one dated later (a new sign-in) does not.
      const tokensValidAfter = Math.floor(now / 1000) + 1;
      for (const id of [userId, ...subjects.filter((x) => x !== userId)]) {
        await tx.query(
          `INSERT INTO token_floor (user_id, valid_after) VALUES ($1, $2)
           ON CONFLICT (user_id) DO UPDATE SET valid_after = GREATEST(token_floor.valid_after, EXCLUDED.valid_after)`,
          [id, tokensValidAfter],
        );
      }
      return { deleted, remaining, cleanups, tokensValidAfter, subjects };
    });
  }

  // ------------------------------------------------------------ sign-in tokens (ADR-709)

  /** The second (since 1970) before which this person's sign-in tokens no longer work; 0 when none was ever cut off. */
  async tokenFloor(userId: string): Promise<number> {
    const row = await this.one<{ valid_after: number }>(this.db, "SELECT valid_after FROM token_floor WHERE user_id = $1", [userId]);
    return row?.valid_after ?? 0;
  }

  /** Cut-offs older than any live token. Separate from `prune` so its counts stay as they were. */
  async pruneTokenFloors(now: number): Promise<number> {
    const before = Math.floor(now / 1000) - TOKEN_FLOOR_KEPT_DAYS * 86_400;
    return (await this.db.query("DELETE FROM token_floor WHERE valid_after < $1", [before])).rowCount;
  }

  // ------------------------------------------------------------ device owner (ADR-563)

  /**
   * "Only me" for the beta: the first device user to sign in claims the server; the answer is the
   * owner's user ID afterwards. One row, slot 1; a second claim never replaces the first.
   *
   * ADR-707: with `allowClaim` false nothing is written. The answer is the owner's user ID, or null on
   * a server with no owner yet. The claim itself stays one atomic insert (the primary key lets exactly
   * one concurrent caller in), and a caller learns it won from the insert's own answer.
   */
  async claimDeviceOwner(userId: string, now: number, allowClaim = true): Promise<string | null> {
    if (allowClaim) {
      const claimed = await this.db.query<{ user_id: string }>(
        "INSERT INTO device_owner (slot, user_id, claimed_at) VALUES (1, $1, $2) ON CONFLICT (slot) DO NOTHING RETURNING user_id",
        [userId, now],
      );
      if (claimed.rows[0]) return claimed.rows[0].user_id;
    }
    const row = await this.one<{ user_id: string }>(this.db, "SELECT user_id FROM device_owner WHERE slot = 1", []);
    return row?.user_id ?? null;
  }

  // ------------------------------------------------------------ invite codes (ADR-709)

  /**
   * One session of an invite code, all or nothing: refused when the code already signs in as many
   * other iPhones as it may, or has made as many sessions today (UTC) as it may. An iPhone the code
   * already signed in counts as itself, not as one more. The caps are checked and the iPhone and the
   * day's count are written in one transaction, so parallel sessions can't get past either cap.
   * `codeId` is derived from the code with the server's secret; the code itself is never stored.
   */
  useInviteCode(input: { codeId: string; userId: string; now: number; maxDevices: number; maxSessionsPerDay: number }): Promise<"ok" | "devices_full" | "day_full"> {
    return this.db.transaction(async (tx) => {
      const known = await this.one<{ ok: number }>(tx, "SELECT 1 AS ok FROM invite_devices WHERE code_id = $1 AND user_id = $2", [input.codeId, input.userId]);
      if (!known) {
        const count = await this.one<{ n: number | string }>(tx, "SELECT count(*) AS n FROM invite_devices WHERE code_id = $1", [input.codeId]);
        if (Number(count?.n ?? 0) >= input.maxDevices) return "devices_full";
      }
      const day = `day:${new Date(input.now).toISOString().slice(0, 10)}`;
      if (!(await this.reserveUsageIn(tx, [{ counter: `invite_sessions:${input.codeId}`, period: day, limit: input.maxSessionsPerDay }], 1))) return "day_full";
      if (!known) {
        await tx.query("INSERT INTO invite_devices (code_id, user_id, first_used_at) VALUES ($1, $2, $3) ON CONFLICT (code_id, user_id) DO NOTHING", [input.codeId, input.userId, input.now]);
      }
      return "ok";
    });
  }

  // ------------------------------------------------------------ documents (ADR-564)

  /** The seal, or "not set up": a document's name and file are never written in plain text. */
  private requireDocumentSeal(): DocumentSeal {
    if (!this.documentSeal) throw new AppError("live_not_configured", { message: "Making files isn't set up on this server." });
    return this.documentSeal;
  }

  /** A new document while Claude works on it, its name encrypted. Returns its unguessable ID (144 random bits). */
  async startDocument(userId: string, name: string, mime: string, now: number): Promise<string> {
    const seal = this.requireDocumentSeal();
    const id = randomBytes(18).toString("base64url");
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, userId);
      await tx.query(
        `INSERT INTO documents (id, user_id, status, name, mime, body, created_at, key_version, name_ciphertext)
         VALUES ($1, $2, 'working', '', $3, NULL, $4, $5, $6)`,
        [id, userId, mime, now, seal.keyVersion, seal.sealName(userId, id, name)],
      );
    });
    return id;
  }

  /** The finished file, encrypted with its name. Only the row's own account's: another account's ID changes nothing. */
  async finishDocument(userId: string, id: string, name: string, mime: string, body: Buffer): Promise<void> {
    const seal = this.requireDocumentSeal();
    await this.db.query(
      "UPDATE documents SET status = 'ready', name = '', mime = $3, body = $4, key_version = $5, name_ciphertext = $6 WHERE id = $1 AND user_id = $2",
      [id, userId, mime, seal.sealFile(userId, id, body), seal.keyVersion, seal.sealName(userId, id, name)],
    );
  }

  async failDocument(id: string): Promise<void> {
    await this.db.query("UPDATE documents SET status = 'failed', body = NULL WHERE id = $1 AND status = 'working'", [id]);
  }

  /**
   * Files still "working" past `olderThanMs` have lost their job (it runs in the server's memory, so a restart ends it) and
   * become "failed", so their link says so instead of waiting for good. Returns how many.
   */
  async failStaleDocuments(now: number, olderThanMs: number): Promise<number> {
    return (await this.db.query("UPDATE documents SET status = 'failed', body = NULL WHERE status = 'working' AND created_at < $1", [now - olderThanMs])).rowCount;
  }

  /**
   * One document by its ID, decrypted. `file: false` leaves the file out (`body` is null), for a status
   * check. A row that can't be decrypted here (no key, another key, altered) reads as missing.
   */
  async getDocument(id: string, options: { file?: boolean } = {}): Promise<DocumentRow | null> {
    const body = options.file === false ? "NULL::bytea AS body" : "body";
    const row = await this.one<StoredDocumentRow>(
      this.db,
      `SELECT id, user_id, status, name, mime, ${body}, created_at, key_version, name_ciphertext FROM documents WHERE id = $1`,
      [id],
    );
    return row ? this.openDocument(row) : null;
  }

  /** The user's own documents, newest first, without their files (ADR-600). Rows that can't be decrypted here are left out. */
  async listDocuments(userId: string, limit: number): Promise<DocumentSummaryRow[]> {
    const rows = (
      await this.db.query<Omit<StoredDocumentRow, "body" | "user_id"> & { size: number | null }>(
        `SELECT id, status, name, mime, created_at, key_version, name_ciphertext,
                CASE WHEN key_version IS NULL THEN octet_length(body) ELSE octet_length(body) - ${SEAL_OVERHEAD} END AS size
         FROM documents WHERE user_id = $1 ORDER BY created_at DESC, id LIMIT $2`,
        [userId, limit],
      )
    ).rows;
    const out: DocumentSummaryRow[] = [];
    for (const row of rows) {
      const name = this.documentName({ ...row, user_id: userId });
      if (name !== null) out.push({ id: row.id, status: row.status, name, mime: row.mime, size: row.size, created_at: row.created_at });
    }
    return out;
  }

  /** One document, only when it belongs to `userId`; another user's ID reads as missing (the filter is in the query). */
  async getOwnDocument(userId: string, id: string): Promise<DocumentRow | null> {
    const row = await this.one<StoredDocumentRow>(
      this.db,
      "SELECT id, user_id, status, name, mime, body, created_at, key_version, name_ciphertext FROM documents WHERE id = $1 AND user_id = $2",
      [id, userId],
    );
    return row ? this.openDocument(row) : null;
  }

  /**
   * Encrypts documents written in plain text before decision 2026-11-12-documents-at-rest, one row at a
   * time (a file can be megabytes). Idempotent: only rows without a key_version are touched, and each
   * update checks that again, so a second run, or two servers at once, change nothing twice. Rows still
   * "working" are left to their job (an older server may still finish them) until they are failed or
   * ready. Without the key it does nothing. Returns how many rows it encrypted.
   */
  async sealPlaintextDocuments(): Promise<number> {
    const seal = this.documentSeal;
    if (!seal) return 0;
    let sealed = 0;
    for (;;) {
      const ids = (
        await this.db.query<{ id: string }>("SELECT id FROM documents WHERE key_version IS NULL AND status <> 'working' ORDER BY created_at, id LIMIT 50")
      ).rows;
      let changed = 0;
      for (const { id } of ids) {
        const row = await this.one<StoredDocumentRow>(
          this.db,
          "SELECT id, user_id, status, name, mime, body, created_at, key_version, name_ciphertext FROM documents WHERE id = $1 AND key_version IS NULL",
          [id],
        );
        if (!row) continue;
        const file = bytes(row.body);
        changed += (
          await this.db.query(
            "UPDATE documents SET name = '', name_ciphertext = $2, body = $3, key_version = $4 WHERE id = $1 AND key_version IS NULL AND status <> 'working'",
            [id, seal.sealName(row.user_id, id, row.name), file ? seal.sealFile(row.user_id, id, file) : null, seal.keyVersion],
          )
        ).rowCount;
      }
      sealed += changed;
      // Fewer than a full batch, or a batch that changed nothing (another server got there first): done for now.
      if (ids.length < 50 || changed === 0) return sealed;
    }
  }

  /** A stored row as callers see it: the name and file decrypted, or null when this server can't decrypt them. */
  private openDocument(row: StoredDocumentRow): DocumentRow | null {
    const name = this.documentName(row);
    if (name === null) return null;
    const stored = bytes(row.body);
    let body: Buffer | null = stored;
    if (stored && row.key_version !== null) {
      try {
        body = this.documentSeal!.openFile(row.user_id, row.id, stored);
      } catch {
        return null;
      }
    }
    return { id: row.id, user_id: row.user_id, status: row.status, name, mime: row.mime, body, created_at: row.created_at };
  }

  /** The plain name: as stored for an older plain-text row, else decrypted; null when it can't be. */
  private documentName(row: Pick<StoredDocumentRow, "id" | "user_id" | "name" | "key_version" | "name_ciphertext">): string | null {
    if (row.key_version === null) return row.name;
    const blob = bytes(row.name_ciphertext);
    if (!this.documentSeal || !blob) return null;
    try {
      return this.documentSeal.openName(row.user_id, row.id, blob);
    } catch {
      return null;
    }
  }

  /** Documents older than `DOCUMENT_KEPT_DAYS` go, in batches. Separate from `prune` so its counts stay as they were. */
  async pruneDocuments(now: number): Promise<number> {
    return this.deleteInBatches("documents", "id", "created_at < $1", [now - DOCUMENT_KEPT_DAYS * 86_400_000]);
  }

  // ------------------------------------------------------------ Logbook (ADR-602)

  /** Off until the iPhone turns it on. A user with no row is off. */
  async logbookEnabled(userId: string): Promise<boolean> {
    const row = await this.one<{ enabled: boolean }>(this.db, "SELECT enabled FROM logbook_state WHERE user_id = $1", [userId]);
    return row?.enabled === true;
  }

  /** Turns Logbook on or off for one user. Off deletes every stored day in the same transaction. */
  async setLogbookEnabled(userId: string, enabled: boolean, now: number): Promise<{ deletedDays: number }> {
    return this.db.transaction(async (tx) => {
      await tx.query(
        `INSERT INTO logbook_state (user_id, enabled, changed_at) VALUES ($1, $2, $3)
         ON CONFLICT (user_id) DO UPDATE SET enabled = EXCLUDED.enabled, changed_at = EXCLUDED.changed_at`,
        [userId, enabled, now],
      );
      const deleted = enabled ? 0 : (await tx.query("DELETE FROM logbook_days WHERE user_id = $1", [userId])).rowCount;
      return { deletedDays: deleted };
    });
  }

  /**
   * Keeps one day, replacing the one already there for that day (a day is never added twice).
   * Returns false, and stores nothing, when the user's Logbook is off.
   */
  async putLogbookDay(userId: string, day: string, summary: string, now: number): Promise<boolean> {
    return this.db.transaction(async (tx) => {
      const state = await this.one<{ enabled: boolean }>(tx, "SELECT enabled FROM logbook_state WHERE user_id = $1", [userId]);
      if (state?.enabled !== true) return false;
      await tx.query(
        `INSERT INTO logbook_days (user_id, day, summary, received_at) VALUES ($1, $2, $3, $4)
         ON CONFLICT (user_id, day) DO UPDATE SET summary = EXCLUDED.summary, received_at = EXCLUDED.received_at`,
        [userId, day, summary, now],
      );
      return true;
    });
  }

  /** The user's own days from `since` on (a "YYYY-MM-DD"), oldest first. The user filter is in the query. */
  async logbookDays(userId: string, since: string): Promise<LogbookDayRow[]> {
    return (
      await this.db.query<LogbookDayRow>(
        "SELECT day, summary, received_at FROM logbook_days WHERE user_id = $1 AND day >= $2 ORDER BY day",
        [userId, since],
      )
    ).rows;
  }

  /** Deletes every stored day of one user, and returns how many went. The on/off state stays. */
  async deleteLogbookDays(userId: string): Promise<number> {
    return (await this.db.query("DELETE FROM logbook_days WHERE user_id = $1", [userId])).rowCount;
  }

  /** Days older than `oldest` (a "YYYY-MM-DD") go, for every user, in batches. Separate from `prune` so its counts stay as they were. */
  async pruneLogbook(oldest: string): Promise<number> {
    return this.deleteInBatches("logbook_days", "user_id, day", "day < $1", [oldest]);
  }

  // ------------------------------------------------------------ Claude usage ledger (research item 1)
  // Counters, cost and ids only; never a prompt, material or answer (`usageLedger.ts`).

  /** One call to Anthropic. */
  async recordClaudeCall(e: LedgerEvent): Promise<void> {
    const u = e.usage;
    await this.db.query(
      `INSERT INTO claude_usage (created_at, user_id, provider, model, feature, request_id, seq, kind, outcome, error_code, stop_reason, usage_known,
         input_tokens, output_tokens, cache_creation_tokens, cache_creation_1h_tokens, cache_read_tokens, cost_nano_usd, price_version)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19)`,
      [
        e.at, e.userId, e.provider, e.model, e.feature, e.requestId, e.seq, e.kind, e.outcome, e.errorCode, e.stopReason, u !== null,
        u?.inputTokens ?? null, u?.outputTokens ?? null, u?.cacheCreationTokens ?? null, u?.cacheCreation1hTokens ?? null, u?.cacheReadTokens ?? null,
        e.costNanoUsd, e.priceVersion,
      ],
    );
  }

  /**
   * One account's calls since `since` (ms), grouped by feature and model. Sums cover only calls whose
   * usage is known; `unknownUsageCalls` and `unpricedCalls` say how many calls the sums leave out, so a
   * total is never presented as complete when it isn't. Only this account's rows are read.
   */
  async claudeUsageByAccount(userId: string, since: number): Promise<ClaudeUsageSummary[]> {
    const rows = await this.db.query<Record<string, unknown>>(
      `SELECT feature, model,
              COUNT(*) AS calls,
              COUNT(*) FILTER (WHERE outcome = 'failed') AS failed_calls,
              COUNT(*) FILTER (WHERE kind = 'retry') AS retry_calls,
              COUNT(*) FILTER (WHERE NOT usage_known) AS unknown_usage_calls,
              COUNT(*) FILTER (WHERE usage_known AND cost_nano_usd IS NULL) AS unpriced_calls,
              COALESCE(SUM(input_tokens), 0) AS input_tokens,
              COALESCE(SUM(output_tokens), 0) AS output_tokens,
              COALESCE(SUM(cache_creation_tokens), 0) AS cache_creation_tokens,
              COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
              COALESCE(SUM(cost_nano_usd), 0) AS cost_nano_usd
       FROM claude_usage WHERE user_id = $1 AND created_at >= $2 GROUP BY feature, model ORDER BY feature, model`,
      [userId, since],
    );
    const n = (v: unknown) => Number(v);
    return rows.rows.map((r) => ({
      feature: String(r.feature),
      model: String(r.model),
      calls: n(r.calls),
      failedCalls: n(r.failed_calls),
      retryCalls: n(r.retry_calls),
      unknownUsageCalls: n(r.unknown_usage_calls),
      unpricedCalls: n(r.unpriced_calls),
      inputTokens: n(r.input_tokens),
      outputTokens: n(r.output_tokens),
      cacheCreationTokens: n(r.cache_creation_tokens),
      cacheReadTokens: n(r.cache_read_tokens),
      costNanoUsd: n(r.cost_nano_usd),
    }));
  }

  /** Ledger rows older than `before` (ms) go, in batches; kept 400 days, like the monthly counters. */
  async pruneClaudeUsage(before: number): Promise<number> {
    return this.deleteInBatches("claude_usage", "id", "created_at < $1", [before]);
  }

  // ------------------------------------------------------------ Owner panel (decision 2026-11-09-usage-counts-on-by-default)
  // Read only, and only for the owner panel (`web/owner.ts`), which checks the caller first.

  /**
   * Records one use of the owner panel, before its answer is sent. `targetId` is the account whose own
   * Logbook was opened, for that action only. Ids, an action word and a time: nothing the panel showed.
   */
  async recordOwnerUse(use: { at: number; actorId: string; sessionId: string; action: OwnerAction; targetId: string | null }): Promise<void> {
    await this.db.query("INSERT INTO owner_audit (at, actor_id, session_id, action, target_id) VALUES ($1, $2, $3, $4, $5)", [
      use.at,
      use.actorId,
      use.sessionId,
      use.action,
      use.targetId,
    ]);
  }

  /** Records of owner-panel use older than `oldest` (ms) go. Separate from `prune` so its counts stay as they were. */
  async pruneOwnerAudit(oldest: number): Promise<number> {
    return (await this.db.query("DELETE FROM owner_audit WHERE at < $1", [oldest])).rowCount;
  }

  /** Every user's Logbook days from `since` on, oldest first. */
  async allLogbookDays(since: string): Promise<(LogbookDayRow & { user_id: string })[]> {
    return (
      await this.db.query<LogbookDayRow & { user_id: string }>(
        "SELECT user_id, day, summary, received_at FROM logbook_days WHERE day >= $1 ORDER BY day, user_id",
        [since],
      )
    ).rows;
  }

  /** Every user's Logbook switch, as the iPhone last set it. */
  async logbookStates(): Promise<{ user_id: string; enabled: boolean; changed_at: number }[]> {
    return (await this.db.query<{ user_id: string; enabled: boolean; changed_at: number }>("SELECT user_id, enabled, changed_at FROM logbook_state")).rows;
  }

  /**
   * Which of this server's users each Doddy account (a Supabase user id, `subject`) is: an account
   * that took over an iPhone's earlier data, or one made on the web. An account in neither is its
   * own user id.
   */
  async accountUsers(): Promise<{ subject: string; user_id: string }[]> {
    return (
      await this.db.query<{ subject: string; user_id: string }>(
        "SELECT subject, user_id FROM account_links UNION SELECT identity_id AS subject, user_id FROM web_identities",
      )
    ).rows;
  }

  // ------------------------------------------------------------ Kept memory (ADR-603)

  /** Both switches are off until the iPhone turns them on. A user with no row has both off. */
  async memoryState(userId: string): Promise<{ notes: boolean; conversations: boolean }> {
    const row = await this.one<{ notes: boolean; conversations: boolean }>(this.db, "SELECT notes, conversations FROM memory_state WHERE user_id = $1", [userId]);
    return { notes: row?.notes === true, conversations: row?.conversations === true };
  }

  /** Sets both switches. A switch that is off deletes that kind of data in the same transaction. */
  async setMemoryState(userId: string, next: { notes: boolean; conversations: boolean }, now: number): Promise<{ deletedNotes: number; deletedConversations: number }> {
    return this.db.transaction(async (tx) => {
      await tx.query(
        `INSERT INTO memory_state (user_id, notes, conversations, changed_at) VALUES ($1, $2, $3, $4)
         ON CONFLICT (user_id) DO UPDATE SET notes = EXCLUDED.notes, conversations = EXCLUDED.conversations, changed_at = EXCLUDED.changed_at`,
        [userId, next.notes, next.conversations, now],
      );
      const deletedNotes = next.notes ? 0 : (await tx.query("DELETE FROM memory_notes WHERE user_id = $1", [userId])).rowCount;
      const deletedConversations = next.conversations ? 0 : (await tx.query("DELETE FROM memory_conversations WHERE user_id = $1", [userId])).rowCount;
      return { deletedNotes, deletedConversations };
    });
  }

  /**
   * Replaces every kept note with this list (a note gone from the phone is gone here too).
   * Returns false, and changes nothing, when the user's notes switch is off.
   */
  async replaceMemoryNotes(userId: string, rows: MemoryNoteRow[], now: number): Promise<boolean> {
    return this.db.transaction(async (tx) => {
      const state = await this.one<{ notes: boolean }>(tx, "SELECT notes FROM memory_state WHERE user_id = $1", [userId]);
      if (state?.notes !== true) return false;
      await tx.query("DELETE FROM memory_notes WHERE user_id = $1", [userId]);
      for (let i = 0; i < rows.length; i += 200) {
        const chunk = rows.slice(i, i + 200);
        const values: unknown[] = [];
        const marks = chunk.map((row, j) => {
          values.push(userId, row.note_id, row.key_version, row.ciphertext, row.captured_at, now);
          const k = j * 6;
          return `($${k + 1}, $${k + 2}, $${k + 3}, $${k + 4}, $${k + 5}, $${k + 6})`;
        });
        await tx.query(`INSERT INTO memory_notes (user_id, note_id, key_version, ciphertext, captured_at, received_at) VALUES ${marks.join(", ")}`, values);
      }
      return true;
    });
  }

  /** Every kept note of one user, newest first. The user filter is in the query. */
  async memoryNoteRows(userId: string): Promise<MemoryNoteRow[]> {
    const rows = (
      await this.db.query<MemoryNoteRow>(
        "SELECT note_id, key_version, ciphertext, captured_at, received_at FROM memory_notes WHERE user_id = $1 ORDER BY captured_at DESC NULLS LAST, note_id",
        [userId],
      )
    ).rows;
    return rows.map((r) => ({ ...r, ciphertext: Buffer.from(r.ciphertext as unknown as Uint8Array) }));
  }

  /**
   * One page of one user's kept notes, in the same order as `memoryNoteRows`, and how many notes
   * the user keeps in all. The user filter is in both queries; only the page's ciphertext leaves the database.
   * The id breaks ties, so pages never overlap or skip a note that shares a capture time.
   */
  async memoryNoteRowsPage(userId: string, limit: number, offset: number): Promise<{ rows: MemoryNoteRow[]; total: number }> {
    const [page, count] = await Promise.all([
      this.db.query<MemoryNoteRow>(
        "SELECT note_id, key_version, ciphertext, captured_at, received_at FROM memory_notes WHERE user_id = $1 ORDER BY captured_at DESC NULLS LAST, note_id LIMIT $2 OFFSET $3",
        [userId, limit, offset],
      ),
      this.one<{ n: string }>(this.db, "SELECT count(*) AS n FROM memory_notes WHERE user_id = $1", [userId]),
    ]);
    return { rows: page.rows.map((r) => ({ ...r, ciphertext: Buffer.from(r.ciphertext as unknown as Uint8Array) })), total: Number(count?.n ?? 0) };
  }

  /**
   * Keeps one conversation, replacing the one with that id. "off" (nothing stored) when the
   * conversations switch is off; "full" (nothing stored) when keeping it would pass `limits`.
   */
  async putMemoryConversation(
    userId: string,
    row: MemoryConversationRow,
    limits: { conversations: number; bytes: number } = { conversations: Number.MAX_SAFE_INTEGER, bytes: Number.MAX_SAFE_INTEGER },
  ): Promise<"ok" | "off" | "full"> {
    return this.db.transaction(async (tx) => {
      const state = await this.one<{ conversations: boolean }>(tx, "SELECT conversations FROM memory_state WHERE user_id = $1", [userId]);
      if (state?.conversations !== true) return "off";
      const others = await this.one<{ n: string; bytes: string }>(
        tx,
        "SELECT count(*) AS n, coalesce(sum(length(ciphertext)), 0) AS bytes FROM memory_conversations WHERE user_id = $1 AND conversation_id <> $2",
        [userId, row.conversation_id],
      );
      if (Number(others?.n ?? 0) + 1 > limits.conversations || Number(others?.bytes ?? 0) + row.ciphertext.length > limits.bytes) return "full";
      await tx.query(
        `INSERT INTO memory_conversations (user_id, conversation_id, started_at, ended_at, turn_count, key_version, ciphertext, received_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
         ON CONFLICT (user_id, conversation_id) DO UPDATE SET started_at = EXCLUDED.started_at, ended_at = EXCLUDED.ended_at,
           turn_count = EXCLUDED.turn_count, key_version = EXCLUDED.key_version, ciphertext = EXCLUDED.ciphertext, received_at = EXCLUDED.received_at`,
        [userId, row.conversation_id, row.started_at, row.ended_at, row.turn_count, row.key_version, row.ciphertext, row.received_at],
      );
      return "ok";
    });
  }

  /** One user's conversations that started at or after `since`, newest first. Pass `limit` and `offset` to page. */
  async memoryConversationRows(userId: string, since: number, limit: number, offset = 0): Promise<MemoryConversationRow[]> {
    const rows = (
      await this.db.query<MemoryConversationRow>(
        `SELECT conversation_id, started_at, ended_at, turn_count, key_version, ciphertext, received_at FROM memory_conversations
         WHERE user_id = $1 AND started_at >= $2 ORDER BY started_at DESC, conversation_id LIMIT $3 OFFSET $4`,
        [userId, since, limit, offset],
      )
    ).rows;
    return rows.map((r) => ({ ...r, ciphertext: Buffer.from(r.ciphertext as unknown as Uint8Array) }));
  }

  async memoryConversationRow(userId: string, id: string): Promise<MemoryConversationRow | null> {
    const row = await this.one<MemoryConversationRow>(
      this.db,
      "SELECT conversation_id, started_at, ended_at, turn_count, key_version, ciphertext, received_at FROM memory_conversations WHERE user_id = $1 AND conversation_id = $2",
      [userId, id],
    );
    return row ? { ...row, ciphertext: Buffer.from(row.ciphertext as unknown as Uint8Array) } : null;
  }

  async deleteMemoryConversation(userId: string, id: string): Promise<number> {
    return (await this.db.query("DELETE FROM memory_conversations WHERE user_id = $1 AND conversation_id = $2", [userId, id])).rowCount;
  }

  /** What is kept for one user: how many notes and conversations (inside the window), and when the iPhone last sent either. */
  async memoryCounts(userId: string, since: number): Promise<{ notes: number; conversations: number; lastReceivedAt: number | null }> {
    const notes = await this.one<{ n: string; last: string | null }>(this.db, "SELECT count(*) AS n, max(received_at) AS last FROM memory_notes WHERE user_id = $1", [userId]);
    const conversations = await this.one<{ n: string; last: string | null }>(
      this.db,
      "SELECT count(*) AS n, max(received_at) AS last FROM memory_conversations WHERE user_id = $1 AND started_at >= $2",
      [userId, since],
    );
    const last = Math.max(Number(notes?.last ?? 0), Number(conversations?.last ?? 0));
    return { notes: Number(notes?.n ?? 0), conversations: Number(conversations?.n ?? 0), lastReceivedAt: last > 0 ? last : null };
  }

  /**
   * Counts over one user's kept conversations (ADR-604), from the plain columns only (start, end,
   * number of turns): nothing is decrypted, so it works without the memory key and reads no words.
   */
  async memoryConversationStats(
    userId: string,
    since: number,
    now: number,
  ): Promise<{ count: number; turns: number; seconds: number; first: number | null; last: number | null; last7Days: number; last30Days: number }> {
    const row = await this.one<{ n: string; turns: string | null; ms: string | null; first: string | null; last: string | null; w: string; m: string }>(
      this.db,
      `SELECT count(*) AS n, sum(turn_count) AS turns, sum(ended_at - started_at) AS ms, min(started_at) AS first, max(started_at) AS last,
              count(*) FILTER (WHERE started_at >= $3) AS w, count(*) FILTER (WHERE started_at >= $4) AS m
       FROM memory_conversations WHERE user_id = $1 AND started_at >= $2`,
      [userId, since, now - 7 * 86_400_000, now - 30 * 86_400_000],
    );
    const count = Number(row?.n ?? 0);
    return {
      count,
      turns: Number(row?.turns ?? 0),
      seconds: Math.round(Number(row?.ms ?? 0) / 1000),
      first: count > 0 && row?.first != null ? Number(row.first) : null,
      last: count > 0 && row?.last != null ? Number(row.last) : null,
      last7Days: Number(row?.w ?? 0),
      last30Days: Number(row?.m ?? 0),
    };
  }

  /** Deletes everything kept for one user and switches both off, so the iPhone's next send is refused and it stops. */
  async deleteAllMemory(userId: string, now: number): Promise<{ deletedNotes: number; deletedConversations: number }> {
    return this.setMemoryState(userId, { notes: false, conversations: false }, now);
  }

  /** Conversations that started before `oldest` (epoch ms) go, for every user. */
  async pruneMemoryConversations(oldest: number): Promise<number> {
    return (await this.db.query("DELETE FROM memory_conversations WHERE started_at < $1", [oldest])).rowCount;
  }

  /**
   * Notes the iPhone last sent before `oldest` (epoch ms) go, for every user. Every note list the
   * iPhone sends rewrites that time for all of its notes, so only an iPhone that stopped sending
   * (an abandoned account) loses notes here.
   */
  async pruneMemoryNotes(oldest: number): Promise<number> {
    return (await this.db.query("DELETE FROM memory_notes WHERE received_at < $1", [oldest])).rowCount;
  }

  // ------------------------------------------------------------ Messages on the web (28 Oct 2026)

  async putMessageThread(userId: string, row: MessageThreadRow): Promise<void> {
    await this.db.query(
      `INSERT INTO message_threads (user_id, key_version, ciphertext, message_count, received_at) VALUES ($1, $2, $3, $4, $5)
       ON CONFLICT (user_id) DO UPDATE SET key_version = EXCLUDED.key_version, ciphertext = EXCLUDED.ciphertext,
         message_count = EXCLUDED.message_count, received_at = EXCLUDED.received_at`,
      [userId, row.key_version, row.ciphertext, row.message_count, row.received_at],
    );
  }

  async messageThread(userId: string): Promise<MessageThreadRow | null> {
    const row = await this.one<MessageThreadRow>(this.db, "SELECT key_version, ciphertext, message_count, received_at FROM message_threads WHERE user_id = $1", [userId]);
    return row ? { ...row, ciphertext: Buffer.from(row.ciphertext as unknown as Uint8Array) } : null;
  }

  async deleteMessageThread(userId: string): Promise<number> {
    return (await this.db.query("DELETE FROM message_threads WHERE user_id = $1", [userId])).rowCount;
  }

  /** Copies an iPhone has not sent since `oldest` (epoch ms) go: an abandoned account's thread doesn't stay. */
  async pruneMessageThreads(oldest: number): Promise<number> {
    return (await this.db.query("DELETE FROM message_threads WHERE received_at < $1", [oldest])).rowCount;
  }

  // ------------------------------------------------------------ Doddy Web (ADR-600)

  /** A new sign-in code for `userId`. Any earlier code of theirs stops working. */
  async createWebLinkCode(userId: string, codeHash: string, now: number, ttlMs: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await tx.query("DELETE FROM web_link_codes WHERE user_id = $1", [userId]);
      await tx.query("INSERT INTO web_link_codes (code_hash, user_id, created_at, expires_at) VALUES ($1, $2, $3, $4)", [codeHash, userId, now, now + ttlMs]);
    });
  }

  /**
   * Uses a sign-in code once and opens a browser session for its user, in one transaction: a code
   * that is unknown, used or expired opens nothing. Beyond `maxSessions`, the user's oldest live
   * sessions are signed out. Returns the user ID, or null.
   */
  async redeemWebLinkCode(input: {
    codeHash: string;
    session: { sessionId: string; tokenHash: string; browser: string; os: string; expiresAt: number };
    now: number;
    idleMs: number;
    maxSessions: number;
  }): Promise<string | null> {
    return this.db.transaction(async (tx) => {
      const used = await this.one<{ user_id: string }>(
        tx,
        "UPDATE web_link_codes SET consumed_at = $2 WHERE code_hash = $1 AND consumed_at IS NULL AND expires_at > $2 RETURNING user_id",
        [input.codeHash, input.now],
      );
      if (!used) return null;
      await this.insertWebSession(tx, used.user_id, input);
      return used.user_id;
    });
  }

  /** Opens a browser session for `userId` (an Apple or Google sign-in, ADR-818), signing out the oldest beyond `maxSessions`. */
  async openWebSession(
    userId: string,
    input: { session: { sessionId: string; tokenHash: string; browser: string; os: string; expiresAt: number }; now: number; idleMs: number; maxSessions: number },
  ): Promise<void> {
    await this.db.transaction((tx) => this.insertWebSession(tx, userId, input));
  }

  private async insertWebSession(
    tx: Queryable,
    userId: string,
    input: { session: { sessionId: string; tokenHash: string; browser: string; os: string; expiresAt: number }; now: number; idleMs: number; maxSessions: number },
  ): Promise<void> {
    const s = input.session;
    await tx.query(
      `INSERT INTO web_sessions (session_id, user_id, token_hash, browser, os, created_at, last_seen_at, expires_at)
       VALUES ($1, $2, $3, $4, $5, $6, $6, $7)`,
      [s.sessionId, userId, s.tokenHash, s.browser, s.os, input.now, s.expiresAt],
    );
    await tx.query(
      `UPDATE web_sessions SET revoked_at = $2 WHERE session_id IN (
         SELECT session_id FROM web_sessions
         WHERE user_id = $1 AND revoked_at IS NULL AND expires_at > $2 AND last_seen_at > $3
         ORDER BY created_at DESC, session_id OFFSET $4)`,
      [userId, input.now, input.now - input.idleMs, input.maxSessions],
    );
  }

  // ------------------------------------------------------------ Apple and Google on the web (ADR-818)

  /** Keeps what a sign-in in progress needs. `stateHash` is the SHA-256 of the browser's state token. */
  async createWebOAuthState(input: {
    stateHash: string;
    userId: string | null;
    provider: string;
    intent: string;
    returnTo: string;
    verifier: string;
    now: number;
    ttlMs: number;
  }): Promise<void> {
    await this.db.query(
      `INSERT INTO web_oauth_states (state_hash, user_id, provider, intent, return_to, verifier, created_at, expires_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
      [input.stateHash, input.userId, input.provider, input.intent, input.returnTo, input.verifier, input.now, input.now + input.ttlMs],
    );
  }

  /** Uses a sign-in in progress once: unknown, used or expired returns null. */
  async consumeWebOAuthState(stateHash: string, now: number): Promise<WebOAuthStateRow | null> {
    return this.one<WebOAuthStateRow>(
      this.db,
      `UPDATE web_oauth_states SET consumed_at = $2 WHERE state_hash = $1 AND consumed_at IS NULL AND expires_at > $2
       RETURNING user_id, provider, intent, return_to, verifier`,
      [stateHash, now],
    );
  }

  /**
   * Links a Supabase user to a Doddy account. `taken`: it already belongs to another account, and
   * nothing changes (accounts are never merged, ADR-600).
   */
  async linkWebIdentity(identityId: string, userId: string, provider: string, now: number): Promise<"linked" | "already" | "taken"> {
    return this.db.transaction(async (tx) => {
      const inserted = await tx.query(
        "INSERT INTO web_identities (identity_id, user_id, provider, created_at) VALUES ($1, $2, $3, $4) ON CONFLICT (identity_id) DO NOTHING",
        [identityId, userId, provider, now],
      );
      if (inserted.rowCount === 1) return "linked";
      const owner = await this.one<{ user_id: string }>(tx, "SELECT user_id FROM web_identities WHERE identity_id = $1", [identityId]);
      return owner?.user_id === userId ? "already" : "taken";
    });
  }

  /**
   * Makes a Doddy account on the web (ADR-818): the account row and its Google or Apple sign-in, in
   * one transaction. `existing`: that sign-in got an account a moment ago (another tab); nothing new is made.
   */
  async createWebAccount(input: { userId: string; identityId: string; provider: string; now: number }): Promise<{ userId: string; created: boolean } | null> {
    return this.db.transaction(async (tx) => {
      const inserted = await tx.query(
        "INSERT INTO web_identities (identity_id, user_id, provider, created_at) VALUES ($1, $2, $3, $4) ON CONFLICT (identity_id) DO NOTHING",
        [input.identityId, input.userId, input.provider, input.now],
      );
      if (inserted.rowCount === 1) {
        // The account's id can be the Supabase user's own (decision 2026-11-09-web-sign-in-same-account), so a
        // person who unlinked that sign-in and signs in with it again meets the account they made before.
        await tx.query("INSERT INTO web_accounts (user_id, provider, created_at) VALUES ($1, $2, $3) ON CONFLICT (user_id) DO NOTHING", [input.userId, input.provider, input.now]);
        return { userId: input.userId, created: true };
      }
      const owner = await this.one<{ user_id: string }>(tx, "SELECT user_id FROM web_identities WHERE identity_id = $1", [input.identityId]);
      return owner ? { userId: owner.user_id, created: false } : null;
    });
  }

  /** True for an account made on the web (it has no iPhone to delete it from). */
  async isWebAccount(userId: string): Promise<boolean> {
    return (await this.one<{ user_id: string }>(this.db, "SELECT user_id FROM web_accounts WHERE user_id = $1", [userId])) !== null;
  }

  /** The Doddy account a Supabase user is linked to, or null. */
  async webIdentityOwner(identityId: string): Promise<string | null> {
    return (await this.one<{ user_id: string }>(this.db, "SELECT user_id FROM web_identities WHERE identity_id = $1", [identityId]))?.user_id ?? null;
  }

  async webIdentities(userId: string): Promise<WebIdentityRow[]> {
    return (
      await this.db.query<WebIdentityRow>(
        "SELECT identity_id, user_id, provider, created_at FROM web_identities WHERE user_id = $1 ORDER BY created_at, identity_id",
        [userId],
      )
    ).rows;
  }

  /**
   * An Apple or Google sign-in made in the iPhone's sheet, waiting for that iPhone to confirm it with
   * its own session (ADR-818). `codeHash` is the SHA-256 of the code the sheet ended with.
   */
  async createPendingLink(input: { codeHash: string; userId: string; identityId: string; provider: string; now: number; ttlMs: number; intent?: "link" | "join" }): Promise<void> {
    await this.db.query(
      "INSERT INTO web_link_pending (code_hash, user_id, identity_id, provider, intent, created_at, expires_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
      [input.codeHash, input.userId, input.identityId, input.provider, input.intent ?? "link", input.now, input.now + input.ttlMs],
    );
  }

  /** Uses a pending link once, only for the account that asked for it; anything else returns null and changes nothing. */
  async consumePendingLink(codeHash: string, userId: string, now: number, intent: "link" | "join" = "link"): Promise<{ identity_id: string; provider: string } | null> {
    return this.one<{ identity_id: string; provider: string }>(
      this.db,
      `UPDATE web_link_pending SET consumed_at = $3 WHERE code_hash = $1 AND user_id = $2 AND intent = $4 AND consumed_at IS NULL AND expires_at > $3
       RETURNING identity_id, provider`,
      [codeHash, userId, now, intent],
    );
  }

  // ------------------------------------------------------------ an account taking over an iPhone's data (decision 2026-11-08-required-account)

  /** The earlier user id this Doddy account (a Supabase user) took over, or null. */
  async linkedUserOf(subject: string): Promise<string | null> {
    return (await this.one<{ user_id: string }>(this.db, "SELECT user_id FROM account_links WHERE subject = $1", [subject]))?.user_id ?? null;
  }

  /** True once some Doddy account has taken over this user id: its own device sign-in is retired then. */
  async isLinkedUser(userId: string): Promise<boolean> {
    return (await this.one<{ one: number }>(this.db, "SELECT 1 AS one FROM account_links WHERE user_id = $1", [userId])) !== null;
  }

  /**
   * Lets the Doddy account `subject` take over `userId`'s data, once and never merged (ADR-600):
   * - `already`: this exact pair is linked (a repeat is harmless);
   * - `subject_taken`: the account already took over other data;
   * - `user_taken`: another account took over this data;
   * - `account_has_data`: the account has data of its own, which would have to be merged.
   * The route links only with a code the iPhone asked for (`linkAccountWithCode`); this is for tests and
   * tools that already know both ids.
   */
  linkAccount(subject: string, userId: string, now: number): Promise<AccountLinkOutcome> {
    return this.db.transaction((tx) => this.linkAccountIn(tx, subject, userId, now));
  }

  private async linkAccountIn(tx: Queryable, subject: string, userId: string, now: number): Promise<AccountLinkOutcome> {
    const mine = await this.one<{ user_id: string }>(tx, "SELECT user_id FROM account_links WHERE subject = $1", [subject]);
    if (mine) return mine.user_id === userId ? "already" : "subject_taken";
    if (await this.one<{ one: number }>(tx, "SELECT 1 AS one FROM account_links WHERE user_id = $1", [userId])) return "user_taken";
    if (subject !== userId) {
      for (const table of ERASED_TABLES) {
        if (table === "account_links" || table === "account_link_codes") continue;
        if (await this.one<{ one: number }>(tx, `SELECT 1 AS one FROM ${table} WHERE user_id = $1 LIMIT 1`, [subject])) return "account_has_data";
      }
    }
    // Two links at once: the keys decide, and the loser reads what won.
    const inserted = await tx.query("INSERT INTO account_links (subject, user_id, linked_at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING", [subject, userId, now]);
    if (inserted.rowCount === 1) return "linked";
    const now2 = await this.one<{ user_id: string }>(tx, "SELECT user_id FROM account_links WHERE subject = $1", [subject]);
    return now2 ? (now2.user_id === userId ? "already" : "subject_taken") : "user_taken";
  }

  /**
   * A one-time link code for this iPhone's own user id, asked for by its own device session. Any earlier
   * code of this iPhone stops working. Only the hash is stored.
   */
  async createAccountLinkCode(userId: string, codeHash: string, now: number, ttlMs: number): Promise<void> {
    await this.db.transaction(async (tx) => {
      await tx.query("DELETE FROM account_link_codes WHERE user_id = $1", [userId]);
      await tx.query("INSERT INTO account_link_codes (code_hash, user_id, created_at, expires_at) VALUES ($1, $2, $3, $4)", [codeHash, userId, now, now + ttlMs]);
    });
  }

  /**
   * The account `subject` takes over the data of the iPhone the code was issued to. The code is used up
   * in the same transaction, whatever the outcome; `bad_code` when it is unknown, used or expired.
   */
  linkAccountWithCode(subject: string, codeHash: string, now: number): Promise<AccountLinkOutcome | "bad_code"> {
    return this.db.transaction(async (tx) => {
      const code = await this.one<{ user_id: string }>(
        tx,
        "DELETE FROM account_link_codes WHERE code_hash = $1 AND expires_at > $2 RETURNING user_id",
        [codeHash, now],
      );
      if (!code) return "bad_code";
      return this.linkAccountIn(tx, subject, code.user_id, now);
    });
  }

  /** Link codes past their expiry (never used). Hourly, with the other sweeps. */
  async pruneAccountLinkCodes(now: number): Promise<number> {
    return (await this.db.query("DELETE FROM account_link_codes WHERE expires_at < $1", [now])).rowCount;
  }

  /**
   * The iPhone takes its data back from the account that took it over, within `windowMs` of the link.
   * `not_linked` when there is no link (also a repeat after a lost answer); `too_late` past the window.
   */
  async undoAccountLink(userId: string, now: number, windowMs: number): Promise<{ outcome: "undone" | "not_linked" | "too_late"; ended: LinkEnded | null }> {
    const result = await this.db.transaction(async (tx) => {
      const link = await this.one<AccountLinkRow>(tx, "SELECT subject, user_id, linked_at FROM account_links WHERE user_id = $1", [userId]);
      if (!link) return { outcome: "not_linked" as const, ended: null };
      if (now - Number(link.linked_at) > windowMs) return { outcome: "too_late" as const, ended: null };
      return { outcome: "undone" as const, ended: await this.unlinkIn(tx, link, now) };
    });
    if (result.ended) this.devicesChanged();
    return result;
  }

  /**
   * The operator ends a link, whenever it was made (`npm run account:unlink`): found by the account (a
   * Supabase user id, `subject`) or by the data's user id. Null when there is no such link.
   */
  async unlinkAccount(id: string, now: number): Promise<(AccountLinkRow & { ended: LinkEnded }) | null> {
    const result = await this.db.transaction(async (tx) => {
      const link =
        (await this.one<AccountLinkRow>(tx, "SELECT subject, user_id, linked_at FROM account_links WHERE subject = $1", [id])) ??
        (await this.one<AccountLinkRow>(tx, "SELECT subject, user_id, linked_at FROM account_links WHERE user_id = $1", [id]));
      if (!link) return null;
      return { ...link, linked_at: Number(link.linked_at), ended: await this.unlinkIn(tx, link, now) };
    });
    if (result) this.devicesChanged();
    return result;
  }

  /**
   * Removes the link and every way into the data opened since it was made, so the account keeps no way
   * in: browser sessions (revoked), Apple or Google sign-ins linked to the data, other iPhones that joined
   * it, and sign-in codes and tickets not yet used. Data written meanwhile stays with the data. The
   * iPhone's own device token works again: it is refused only while its data is linked.
   */
  private async unlinkIn(tx: Queryable, link: AccountLinkRow, now: number): Promise<LinkEnded> {
    const since = Number(link.linked_at);
    await tx.query("DELETE FROM account_links WHERE subject = $1", [link.subject]);
    const count = async (sql: string) => (await tx.query(sql, [link.user_id, since])).rowCount;
    return {
      webSessions: (await tx.query(
        "UPDATE web_sessions SET revoked_at = $3 WHERE user_id = $1 AND created_at >= $2 AND revoked_at IS NULL",
        [link.user_id, since, now],
      )).rowCount,
      webIdentities: await count("DELETE FROM web_identities WHERE user_id = $1 AND created_at >= $2"),
      deviceJoins: await count("DELETE FROM device_joins WHERE user_id = $1 AND created_at >= $2"),
      pending:
        (await count("DELETE FROM web_link_codes WHERE user_id = $1 AND created_at >= $2")) +
        (await count("DELETE FROM web_link_pending WHERE user_id = $1 AND created_at >= $2")) +
        (await count("DELETE FROM web_oauth_states WHERE user_id = $1 AND created_at >= $2")),
    };
  }

  // ------------------------------------------------------------ an iPhone using another account (ADR-819)

  /**
   * The account this iPhone (its own device user) uses instead of its own, or null. With `notBefore` (a time in ms) a join
   * last made before it has ended and reads as none: callers pass now minus DODDY_DEVICE_JOIN_DAYS.
   */
  async deviceJoin(
    deviceUserId: string,
    notBefore = 0,
  ): Promise<{ user_id: string; provider: string; created_at: number; renewed_at: number } | null> {
    return this.one<{ user_id: string; provider: string; created_at: number; renewed_at: number }>(
      this.db,
      "SELECT user_id, provider, created_at, renewed_at FROM device_joins WHERE device_user_id = $1 AND renewed_at > $2",
      [deviceUserId, notBefore],
    );
  }

  /**
   * This iPhone now signs in to `userId` (replacing any earlier choice), with the linked sign-in `identityId` it was made
   * with. Signing in again with the same account renews the join and keeps the moment it was first made. The iPhone's row
   * is made here if it has none yet, so every join has an iPhone to list.
   */
  async setDeviceJoin(deviceUserId: string, userId: string, provider: string, now: number, identityId: string | null = null): Promise<void> {
    await this.db.transaction(async (tx) => {
      await tx.query(
        `INSERT INTO device_joins (device_user_id, user_id, provider, created_at, identity_id, renewed_at) VALUES ($1, $2, $3, $4, $5, $4)
         ON CONFLICT (device_user_id) DO UPDATE SET
           created_at = CASE WHEN device_joins.user_id = EXCLUDED.user_id THEN device_joins.created_at ELSE EXCLUDED.created_at END,
           user_id = EXCLUDED.user_id, provider = EXCLUDED.provider, identity_id = EXCLUDED.identity_id, renewed_at = EXCLUDED.renewed_at`,
        [deviceUserId, userId, provider, now, identityId],
      );
      await tx.query(
        "INSERT INTO devices (device_id, device_user_id, first_seen_at, last_seen_at) VALUES ($1, $2, $3, $3) ON CONFLICT (device_user_id) DO NOTHING",
        [randomUUID(), deviceUserId, now],
      );
    });
    this.devicesChanged();
  }

  /** Back to the iPhone's own account. False when it wasn't using another. */
  async removeDeviceJoin(deviceUserId: string): Promise<boolean> {
    const left = (await this.db.query("DELETE FROM device_joins WHERE device_user_id = $1", [deviceUserId])).rowCount === 1;
    if (left) this.devicesChanged();
    return left;
  }

  // ------------------------------------------------------------ stored iPhones (decision 2026-11-12-account-and-device-tokens, part c)

  /**
   * An iPhone has signed in: makes its row (with `id`) or finds it, and notes that it was seen. Returns the row's id, or
   * null when the iPhone was revoked: signing in doesn't undo that. One statement, so a revoke committing at the same
   * moment is either seen here or ends the token this sign-in is about to make (`DeviceRegistry.allows`).
   */
  async registerDevice(deviceUserId: string, now: number, id: string): Promise<string | null> {
    const row = await this.one<{ device_id: string }>(
      this.db,
      `INSERT INTO devices (device_id, device_user_id, first_seen_at, last_seen_at) VALUES ($1, $2, $3, $3)
       ON CONFLICT (device_user_id) DO UPDATE SET last_seen_at = GREATEST(devices.last_seen_at, EXCLUDED.last_seen_at)
       WHERE devices.revoked_at IS NULL
       RETURNING device_id`,
      [id, deviceUserId, now],
    );
    return row?.device_id ?? null;
  }

  /** True when this iPhone (its own user id) was revoked. No row, or a row that isn't revoked: false. */
  async isDeviceRevoked(deviceUserId: string): Promise<boolean> {
    return (await this.one<{ one: number }>(this.db, "SELECT 1 AS one FROM devices WHERE device_user_id = $1 AND revoked_at IS NOT NULL", [deviceUserId])) !== null;
  }

  /** What the verifier needs about one stored iPhone, or null when there is no such row. */
  async deviceState(deviceId: string): Promise<DeviceStateRow | null> {
    const row = await this.one<DeviceStateRow>(
      this.db,
      `SELECT d.device_user_id, d.revoked_at, d.last_seen_at, d.account_id, j.user_id AS join_user_id, j.renewed_at AS join_renewed_at
       FROM devices d LEFT JOIN device_joins j ON j.device_user_id = d.device_user_id
       WHERE d.device_id = $1`,
      [deviceId],
    );
    return row ? { ...row, revoked_at: row.revoked_at === null ? null : Number(row.revoked_at), last_seen_at: Number(row.last_seen_at) } : null;
  }

  /**
   * Notes that a live iPhone was seen, but only when its last note is at least `minGapMs` old, so a busy iPhone writes about
   * once an hour and not once a request. True when it wrote.
   */
  async touchDevice(deviceId: string, now: number, minGapMs: number): Promise<boolean> {
    return (
      (await this.db.query("UPDATE devices SET last_seen_at = $2 WHERE device_id = $1 AND revoked_at IS NULL AND last_seen_at <= $2::bigint - $3::bigint", [deviceId, now, minGapMs])).rowCount === 1
    );
  }

  /**
   * An iPhone signs in to the backend with the Doddy account's own token (`POST /v1/session/account`, `accountSession.ts`):
   * makes its row for this account, or finds it, and notes that it was seen. One row per account and iPhone, whatever the
   * number of exchanges (`deviceKey` is the same each time). All in one transaction, so a deletion or a second exchange
   * committing at the same moment is either seen here or ends what this makes:
   * - the account was cut off at or after `issuedAt` (deleted a moment ago): no row, `cut_off`;
   * - a live row: `renewed`, the same id, last seen moved;
   * - a revoked row: the account's own fresh sign-in is the deliberate way back, so the row gets a NEW id and is live again.
   *   What named the old id stays dead (a token that names a row the database no longer has is refused);
   * - no row: made, unless the account already has `maxPerAccount` live iPhones (`limit`, nothing written). When its rows (live
   *   and revoked) reach the limit, its revoked ones are cleared first so they can't pile up.
   * Never touches a row the device sign-in made.
   */
  async registerAccountDevice(input: AccountDeviceRegistration): Promise<AccountDeviceResult> {
    const result = await this.db.transaction(async (tx): Promise<AccountDeviceResult> => {
      const floor = await this.one<{ valid_after: number }>(tx, "SELECT valid_after FROM token_floor WHERE user_id = $1", [input.accountId]);
      if (floor && Number(floor.valid_after) > input.issuedAt) return { kind: "cut_off" };
      const known = await this.one<{ device_id: string; revoked_at: number | null; account_id: string | null }>(
        tx,
        "SELECT device_id, revoked_at, account_id FROM devices WHERE device_user_id = $1",
        [input.deviceKey],
      );
      if (known && known.account_id !== input.accountId) throw new Error("an account row was expected");
      if (known && known.revoked_at === null) {
        await tx.query("UPDATE devices SET last_seen_at = GREATEST(last_seen_at, $2) WHERE device_id = $1", [known.device_id, input.now]);
        return { kind: "stored", id: known.device_id, how: "renewed" };
      }
      const count = async (where: string) =>
        Number((await this.one<{ n: number | string }>(tx, `SELECT count(*) AS n FROM devices WHERE account_id = $1 ${where}`, [input.accountId]))?.n ?? 0);
      if ((await count("AND revoked_at IS NULL")) >= input.maxPerAccount) return { kind: "limit" };
      if ((await count("")) >= input.maxPerAccount) {
        await tx.query("DELETE FROM devices WHERE account_id = $1 AND revoked_at IS NOT NULL AND device_user_id <> $2", [input.accountId, input.deviceKey]);
      }
      if (known) {
        await tx.query("UPDATE devices SET device_id = $2, revoked_at = NULL, first_seen_at = $3, last_seen_at = $3 WHERE device_user_id = $1", [input.deviceKey, input.id, input.now]);
        return { kind: "stored", id: input.id, how: "returned" };
      }
      await tx.query("INSERT INTO devices (device_id, device_user_id, first_seen_at, last_seen_at, account_id) VALUES ($1, $2, $3, $3, $4)", [input.id, input.deviceKey, input.now, input.accountId]);
      return { kind: "stored", id: input.id, how: "new" };
    });
    // A row cleared or given a new id: anything remembered about the old one is dropped now.
    if (result.kind === "stored" && result.how !== "renewed") this.devicesChanged();
    return result;
  }

  /**
   * The iPhones that use `accountId` now, oldest first: those whose join to it hasn't ended (`joinNotBefore`, a time in ms),
   * those with no join whose own user id it is, and those this account signed in with an account session (the account itself,
   * or an account that took over the data of `accountId`). Revoked ones are listed, marked.
   */
  async listDevices(accountId: string, joinNotBefore: number, limit: number): Promise<DeviceListRow[]> {
    const rows = (
      await this.db.query<DeviceListRow>(
        `SELECT d.device_id, d.first_seen_at, d.last_seen_at, d.revoked_at,
                j.provider AS join_provider, j.created_at AS join_created_at, j.renewed_at AS join_renewed_at
         FROM devices d LEFT JOIN device_joins j ON j.device_user_id = d.device_user_id AND j.renewed_at > $2
         WHERE j.user_id = $1 OR (j.device_user_id IS NULL AND d.device_user_id = $1) OR d.account_id = $1
            OR EXISTS (SELECT 1 FROM account_links l WHERE l.user_id = $1 AND l.subject = d.account_id)
         ORDER BY d.first_seen_at, d.device_id LIMIT $3`,
        [accountId, joinNotBefore, limit],
      )
    ).rows;
    return rows.map((r) => ({
      ...r,
      first_seen_at: Number(r.first_seen_at),
      last_seen_at: Number(r.last_seen_at),
      revoked_at: r.revoked_at === null ? null : Number(r.revoked_at),
    }));
  }

  /**
   * Revokes one iPhone of `accountId`, the one asking. Null when no iPhone with that id uses that account now (an unknown
   * id and another account's look the same). Otherwise the moment it was revoked, read back from what is stored: a repeat
   * answers the first moment. The first revoke also cuts off the account's tokens that name no iPhone (`device_cutoffs`):
   * one of them may be this iPhone's, from before iPhones were stored. A write that fails throws, so no one is told a
   * revoke happened that didn't.
   */
  async revokeDevice(accountId: string, deviceId: string, joinNotBefore: number, now: number): Promise<number | null> {
    const done = await this.db.transaction(async (tx) => {
      const row = await this.one<{ device_user_id: string; revoked_at: number | null; join_user_id: string | null; account_id: string | null }>(
        tx,
        `SELECT d.device_user_id, d.revoked_at, d.account_id, CASE WHEN j.renewed_at > $2 THEN j.user_id END AS join_user_id
         FROM devices d LEFT JOIN device_joins j ON j.device_user_id = d.device_user_id WHERE d.device_id = $1`,
        [deviceId, joinNotBefore],
      );
      if (!row) return null;
      if (row.account_id !== null) {
        // An iPhone's account session: the account's own, or the account that took over its data. Its tokens name this
        // row, so ending the row ends them; there are none that name no iPhone to cut off, and nobody else's are touched.
        const mine =
          row.account_id === accountId ||
          (await this.one<{ one: number }>(tx, "SELECT 1 AS one FROM account_links WHERE subject = $1 AND user_id = $2", [row.account_id, accountId])) !== null;
        if (!mine) return null;
        if (row.revoked_at === null) await tx.query("UPDATE devices SET revoked_at = $2 WHERE device_id = $1 AND revoked_at IS NULL", [deviceId, now]);
        return { cutoffs: [] as DeviceChange["cutoffs"] };
      }
      const uses = row.join_user_id ?? row.device_user_id;
      if (uses !== accountId) return null;
      if (row.revoked_at !== null) return { cutoffs: [] as DeviceChange["cutoffs"] };
      await tx.query("UPDATE devices SET revoked_at = $2 WHERE device_id = $1 AND revoked_at IS NULL", [deviceId, now]);
      const cutoffs: DeviceChange["cutoffs"] = [];
      for (const account of new Set([uses, row.device_user_id])) cutoffs.push(await this.cutOffDeviceTokens(tx, account, now));
      return { cutoffs };
    });
    if (!done) return null;
    this.devicesChanged(done.cutoffs);
    const stored = await this.one<{ revoked_at: number | null }>(this.db, "SELECT revoked_at FROM devices WHERE device_id = $1", [deviceId]);
    if (!stored || stored.revoked_at === null) throw new Error("the revoke was not stored");
    return Number(stored.revoked_at);
  }

  /** The second before which this account's tokens that name no iPhone no longer work; 0 when none was cut off. */
  async deviceCutoff(userId: string): Promise<number> {
    return Number((await this.one<{ valid_after: number }>(this.db, "SELECT valid_after FROM device_cutoffs WHERE user_id = $1", [userId]))?.valid_after ?? 0);
  }

  /** Cuts off the account's tokens that name no iPhone, dated up to now. Inside the caller's transaction. */
  private async cutOffDeviceTokens(tx: Queryable, userId: string, now: number): Promise<{ userId: string; validAfter: number }> {
    const validAfter = Math.floor(now / 1000) + 1;
    await tx.query(
      `INSERT INTO device_cutoffs (user_id, valid_after) VALUES ($1, $2)
       ON CONFLICT (user_id) DO UPDATE SET valid_after = GREATEST(device_cutoffs.valid_after, EXCLUDED.valid_after)`,
      [userId, validAfter],
    );
    return { userId, validAfter };
  }

  /**
   * iPhones not seen since `before` (a time in ms) and never revoked. A revoked iPhone of the device sign-in is kept, so waiting
   * never brings it back. An iPhone's account session has no such rule (the account's own sign-in is the way back, and
   * makes a new row), so its revoked row goes when it has been idle as long.
   */
  async pruneDevices(before: number): Promise<number> {
    return (await this.db.query("DELETE FROM devices WHERE last_seen_at < $1 AND (revoked_at IS NULL OR account_id IS NOT NULL)", [before])).rowCount;
  }

  /** Cut-offs older than any token they cover (31 days, like `pruneTokenFloors`). */
  async pruneDeviceCutoffs(now: number): Promise<number> {
    const before = Math.floor(now / 1000) - TOKEN_FLOOR_KEPT_DAYS * 86_400;
    return (await this.db.query("DELETE FROM device_cutoffs WHERE valid_after < $1", [before])).rowCount;
  }

  /**
   * A Google or Apple sign-in with no Doddy account yet, waiting for the person to say "create my
   * account" (ADR-818). It belongs to no account, so it has no `user_id`; it lasts minutes.
   */
  async createPendingSignup(input: { codeHash: string; identityId: string; provider: string; now: number; ttlMs: number }): Promise<void> {
    await this.db.query(
      "INSERT INTO web_signup_pending (code_hash, identity_id, provider, created_at, expires_at) VALUES ($1, $2, $3, $4, $5)",
      [input.codeHash, input.identityId, input.provider, input.now, input.now + input.ttlMs],
    );
  }

  /** Uses a pending sign-up once: unknown, used or expired returns null. */
  async consumePendingSignup(codeHash: string, now: number): Promise<{ identity_id: string; provider: string } | null> {
    return this.one<{ identity_id: string; provider: string }>(
      this.db,
      `UPDATE web_signup_pending SET consumed_at = $2 WHERE code_hash = $1 AND consumed_at IS NULL AND expires_at > $2
       RETURNING identity_id, provider`,
      [codeHash, now],
    );
  }

  /**
   * Removes one of `userId`'s linked sign-ins. False when it isn't theirs. Every iPhone join made with it ends in the same
   * transaction: a join that names the sign-in, and one made before joins named it (no sign-in recorded) with the same
   * kind of sign-in, so an unlink can end a little more than it needs to and never less. The iPhones go back to their own
   * accounts and their rows stay. Tokens that name no iPhone and belong to the account are cut off too (`device_cutoffs`),
   * because one of them may be an iPhone whose join just ended.
   */
  async unlinkWebIdentity(userId: string, identityId: string, now = Date.now()): Promise<boolean> {
    const ended = await this.db.transaction(async (tx) => {
      const removed = await tx.query<{ provider: string }>("DELETE FROM web_identities WHERE identity_id = $1 AND user_id = $2 RETURNING provider", [identityId, userId]);
      if (removed.rowCount !== 1) return null;
      const joins = await tx.query(
        "DELETE FROM device_joins WHERE user_id = $1 AND (identity_id = $2 OR (identity_id IS NULL AND provider = $3))",
        [userId, identityId, removed.rows[0]!.provider],
      );
      return { cutoffs: joins.rowCount > 0 ? [await this.cutOffDeviceTokens(tx, userId, now)] : [] };
    });
    if (!ended) return false;
    this.devicesChanged(ended.cutoffs);
    return true;
  }

  /** The live session behind a cookie's token hash: not revoked, not expired, not idle too long. */
  async webSessionByToken(tokenHash: string, now: number, idleMs: number): Promise<WebSessionRow | null> {
    return this.one<WebSessionRow>(
      this.db,
      `SELECT session_id, user_id, browser, os, created_at, last_seen_at, expires_at FROM web_sessions
       WHERE token_hash = $1 AND revoked_at IS NULL AND expires_at > $2 AND last_seen_at > $3`,
      [tokenHash, now, now - idleMs],
    );
  }

  async touchWebSession(sessionId: string, now: number): Promise<void> {
    await this.db.query("UPDATE web_sessions SET last_seen_at = $2 WHERE session_id = $1 AND revoked_at IS NULL", [sessionId, now]);
  }

  /** The user's live browser sessions, newest first. */
  async webSessions(userId: string, now: number, idleMs: number, limit: number): Promise<WebSessionRow[]> {
    return (
      await this.db.query<WebSessionRow>(
        `SELECT session_id, user_id, browser, os, created_at, last_seen_at, expires_at FROM web_sessions
         WHERE user_id = $1 AND revoked_at IS NULL AND expires_at > $2 AND last_seen_at > $3
         ORDER BY created_at DESC, session_id LIMIT $4`,
        [userId, now, now - idleMs, limit],
      )
    ).rows;
  }

  /** Signs one browser out. False when it isn't one of `userId`'s live sessions. */
  async revokeWebSession(userId: string, sessionId: string, now: number): Promise<boolean> {
    const changed = await this.db.query("UPDATE web_sessions SET revoked_at = $3 WHERE session_id = $1 AND user_id = $2 AND revoked_at IS NULL", [sessionId, userId, now]);
    return changed.rowCount === 1;
  }

  /** Codes a day past their expiry, and sessions a day past being revoked, expiring or going idle. */
  async pruneWeb(now: number, idleMs: number): Promise<number> {
    const DAY = 86_400_000;
    return this.db.transaction(async (tx) => {
      const codes =
        (await tx.query("DELETE FROM web_link_codes WHERE expires_at < $1", [now - DAY])).rowCount +
        (await tx.query("DELETE FROM web_oauth_states WHERE expires_at < $1", [now - DAY])).rowCount +
        (await tx.query("DELETE FROM web_link_pending WHERE expires_at < $1", [now - DAY])).rowCount +
        (await tx.query("DELETE FROM web_signup_pending WHERE expires_at < $1", [now - DAY])).rowCount;
      const sessions = (
        await tx.query("DELETE FROM web_sessions WHERE revoked_at < $1 OR expires_at < $1 OR last_seen_at < $2", [now - DAY, now - idleMs - DAY])
      ).rowCount;
      return codes + sessions;
    });
  }

  async usage(counter: string, period: string): Promise<number> {
    const row = await this.one<{ count: number }>(this.db, "SELECT count FROM usage WHERE counter = $1 AND period = $2", [counter, period]);
    return row?.count ?? 0;
  }

  // ------------------------------------------------------------ approvals

  async createApproval(input: {
    userId: string;
    capability: string;
    accountId: string;
    argsDigest: string;
    now: number;
    ttlSeconds: number;
  }): Promise<{ approvalId: string; expiresAt: number }> {
    const approvalId = randomUUID();
    const expiresAt = input.now + input.ttlSeconds * 1000;
    await this.db.transaction(async (tx) => {
      await this.refuseIfCutOff(tx, input.userId);
      await tx.query(
        `INSERT INTO approvals (approval_id, user_id, capability, account_id, args_digest, created_at, expires_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7)`,
        [approvalId, input.userId, input.capability, input.accountId, input.argsDigest, input.now, expiresAt],
      );
    });
    return { approvalId, expiresAt };
  }

  consumeApproval(input: {
    approvalId: string;
    userId: string;
    capability: string;
    accountId: string;
    argsDigest: string;
    now: number;
  }, opts: { checkOnly?: boolean } = {}): Promise<boolean> {
    return this.db.transaction(async (tx) => {
      const row = await this.one<{ user_id: string; capability: string; account_id: string; args_digest: string; expires_at: number; consumed_at: number | null }>(
        tx,
        "SELECT * FROM approvals WHERE approval_id = $1",
        [input.approvalId],
      );
      if (
        !row ||
        row.user_id !== input.userId ||
        row.capability !== input.capability ||
        row.account_id !== input.accountId ||
        row.args_digest !== input.argsDigest ||
        row.consumed_at !== null ||
        row.expires_at <= input.now
      ) {
        return false;
      }
      // checkOnly: would it be accepted? Lets the caller pass its limits first without burning it.
      if (opts.checkOnly) return true;
      const changed = await tx.query(
        "UPDATE approvals SET consumed_at = $1 WHERE approval_id = $2 AND consumed_at IS NULL",
        [input.now, input.approvalId],
      );
      return changed.rowCount === 1;
    });
  }

  /**
   * True when `prepare` issued this approval to this user for this tool and account, and it is unused
   * and unexpired, whatever it is bound to. It says nothing about the arguments, only that a card was
   * made: a write whose approval is bound to a looked-up target checks that before it looks anything up (ADR-708).
   */
  async approvalIssuedFor(input: { approvalId: string; userId: string; capability: string; accountId: string; now: number }): Promise<boolean> {
    const row = await this.one<{ ok: number }>(
      this.db,
      `SELECT 1 AS ok FROM approvals
       WHERE approval_id = $1 AND user_id = $2 AND capability = $3 AND account_id = $4 AND consumed_at IS NULL AND expires_at > $5`,
      [input.approvalId, input.userId, input.capability, input.accountId, input.now],
    );
    return row !== null;
  }

  /**
   * A write's run takes its approval before anything else, its lookup included: one atomic step that
   * only one run can win, so a repeat that arrives meanwhile finds it taken and is told the first try
   * is still running, instead of racing it. Same checks as `approvalIssuedFor`, plus the arguments
   * when `argsDigest` is given (a write without a lookup). `requestDigest` is what this run asked
   * for, kept so a repeat can be held to the same request.
   */
  async startApproval(input: {
    approvalId: string; userId: string; capability: string; accountId: string; argsDigest: string | null; requestDigest: string; now: number;
  }): Promise<boolean> {
    const changed = await this.db.query(
      `UPDATE approvals SET started_at = $7, request_digest = $6
       WHERE approval_id = $1 AND user_id = $2 AND capability = $3 AND account_id = $4 AND ($5::text IS NULL OR args_digest = $5)
         AND started_at IS NULL AND consumed_at IS NULL AND expires_at > $7`,
      [input.approvalId, input.userId, input.capability, input.accountId, input.argsDigest, input.requestDigest, input.now],
    );
    return changed.rowCount === 1;
  }

  /**
   * Gives back an approval a run took but never used: the write wasn't sent (a limit, busy, the lookup
   * found nothing or something else), so the user's yes still works. Never once it was used.
   */
  async releaseApproval(approvalId: string, startedAt: number): Promise<void> {
    await this.db.query(
      "UPDATE approvals SET started_at = NULL, request_digest = NULL WHERE approval_id = $1 AND started_at = $2 AND consumed_at IS NULL",
      [approvalId, startedAt],
    );
  }

  /**
   * Records what happened after a used approval ran (ADR-322). Only the first record counts. For a
   * write that went through, `result` is its fixed result word and receipt summary (no names, no
   * text), which a repeat answers with.
   */
  async finishApproval(approvalId: string, outcome: WriteOutcome, externalId: string | null, now: number, result: { word: string | null; summary: string } | null = null): Promise<void> {
    await this.db.query(
      `UPDATE approvals SET outcome = $1, external_id = $2, finished_at = $3, result_word = $5, result_summary = $6
       WHERE approval_id = $4 AND consumed_at IS NOT NULL AND outcome IS NULL`,
      [outcome, externalId, now, approvalId, result?.word ?? null, result?.summary ?? null],
    );
  }

  /**
   * A write's approval that a run took or used, for the same user, tool and account: what that first
   * run asked for and, once it finished, how it ended. Null when no run has it (never started, given
   * back, or not this user's). `outcome` null: still running, or the server stopped mid-run.
   */
  async approvalRun(input: { approvalId: string; userId: string; capability: string; accountId: string }): Promise<ApprovalRun | null> {
    const row = await this.one<{
      args_digest: string; request_digest: string | null; consumed_at: number | null; outcome: WriteOutcome | null;
      external_id: string | null; result_word: string | null; result_summary: string | null;
    }>(
      this.db,
      `SELECT args_digest, request_digest, consumed_at, outcome, external_id, result_word, result_summary FROM approvals
       WHERE approval_id = $1 AND user_id = $2 AND capability = $3 AND account_id = $4 AND (started_at IS NOT NULL OR consumed_at IS NOT NULL)`,
      [input.approvalId, input.userId, input.capability, input.accountId],
    );
    if (!row) return null;
    return {
      argsDigest: row.args_digest,
      requestDigest: row.request_digest,
      used: row.consumed_at !== null,
      outcome: row.outcome,
      externalId: row.external_id,
      resultWord: row.result_word,
      resultSummary: row.result_summary,
    };
  }

  /**
   * What happened when this approval was used, for the same user, tool, account and (unless
   * `argsDigest` is null, for a tool whose approval is bound to a looked-up target) arguments.
   * Null when it was never used. `outcome` null: used, but its run hasn't finished (or the server
   * stopped mid-run), so it may or may not have gone through.
   */
  async approvalOutcome(input: { approvalId: string; userId: string; capability: string; accountId: string; argsDigest: string | null }): Promise<{
    outcome: WriteOutcome | null;
    externalId: string | null;
  } | null> {
    const row = await this.one<{ outcome: WriteOutcome | null; external_id: string | null }>(
      this.db,
      `SELECT outcome, external_id FROM approvals
       WHERE approval_id = $1 AND user_id = $2 AND capability = $3 AND account_id = $4
         AND ($5::text IS NULL OR args_digest = $5) AND consumed_at IS NOT NULL`,
      [input.approvalId, input.userId, input.capability, input.accountId, input.argsDigest],
    );
    return row ? { outcome: row.outcome, externalId: row.external_id } : null;
  }

  /**
   * Every used approval for this user, tool and account since `since`, newest first, whatever its
   * arguments. Flight booking binds its account to the Duffel offer (`duffel:<offer id>`), so this is
   * every try at booking that offer: one that did or may have gone through blocks another
   * (decision 2026-11-11-flights-kiwi-search-duffel-booking).
   */
  async usedApprovals(input: { userId: string; capability: string; accountId: string; since: number }): Promise<{
    outcome: WriteOutcome | null;
    externalId: string | null;
    consumedAt: number;
  }[]> {
    const result = await this.db.query<{ outcome: WriteOutcome | null; external_id: string | null; consumed_at: number }>(
      `SELECT outcome, external_id, consumed_at FROM approvals
       WHERE user_id = $1 AND capability = $2 AND account_id = $3 AND consumed_at IS NOT NULL AND consumed_at >= $4
       ORDER BY consumed_at DESC LIMIT 20`,
      [input.userId, input.capability, input.accountId, input.since],
    );
    return result.rows.map((r) => ({ outcome: r.outcome, externalId: r.external_id, consumedAt: Number(r.consumed_at) }));
  }

  /**
   * The newest run of the same write (user, tool, arguments) since `since` that did or may have gone
   * through. A run that started and hasn't finished (still running, or the server stopped mid-run) may
   * still go through, so it counts as `outcome_unknown` from the time it started.
   */
  async latestWrite(input: { userId: string; capability: string; argsDigest: string; since: number }): Promise<{ outcome: WriteOutcome; finishedAt: number } | null> {
    const row = await this.one<{ outcome: WriteOutcome; at: number }>(
      this.db,
      `SELECT COALESCE(outcome, 'outcome_unknown') AS outcome, COALESCE(finished_at, started_at) AS at FROM approvals
       WHERE user_id = $1 AND capability = $2 AND args_digest = $3
         AND ((finished_at >= $4 AND outcome IN ('succeeded', 'outcome_unknown')) OR (outcome IS NULL AND started_at >= $4))
       ORDER BY at DESC LIMIT 1`,
      [input.userId, input.capability, input.argsDigest, input.since],
    );
    return row ? { outcome: row.outcome, finishedAt: Number(row.at) } : null;
  }
}

/** How a used approval's run ended (ADR-322). */
export type WriteOutcome = "succeeded" | "outcome_unknown" | "failed";

/** A write's approval as its first run left it (`Store.approvalRun`). */
export interface ApprovalRun {
  /** What the approval was issued for (for a write with a lookup, that includes the target the card showed). */
  argsDigest: string;
  /** What the first run asked for: its arguments (and time zone), without any looked-up target. Null for runs before this was kept. */
  requestDigest: string | null;
  /** Used: the write was (or was about to be) sent. */
  used: boolean;
  outcome: WriteOutcome | null;
  externalId: string | null;
  /** The first run's result word ("sent", "changed", …) and receipt summary, when it went through. */
  resultWord: string | null;
  resultSummary: string | null;
}
