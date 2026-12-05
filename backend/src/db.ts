import { PGlite } from "@electric-sql/pglite";
import pg from "pg";

/**
 * The backend's database: Postgres. Production uses a hosted Postgres (DATABASE_URL); tests, mock
 * mode and local development use PGlite, the same Postgres engine in-process, so there is one SQL
 * dialect everywhere. Every table lives in its own schema (`doddy_backend`) so a shared database
 * (e.g. a Supabase project that also holds other tables) stays separated.
 */

export const SCHEMA = "doddy_backend";

export interface QueryResult<T> {
  rows: T[];
  /** Rows changed by INSERT/UPDATE/DELETE. */
  rowCount: number;
}

export interface Queryable {
  query<T = Record<string, unknown>>(sql: string, params?: readonly unknown[]): Promise<QueryResult<T>>;
}

/** One connection, held by `Database.withConnection` (the migration runner, `migrate.ts`). */
export interface Connection extends Queryable {
  /** Runs a script of any number of statements, without parameters (the simple query protocol). */
  exec(sql: string): Promise<void>;
}

export interface Database extends Queryable {
  readonly kind: "postgres" | "pglite";
  /** PGlite only: a copy of the whole database as it is now, to start another one from (`DatabaseOptions.template`). */
  dump?(): Promise<Blob>;
  /**
   * Runs `fn` in one transaction and commits, or rolls back on any error. SERIALIZABLE unless the
   * caller asks for READ COMMITTED, which is only for work that is safe on its own, such as a
   * conditional upsert. A serialization conflict with a concurrent transaction is retried a few
   * times after a short random wait, so callers see the same all-or-nothing behaviour SQLite's
   * single writer gave.
   */
  transaction<T>(fn: (tx: Queryable) => Promise<T>, options?: TransactionOptions): Promise<T>;
  /**
   * Runs `fn` on one connection held for the whole call, with the schema on the search path and no statement timeout
   * of its own: `fn` sets what it needs and owns its transactions. Hosted Postgres closes that connection afterwards
   * instead of returning it to the pool, so no setting, open transaction or session lock it took can outlive the call.
   * PGlite has one connection only. For the migration runner; everything else uses `query` and `transaction`.
   */
  withConnection<T>(fn: (connection: Connection) => Promise<T>): Promise<T>;
  close(): Promise<void>;
}

export type Isolation = "serializable" | "read committed";

export interface TransactionOptions {
  /** Default "serializable". */
  isolation?: Isolation | undefined;
}

export interface DatabaseOptions {
  /** postgres://… Hosted Postgres. Absent: PGlite. */
  url?: string | undefined;
  /** PEM of the CA that signed the server certificate, when it isn't a public one. */
  caCert?: string | undefined;
  /** PGlite only: a data directory to keep data across restarts. Absent or ":memory:": in memory. */
  dataDir?: string | undefined;
  /** PGlite only, in memory: start from a copy made by `Database.dump()` instead of an empty database. */
  template?: Blob | undefined;
  /** Where retried and failed serialization conflicts are reported. Default: one JSON line on stdout, like the access log. */
  log?: ((line: Record<string, unknown>) => void) | undefined;
}

const SERIALIZATION_FAILURE = new Set(["40001", "40P01"]);
/**
 * Per-connection settings, sent as a plain SET rather than startup parameters, which connection
 * poolers (Supabase's Supavisor, PgBouncer) may refuse.
 */
const SESSION_SETUP = `SET search_path TO ${SCHEMA}; SET statement_timeout = 10000`;
const MAX_TX_TRIES = 5;
const ISOLATION_SQL: Record<Isolation, string> = { serializable: "SERIALIZABLE", "read committed": "READ COMMITTED" };

/**
 * The wait before retry number `attempt` (1 for the first retry): exponential from 5 ms, capped at
 * 50 ms, with full jitter so transactions that collided don't collide again in step.
 */
export function retryDelayMs(attempt: number, random: () => number = Math.random): number {
  return Math.floor(random() * Math.min(50, 5 * 2 ** (attempt - 1)));
}

const defaultLog = (line: Record<string, unknown>) => {
  process.stdout.write(`${JSON.stringify(line)}\n`);
};

// int8 columns hold millisecond timestamps and counters, far below 2^53: read them as numbers.
const INT8_OID = 20;
pg.types.setTypeParser(INT8_OID, (value: string) => Number(value));

export async function openDatabase(options: DatabaseOptions): Promise<Database> {
  return options.url ? openPostgres(options.url, options.caCert, options.log ?? defaultLog) : openPglite(options.dataDir, options.template);
}

// ------------------------------------------------------------------ hosted Postgres

/** TLS parameters in the URL would replace the `ssl` option below (pg merges the URL last). */
const URL_TLS_PARAMS = ["ssl", "sslmode", "sslcert", "sslkey", "sslrootcert", "uselibpqcompat"];

export function withoutTlsParams(url: string): string {
  const parsed = new URL(url);
  for (const name of URL_TLS_PARAMS) parsed.searchParams.delete(name);
  return parsed.toString();
}

async function openPostgres(url: string, caCert: string | undefined, log: (line: Record<string, unknown>) => void): Promise<Database> {
  const local = /^postgres(ql)?:\/\/[^@]*@(localhost|127\.0\.0\.1)(:\d+)?\//.test(url);
  const pool = new pg.Pool({
    connectionString: withoutTlsParams(url),
    // Certificates are always verified outside loopback; a private CA can be supplied.
    ssl: local ? undefined : caCert ? { ca: caCert, rejectUnauthorized: true } : { rejectUnauthorized: true },
    max: 5,
    idleTimeoutMillis: 30_000,
    connectionTimeoutMillis: 10_000,
  });
  // A dropped idle connection must not crash the process; the pool replaces it.
  pool.on("error", () => {});

  const run = async <T>(client: Pick<pg.PoolClient, "query">, sql: string, params?: readonly unknown[]): Promise<QueryResult<T>> => {
    const result = await client.query(sql, params as unknown[] | undefined);
    return { rows: result.rows as T[], rowCount: result.rowCount ?? 0 };
  };

  const db: Database = {
    kind: "postgres",
    async query<T>(sql: string, params?: readonly unknown[]) {
      const client = await pool.connect();
      try {
        await client.query(SESSION_SETUP);
        return await run<T>(client, sql, params);
      } finally {
        client.release();
      }
    },
    async transaction<T>(fn: (tx: Queryable) => Promise<T>, options?: TransactionOptions): Promise<T> {
      const isolation = options?.isolation ?? "serializable";
      for (let attempt = 1; ; attempt++) {
        const client = await pool.connect();
        try {
          await client.query(SESSION_SETUP);
          await client.query(`BEGIN ISOLATION LEVEL ${ISOLATION_SQL[isolation]}`);
          const tx: Queryable = { query: <R>(sql: string, params?: readonly unknown[]) => run<R>(client, sql, params) };
          const result = await fn(tx);
          await client.query("COMMIT");
          return result;
        } catch (error) {
          await client.query("ROLLBACK").catch(() => {});
          const code = (error as { code?: unknown }).code;
          if (typeof code !== "string" || !SERIALIZATION_FAILURE.has(code)) throw error;
          // Contention is reported so the owner can see it. The line names no user, query or value.
          const retry = attempt < MAX_TX_TRIES;
          log({ level: retry ? "warn" : "error", event: retry ? "db_conflict_retry" : "db_conflict_gave_up", code, attempt, isolation });
          if (!retry) throw error;
        } finally {
          client.release();
        }
        // Released first, so the wait doesn't hold one of the pool's few connections.
        await new Promise((resolve) => setTimeout(resolve, retryDelayMs(attempt)));
      }
    },
    async withConnection<T>(fn: (connection: Connection) => Promise<T>): Promise<T> {
      const client = await pool.connect();
      try {
        await client.query(`SET search_path TO ${SCHEMA}`);
        return await fn({
          query: <R>(sql: string, params?: readonly unknown[]) => run<R>(client, sql, params),
          exec: async (sql: string) => void (await client.query(sql)),
        });
      } finally {
        // `true` closes the connection instead of handing it back to the pool.
        client.release(true);
      }
    },
    async close() {
      await pool.end();
    },
  };
  return db;
}

// ------------------------------------------------------------------ PGlite (tests, mock, local)

async function openPglite(dataDir: string | undefined, template?: Blob): Promise<Database> {
  const memory = !dataDir || dataDir === ":memory:";
  const lite = await PGlite.create(memory ? undefined : dataDir, {
    ...(memory && template ? { loadDataDir: template } : {}),
    parsers: { [INT8_OID]: (value: string) => Number(value) },
  });
  await lite.exec(`CREATE SCHEMA IF NOT EXISTS ${SCHEMA}; SET search_path TO ${SCHEMA};`);

  const run = async <T>(target: Pick<PGlite, "query">, sql: string, params?: readonly unknown[]): Promise<QueryResult<T>> => {
    const result = await target.query<T>(sql, params as unknown[] | undefined);
    return { rows: result.rows, rowCount: result.affectedRows ?? 0 };
  };

  return {
    kind: "pglite",
    query: <T>(sql: string, params?: readonly unknown[]) => run<T>(lite, sql, params),
    async transaction<T>(fn: (tx: Queryable) => Promise<T>, options?: TransactionOptions): Promise<T> {
      // PGlite has one connection and runs one transaction at a time, so there is nothing to retry.
      return lite.transaction(async (inner) => {
        await inner.query(`SET TRANSACTION ISOLATION LEVEL ${ISOLATION_SQL[options?.isolation ?? "serializable"]}`);
        return fn({ query: <R>(sql: string, params?: readonly unknown[]) => run<R>(inner, sql, params) });
      });
    },
    withConnection<T>(fn: (connection: Connection) => Promise<T>): Promise<T> {
      return fn({
        query: <R>(sql: string, params?: readonly unknown[]) => run<R>(lite, sql, params),
        exec: async (sql: string) => void (await lite.exec(sql)),
      });
    },
    async dump() {
      return (await lite.dumpDataDir("none")) as Blob;
    },
    async close() {
      await lite.close();
    },
  };
}
