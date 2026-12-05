-- Indexes for the worker's clean-up statements (database load review, 5 Dec 2026). With no user traffic the worker spent
-- about 32 ms of database time every second, most of it on clean-ups that read whole tables because no index matched
-- their WHERE: old news_sent rows, old and interrupted news_digests, old radar_hits and finished file_watches. Each index
-- below serves exactly one of those statements (src/news/digest.ts, src/news/radar.ts, src/fileWatches.ts).
--
-- New indexes only: safe to apply on a live database, and the server from before this file ignores them. Migrations run
-- in a transaction, so these are plain CREATE INDEX (not CONCURRENTLY): each table takes writes again once its index is
-- built, which at today's sizes is well under a second.

-- DELETE FROM news_sent WHERE sent_at < now() - interval '14 days'
CREATE INDEX IF NOT EXISTS news_sent_sent_at ON news_sent (sent_at);

-- DELETE FROM news_digests WHERE created_at < now() - interval '30 days'
CREATE INDEX IF NOT EXISTS news_digests_created_at ON news_digests (created_at);

-- UPDATE news_digests SET status = 'failed' ... WHERE status = 'building' AND created_at < now() - interval '15 minutes'
-- (every digest pass; only builds in progress are in this index, so it stays tiny).
CREATE INDEX IF NOT EXISTS news_digests_building ON news_digests (created_at) WHERE status = 'building';

-- DELETE FROM radar_hits WHERE found_at < $1 (radar_hits_account leads with account_id, so it can't serve this).
CREATE INDEX IF NOT EXISTS radar_hits_found_at ON radar_hits (found_at);

-- DELETE FROM file_watches WHERE state <> 'watching' AND finished_at < $1
CREATE INDEX IF NOT EXISTS file_watches_finished ON file_watches (finished_at) WHERE state <> 'watching';
