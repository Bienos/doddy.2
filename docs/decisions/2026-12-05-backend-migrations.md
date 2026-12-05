# The backend's schema is changed by numbered SQL migrations, applied once each at start-up

- **Date:** 2026-12-05
- **Decided by:** proposal, owner approval pending
- **Status:** proposed (the code lands with the pull request that adds this file)
- **Replaces:** the every-start `SCHEMA_SQL` step in `backend/src/store.ts` (ADR-525's "creates its tables at startup")

## Why
`backend/` ran one idempotent script, `SCHEMA_SQL` (76 statements: tables, indexes, 11 `ADD COLUMN IF NOT EXISTS` and a
data backfill), in one transaction at every start. A schema change could only be another `IF NOT EXISTS` statement (no
drop, rename, type change or new constraint), an edit to a `CREATE TABLE` body changed fresh test databases but never
production, every free-plan wake took exclusive locks on a dozen tables, and nothing recorded which version a database
was at. The messaging server already had numbered migrations (`server/messaging/src/db.ts`).

## Decision
- Numbered files `backend/migrations/NNN_name.sql`, read at start-up from the checkout (Render builds and runs inside it;
  `dist/src/migrate.js` finds `../../migrations`). Files rather than TypeScript strings so a migration is plain SQL, any
  statements, reviewed as SQL, like messaging's.
- `migrate()` (`backend/src/migrate.ts`), called by `Store.open` before the server listens (no release step on the free
  plan): one dedicated connection, a **session** advisory lock `4242002` (messaging's is `4242001`, so the two could share
  a database), waits at most 60 s for it; then each migration not in `doddy_backend.schema_migrations (name, applied_at)`
  runs in its own transaction with `lock_timeout = 10s` and no statement timeout, and is recorded in that transaction.
  The connection is closed afterwards, so no setting or lock outlives it.
- `001_initial_schema.sql` is `SCHEMA_SQL` as on `main` at 318414a, statement for statement. It is idempotent, so on the
  production database it changes nothing and is only recorded.
- The row level security guards (`SCHEMA_GUARDS`, decision `2026-11-12-backend-schema-not-exposed`) stay code, not a
  migration: they run inside every migration's transaction (a new table never commits without RLS) and once more on
  every start, so a grant made by hand is taken back at the next start, as before.
- Merged migrations are frozen by name, order and SHA-256 (`backend/test/migrationsFrozen.test.ts`). No down migrations.

## Consequences
- Any schema change is possible, in a reviewed file; a start with nothing pending runs one `SELECT` and the guards
  instead of 76 DDL statements.
- The 001 backfill (`devices` rows for joins without `renewed_at`) now runs once, not at every start. Every join the code
  writes sets `renewed_at`, so nothing depended on the repeat.
- The first deploy of this version logs `db_migrations_applied` with `001_initial_schema.sql`. A start that can't get a
  table lock in 10 s fails and is retried by the next start (before, the 10 s statement timeout did the same).
- `backend/migrations/` is not in `scripts/check_sensitive_paths.sh` yet; the frozen test is what guards merged files.

## Evidence
`npm run typecheck`, `npm test` in `backend/` (PGlite). A throwaway PostgreSQL 16 cluster with a `doddy_backend` role and
schema laid out like Supabase's: two starts of `main`'s code with rows, then the new runner: `001` recorded, `pg_dump
--schema-only` and `--data-only` identical apart from `schema_migrations`; a fresh database made by each version
identical; a held `ACCESS SHARE` lock made the start fail after 10 s with nothing recorded; a held advisory lock made it
wait. Not run against Supabase or Render.
