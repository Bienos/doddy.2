-- What the gate for unasked messages decided (src/proactiveGate.ts): for every item Doddy would tell the user on his
-- own, whether it went as a notification or a text, was held for the daily brief, was never told, or could not be sent.
-- It feeds two owner metrics, "unasked notifications per active user per day" and "held back" (`npm run proactive:digest`,
-- counts only).
--
-- What is NOT here, on purpose: any message text, any words of the task, the page, the story or the file, and any id of
-- the item. Only the account (so the row goes with the account), fixed codes, a score from fixed rules, and the time.
-- Kept 30 days (the hourly tidy).
--
-- A new table only: safe on a live database, and the server from before this file never reads it.
CREATE TABLE IF NOT EXISTS proactive_decisions (
  id         bigserial PRIMARY KEY,
  account_id uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  source     text NOT NULL CHECK (source ~ '^[a-z_]{1,32}$'),
  reason     text NOT NULL CHECK (reason ~ '^[a-z_]{1,40}$'),
  urgency    text NOT NULL CHECK (urgency IN ('awaited', 'deadline', 'routine')),
  score      smallint NOT NULL CHECK (score BETWEEN 0 AND 100),
  decision   text NOT NULL CHECK (decision IN ('push', 'text', 'brief', 'silent', 'waits')),
  rule       text NOT NULL CHECK (rule ~ '^[a-z_]{1,40}$'),
  created_at timestamptz NOT NULL
);

-- The hourly prune and the owner's digest read by time; the daily brief reads one account's recent rows.
CREATE INDEX IF NOT EXISTS proactive_decisions_created ON proactive_decisions (created_at);
CREATE INDEX IF NOT EXISTS proactive_decisions_account ON proactive_decisions (account_id, created_at);
