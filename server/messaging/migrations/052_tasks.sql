-- Tasks: the one door the voice agent hands work through (docs/decisions/2026-12-12-one-task-door.md). A task is an
-- errand row with a few more columns, so it keeps the errand's encryption, cancel, receipts and retention. Additive
-- only: constant defaults (no table rewrite), a wider CHECK on one small table, and the previous release keeps
-- working against it (it never reads or writes these columns, and the old errand routes skip task rows).

ALTER TABLE errands
  -- 'errand' is what the app creates today (draft, then approve); 'task' is created and queued in one call.
  ADD COLUMN origin text NOT NULL DEFAULT 'errand' CHECK (origin IN ('errand', 'task')),
  -- quick: a fast model, a few look-ups, answered in the conversation; deep: the errand runner, answered in Messages.
  ADD COLUMN speed text NOT NULL DEFAULT 'deep' CHECK (speed IN ('quick', 'deep')),
  -- A task changed by the user is a new row with revision + 1 that points at the one it replaces.
  ADD COLUMN revision integer NOT NULL DEFAULT 1 CHECK (revision >= 1),
  ADD COLUMN supersedes uuid REFERENCES errands (id) ON DELETE SET NULL,
  -- Whether the user has had the result: spoken in the conversation, seen in the app, or dropped because a newer
  -- revision replaced it. Only the app says spoken or seen; a finished result nobody has had is `pending`.
  ADD COLUMN delivery text NOT NULL DEFAULT 'pending' CHECK (delivery IN ('pending', 'spoken', 'seen', 'dropped')),
  ADD COLUMN delivered_at timestamptz,
  -- When the push or text for a finished quick task went out (it is held back so a result spoken in the conversation
  -- doesn't also buzz the phone).
  ADD COLUMN notified_at timestamptz;

-- Quick tasks are counted apart from the errands' approvals: they are cheap, so their daily cap is higher.
ALTER TABLE errand_usage ADD COLUMN quick_approvals integer NOT NULL DEFAULT 0 CHECK (quick_approvals >= 0);

-- ...and server-wide, with no account in it, like the other paid features (ADR-673).
ALTER TABLE server_daily_usage DROP CONSTRAINT server_daily_usage_feature_check;
ALTER TABLE server_daily_usage ADD CONSTRAINT server_daily_usage_feature_check CHECK (feature IN (
  'assistant', 'deals', 'errands', 'studio', 'news',
  'assistant_new', 'deals_new', 'errands_new', 'studio_new', 'news_new',
  'accounts', 'sms', 'outbound_calls', 'inbound_calls', 'tasks_quick'));

-- Quick results nobody has had yet: read by the app's "what's waiting" call and by the sweeper that sends the push.
CREATE INDEX errands_task_undelivered ON errands (account_id, finished_at)
  WHERE origin = 'task' AND state = 'done' AND delivery = 'pending';
