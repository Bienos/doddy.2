import { readdir, readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import pg from "pg";

export type Db = pg.Pool;

/** How long a new connection may take before it fails. Without it an unreachable DATABASE_URL hangs
 * startup silently until the OS gives up (about 2 minutes on Render). */
export const CONNECT_TIMEOUT_MS = 10_000;

/** The longest one statement may run before the database cancels it. Nothing the server or worker asks should take
 * close to this; without it a runaway query holds a connection (there are 10) and its locks indefinitely. */
export const STATEMENT_TIMEOUT_MS = 15_000;

/** How long a connection may sit inside a transaction without sending anything before the database ends that session,
 * so a transaction left open by a stuck await doesn't hold its row locks for ever. */
export const IDLE_IN_TRANSACTION_TIMEOUT_MS = 30_000;

/** Statement and idle-in-transaction limits, in milliseconds; 0 turns a limit off (scripts that rewrite whole tables). */
export interface PoolTimeouts { statementMs: number; idleInTransactionMs: number }

export function createPool(
  databaseUrl: string, connectTimeoutMs = CONNECT_TIMEOUT_MS,
  timeouts: PoolTimeouts = { statementMs: STATEMENT_TIMEOUT_MS, idleInTransactionMs: IDLE_IN_TRANSACTION_TIMEOUT_MS },
): Db {
  return new pg.Pool({
    connectionString: databaseUrl, max: 10, connectionTimeoutMillis: connectTimeoutMs,
    statement_timeout: timeouts.statementMs, idle_in_transaction_session_timeout: timeouts.idleInTransactionMs,
  });
}

/** First contact with the database at startup: applies migrations, or logs one line naming the
 * cause (never the URL, which holds the password) and exits, so a bad DATABASE_URL is obvious. */
export async function migrateOrExit(db: Db, log: (msg: string, extra?: object) => void): Promise<void> {
  try {
    await migrate(db);
  } catch (err) {
    log("database unreachable at startup: check DATABASE_URL (use the database's Internal URL)", dbErrorFields(err));
    await db.end().catch(() => {});
    process.exit(1);
  }
}

/** Safe fields for logging a connection error: code and message, never the connection string. */
export function dbErrorFields(err: unknown): { code: string; error: string } {
  const e = err as { code?: unknown; message?: unknown };
  return {
    code: typeof e?.code === "string" ? e.code : "unknown",
    error: (typeof e?.message === "string" ? e.message : String(err)).replace(/postgres(ql)?:\/\/\S+/gi, "<url>"),
  };
}

export async function inTransaction<T>(db: Db, fn: (c: pg.PoolClient) => Promise<T>): Promise<T> {
  const client = await db.connect();
  try {
    await client.query("BEGIN");
    const result = await fn(client);
    await client.query("COMMIT");
    return result;
  } catch (err) {
    await client.query("ROLLBACK").catch(() => {});
    throw err;
  } finally {
    client.release();
  }
}

// dist/src/db.js → ../../migrations
const migrationsDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../migrations");

/** Applies pending `migrations/NNN_*.sql` files in order, each in its own transaction. */
export async function migrate(db: Db): Promise<string[]> {
  await db.query(
    "CREATE TABLE IF NOT EXISTS schema_migrations (name text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())");
  const files = (await readdir(migrationsDir)).filter((f) => /^\d+_.+\.sql$/.test(f)).sort();
  const applied: string[] = [];
  for (const name of files) {
    const sql = await readFile(path.join(migrationsDir, name), "utf8");
    const ran = await inTransaction(db, async (c) => {
      // A migration (an index on a big table) or the wait for another process's may take longer than the pool's
      // limits allow, so they are off for this transaction only.
      await c.query("SET LOCAL statement_timeout = 0");
      await c.query("SET LOCAL idle_in_transaction_session_timeout = 0");
      // Serialises concurrent deploys (web + worker starting together).
      await c.query("SELECT pg_advisory_xact_lock(4242001)");
      const done = await c.query("SELECT 1 FROM schema_migrations WHERE name = $1", [name]);
      if (done.rowCount) return false;
      await c.query(sql);
      await c.query("INSERT INTO schema_migrations (name) VALUES ($1)", [name]);
      return true;
    });
    if (ran) applied.push(name);
  }
  return applied;
}
