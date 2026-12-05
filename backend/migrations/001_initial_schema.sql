-- 001: the backend's schema as every start created it before the migration runner (decision
-- 2026-12-05-backend-migrations). These are the statements of `SCHEMA_SQL` in backend/src/store.ts on main
-- at 318414a, unchanged apart from indentation. They are all idempotent (IF NOT EXISTS, ON CONFLICT DO NOTHING,
-- WHERE renewed_at IS NULL), so on the production database, which already holds all of it, this migration
-- changes nothing and is only recorded as applied. Timestamps are milliseconds since 1970 (BIGINT). `seq`
-- gives receipts a stable order for rows written in the same millisecond.
--
-- Frozen once merged (test/migrationsFrozen.test.ts): change the schema in a new file, never here.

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
-- Decision 2026-11-08-required-account: a Doddy account (a Supabase user, `subject`) that took over
-- an iPhone's earlier data (`user_id`, the device's own user id), one each way and never merged.
CREATE TABLE IF NOT EXISTS account_links (
  subject TEXT PRIMARY KEY,
  user_id TEXT NOT NULL UNIQUE,
  linked_at BIGINT NOT NULL
);
-- A one-time code the iPhone's own device session asked for (`POST /v1/account/link-device/start`),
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
