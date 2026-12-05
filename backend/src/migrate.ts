import { readdir, readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { type Connection, type Database, SCHEMA } from "./db.js";

/**
 * The backend's schema migrations (decision 2026-12-05-backend-migrations), in the style of the messaging server's
 * (`server/messaging/src/db.ts`): numbered SQL files in `backend/migrations/`, applied in name order at start-up, each
 * once and in its own transaction, recorded in `doddy_backend.schema_migrations`. Render's free plan has no release
 * step, so the server runs them itself before it listens. Merged files are frozen (`test/migrationsFrozen.test.ts`).
 */

/** dist/src/migrate.js → ../../migrations, which is backend/migrations: Render runs the build inside the checkout. */
export const MIGRATIONS_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../migrations");

/** `NNN_lowercase_words.sql`. */
export const MIGRATION_FILE = /^\d{3}_[a-z0-9_]+\.sql$/;

/**
 * The session advisory lock one migrating process holds, so two starts (a deploy overlapping a wake-up) never migrate
 * at once. Not the messaging server's 4242001, so the two can share a database one day.
 */
export const MIGRATION_LOCK_KEY = 4242002;

/** How long a start waits for another process's migrations before it gives up (and fails, to be started again). */
export const MIGRATION_LOCK_WAIT = "60s";

/**
 * How long one statement of a migration (or of the guards) may wait for a table lock. A busy table makes the start fail
 * after this, with its transaction rolled back, instead of hanging. The statement itself has no time limit: the pool's
 * 10 s `statement_timeout` (`db.ts`) is not applied on the migration connection, so a slow index build can finish.
 */
export const MIGRATION_DDL_LOCK_TIMEOUT = "10s";

export interface Migration {
  /** The file name, as recorded in `schema_migrations`. */
  name: string;
  sql: string;
}

/** The migration files, in the order they apply. */
export async function loadMigrations(dir: string = MIGRATIONS_DIR): Promise<Migration[]> {
  const names = (await readdir(dir)).filter((name) => MIGRATION_FILE.test(name)).sort();
  return Promise.all(names.map(async (name) => ({ name, sql: await readFile(path.join(dir, name), "utf8") })));
}

export interface MigrateOptions {
  /** Default: every file in `MIGRATIONS_DIR`. */
  migrations?: readonly Migration[] | undefined;
  /**
   * Idempotent statements run inside every migration's transaction, after its SQL, and once more on every start, in a
   * transaction of their own (`SCHEMA_GUARDS` in `store.ts`: row level security on every table, and nothing for
   * Supabase's API roles). Every start, not once, so a table a migration adds and a grant made by hand are both caught.
   */
  guards?: readonly string[] | undefined;
}

/** Applies the migrations not yet recorded, then the guards. Returns the names it applied, in order. */
export async function migrate(db: Database, options: MigrateOptions = {}): Promise<string[]> {
  const migrations = options.migrations ?? (await loadMigrations());
  const guards = options.guards ?? [];
  return db.withConnection(async (connection) => {
    await connection.exec(`SET statement_timeout = 0; SET lock_timeout = '${MIGRATION_LOCK_WAIT}'`);
    try {
      await connection.query("SELECT pg_advisory_lock($1)", [MIGRATION_LOCK_KEY]);
      try {
        await connection.exec(`SET lock_timeout = '${MIGRATION_DDL_LOCK_TIMEOUT}'`);
        await connection.exec(
          `CREATE TABLE IF NOT EXISTS ${SCHEMA}.schema_migrations (name TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now())`,
        );
        const done = new Set(
          (await connection.query<{ name: string }>(`SELECT name FROM ${SCHEMA}.schema_migrations`)).rows.map((row) => row.name),
        );
        const applied: string[] = [];
        for (const migration of migrations) {
          if (done.has(migration.name)) continue;
          await inTransaction(connection, async () => {
            await connection.exec(migration.sql);
            for (const guard of guards) await connection.exec(guard);
            await connection.query(`INSERT INTO ${SCHEMA}.schema_migrations (name) VALUES ($1)`, [migration.name]);
          });
          applied.push(migration.name);
        }
        await inTransaction(connection, async () => {
          for (const guard of guards) await connection.exec(guard);
        });
        return applied;
      } finally {
        await connection.query("SELECT pg_advisory_unlock($1)", [MIGRATION_LOCK_KEY]).catch(() => {});
      }
    } finally {
      // PGlite keeps its one connection, so what was set here is put back; hosted Postgres closes this one anyway.
      await connection.exec("RESET lock_timeout; RESET statement_timeout").catch(() => {});
    }
  });
}

async function inTransaction(connection: Connection, fn: () => Promise<void>): Promise<void> {
  await connection.exec("BEGIN");
  try {
    await fn();
    await connection.exec("COMMIT");
  } catch (error) {
    await connection.exec("ROLLBACK").catch(() => {});
    throw error;
  }
}
