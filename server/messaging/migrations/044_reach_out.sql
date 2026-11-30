-- How Doddy may reach the user on his own (decision docs/decisions/2026-11-29-doddy-does-more-on-his-own.md, step 3;
-- docs/decisions/2026-11-30-doddy-reaches-you.md): when a task he worked on ends or something he follows changes.
-- push_enabled: a notification on the iPhone. text_enabled: a text to the user's own verified number when a notification
-- can't reach them (it also needs their Texts from Doddy consent and no STOP, as every text does). No row means both on,
-- as the owner decided on 29 Nov ("He can contact me on his own"); the app shows both switches in Settings.
CREATE TABLE reach_out_settings (
  account_id   uuid PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
  push_enabled boolean NOT NULL DEFAULT true,
  text_enabled boolean NOT NULL DEFAULT true,
  updated_at   timestamptz NOT NULL DEFAULT now()
);

-- Unasked texts have their own small daily count per account, inside the account's texts to itself.
-- The list keeps every scope earlier migrations allow (039 added sms_contact_account).
ALTER TABLE daily_counters DROP CONSTRAINT daily_counters_scope_check,
  ADD CONSTRAINT daily_counters_scope_check
  CHECK (scope IN ('signup_ip', 'sms_account', 'news_account', 'sms_contact_account', 'reach_out_text_account'));
