-- Verdicts of the main voice agent's conversation scoring (src/voiceVerdicts.ts). ElevenLabs judges every conversation of
-- the main agent against voice-agent/evaluation.json and sends the result with the workspace post-call webhook; one row
-- per conversation and criterion, so a webhook delivered twice replaces its rows instead of counting twice.
--
-- What is NOT here, on purpose: the judge's rationale (it quotes what the user said), the transcript, any user words, the
-- account and the phone number. Only ids, the verdict and coarse facts of the conversation. Kept 30 days (hourly tidy).
--
-- A new table only: safe on a live database, and the server from before this file never reads it.
CREATE TABLE IF NOT EXISTS voice_verdicts (
  conversation_id   text NOT NULL CHECK (conversation_id ~ '^[A-Za-z0-9_-]{1,128}$'),
  criterion_id      text NOT NULL CHECK (criterion_id ~ '^[A-Za-z0-9_-]{1,64}$'),
  agent_id          text NOT NULL CHECK (agent_id ~ '^[A-Za-z0-9_-]{1,128}$'),
  -- The conversation's UTC start day (the day the webhook came, when ElevenLabs didn't say).
  day               date NOT NULL,
  result            text NOT NULL CHECK (result IN ('success', 'failure', 'unknown')),
  call_successful   text CHECK (call_successful IN ('success', 'failure', 'unknown')),
  duration_bucket   text NOT NULL CHECK (duration_bucket IN ('unknown', 'under_30s', '30s_to_2m', '2m_to_5m', '5m_to_15m', 'over_15m')),
  termination_reason text CHECK (char_length(termination_reason) <= 120),
  -- Names of the tools the agent called (the agent's own tool names, never their arguments or results).
  tool_names        text[] NOT NULL DEFAULT '{}' CHECK (cardinality(tool_names) <= 64),
  received_at       timestamptz NOT NULL,
  PRIMARY KEY (conversation_id, criterion_id)
);

-- The hourly prune (DELETE ... WHERE day < $1) and the owner's weekly digest (WHERE day >= $1).
CREATE INDEX IF NOT EXISTS voice_verdicts_day ON voice_verdicts (day);
