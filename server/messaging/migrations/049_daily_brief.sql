-- The daily brief (src/dailyBrief.ts): items the gate held (proactive_decisions, decision 'brief') are told once a day,
-- as one notification at the time the user picked in their own zone. No row means on, at 08:30 (510 minutes), in
-- Polish, until the app says otherwise. last_sent_at: the brief slot last handled, so a day's brief goes once.
-- Nothing here holds content: a switch, a time of day, a language and a time. Deleted with the account.
--
-- A new table only: safe on a live database, and the server from before this file never reads it.
CREATE TABLE IF NOT EXISTS brief_settings (
  account_id   uuid PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
  enabled      boolean NOT NULL DEFAULT true,
  at_minute    smallint NOT NULL DEFAULT 510 CHECK (at_minute BETWEEN 0 AND 1439),
  language     text NOT NULL DEFAULT 'pl' CHECK (language IN ('pl', 'en')),
  last_sent_at timestamptz,
  updated_at   timestamptz NOT NULL DEFAULT now()
);

-- The brief's pass looks only at accounts with something held recently.
CREATE INDEX IF NOT EXISTS proactive_decisions_held ON proactive_decisions (created_at) WHERE decision = 'brief';
