-- Fare watches (owner, 1 Dec 2026: "znajdź mi tanie loty z Warszawy na weekend w lutym"; "daj znać, jak lot
-- Warszawa–Lizbona w marcu spadnie poniżej 300 zł"). The user asks once; the worker searches Kiwi.com for the watch every
-- FARE_WATCHES_CHECK_HOURS, keeps each check's cheapest price, and tells the user only about a clear deal
-- (src/fares/rule.ts). Nothing is booked. New tables only: safe to apply on a live database. Nothing reads them while
-- FARE_WATCHES_ENABLED is "0". Everything is deleted with the account (ON DELETE CASCADE), on DELETE, and when the
-- watch's last travel day has passed.

-- The route, the date window, the nights, the adults and "direct only" exist only as one encrypted blob (AES-256-GCM with
-- MEMORY_ENCRYPTION_KEY, associated data "{account}:fare-watch:{id}"). route_key is an HMAC (a key derived from
-- MEMORY_ENCRYPTION_KEY) of the same fields, so asking for the same watch twice is refused without reading the blob.
-- Plain: the user's price limit in grosze, the language and time zone of the message, and the times the worker needs.
CREATE TABLE fare_watches (
  id                    uuid PRIMARY KEY,
  account_id            uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  key_version           smallint NOT NULL CHECK (key_version BETWEEN 1 AND 32767),
  route_ciphertext      bytea NOT NULL,
  route_key             bytea NOT NULL CHECK (length(route_key) = 16),
  max_price_minor       integer CHECK (max_price_minor BETWEEN 100 AND 10000000),
  language              text NOT NULL CHECK (language IN ('pl', 'en')),
  time_zone             text NOT NULL CHECK (length(time_zone) BETWEEN 1 AND 64),
  created_at            timestamptz NOT NULL,
  -- The day after the window's last departure day: the watch is deleted then.
  ends_at               timestamptz NOT NULL,
  -- When the next check is due. A worker moves it forward when it claims the watch, so one due time is checked once.
  next_check_at         timestamptz NOT NULL,
  last_checked_at       timestamptz,
  -- Checks in a row that got no usable answer from Kiwi.com; the app says so, nothing is invented.
  consecutive_failures  integer NOT NULL DEFAULT 0 CHECK (consecutive_failures BETWEEN 0 AND 1000),
  UNIQUE (account_id, route_key),
  CHECK (ends_at > created_at)
);
CREATE INDEX fare_watches_due ON fare_watches (next_check_at);
CREATE INDEX fare_watches_ends ON fare_watches (ends_at);

-- Each check's cheapest fare, in grosze: what "typical for this route" is worked out from. Only the price and the time.
-- Pruned after 45 days.
CREATE TABLE fare_observations (
  watch_id     uuid NOT NULL REFERENCES fare_watches(id) ON DELETE CASCADE,
  account_id   uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  observed_at  timestamptz NOT NULL,
  price_minor  integer NOT NULL CHECK (price_minor > 0),
  PRIMARY KEY (watch_id, observed_at)
);
CREATE INDEX fare_observations_at ON fare_observations (observed_at);

-- Deals a watch found, once each: deal_key is an HMAC of the watch, the itinerary's dates and the price, so the same deal
-- is never told twice. The itinerary as Kiwi.com gave it (airlines, times, stops, the kiwi.com link) is encrypted
-- (associated data "{account}:fare-deal:{id}"). told_by: 'push' or 'text' when a message was queued, 'app' when it is
-- shown in the app only (quiet hours ran past a day, no device, the day's cap, or notifications off).
CREATE TABLE fare_deals (
  id                 uuid PRIMARY KEY,
  watch_id           uuid NOT NULL REFERENCES fare_watches(id) ON DELETE CASCADE,
  account_id         uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  deal_key           bytea NOT NULL CHECK (length(deal_key) = 16),
  price_minor        integer NOT NULL CHECK (price_minor > 0),
  reason             text NOT NULL CHECK (reason IN ('limit', 'below_typical')),
  -- The median it was measured against ('below_typical') or the user's limit ('limit').
  compared_minor     integer NOT NULL CHECK (compared_minor > 0),
  key_version        smallint NOT NULL CHECK (key_version BETWEEN 1 AND 32767),
  details_ciphertext bytea NOT NULL,
  found_at           timestamptz NOT NULL,
  told_at            timestamptz,
  told_by            text CHECK (told_by IN ('push', 'text', 'app')),
  UNIQUE (watch_id, deal_key),
  CHECK ((told_at IS NULL) = (told_by IS NULL))
);
CREATE INDEX fare_deals_untold ON fare_deals (found_at) WHERE told_at IS NULL;
CREATE INDEX fare_deals_watch ON fare_deals (watch_id, found_at DESC);
