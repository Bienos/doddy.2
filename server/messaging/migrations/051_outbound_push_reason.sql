-- The gate's reason code on a notification Doddy sends unasked (src/proactiveGate.ts, REASONS; src/outbox.ts, pushData).
--
-- The push carries it next to its kind (`{"doddy":{"kind":"fare-watch","reason":"fare_below_typical","adjustable":true}}`),
-- so the iPhone can offer "Less like this" and "Why this?" on the notification itself for kinds Doddy tells on his own.
-- A fixed code from the server's own list, never words: the payload is readable on the Lock Screen. Null for every other
-- message (texts, the daily brief, pushes that don't pass the gate).
--
-- A new nullable column with no default and no constraint: a catalog change only, safe on a live table, and the server
-- from before this file never reads it. The code writes only codes in REASONS (outbox.ts, enqueue).
ALTER TABLE outbound_messages ADD COLUMN IF NOT EXISTS push_reason text;
