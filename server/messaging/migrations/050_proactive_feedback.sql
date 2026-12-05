-- "Less like this" on items Doddy tells unasked (src/proactiveGate.ts, src/routes/proactiveFeedback.ts).
--
-- proactive_feedback: one row per account and reason code the person asked for less of. While it is there the gate
-- lowers that kind's score for that person, so it is held for the brief or never told; it never raises anything.
-- "Show these again" deletes the rows. Goes with the account.
--
-- proactive_signals: the owner's counts of "less like this", "show these again" and the notifications switch turned
-- off or on (`npm run proactive:digest`). Fixed codes and the time only, no item, no words. Kept 30 days (the hourly
-- tidy, as proactive_decisions).
--
-- New tables only: safe on a live database, and the server from before this file never reads them.
CREATE TABLE IF NOT EXISTS proactive_feedback (
  account_id uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  reason     text NOT NULL CHECK (reason ~ '^[a-z_]{1,40}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, reason)
);

CREATE TABLE IF NOT EXISTS proactive_signals (
  id         bigserial PRIMARY KEY,
  account_id uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  signal     text NOT NULL CHECK (signal IN ('less_like_this', 'show_again', 'notifications_off', 'notifications_on')),
  reason     text CHECK (reason ~ '^[a-z_]{1,40}$'),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS proactive_signals_created ON proactive_signals (created_at);
