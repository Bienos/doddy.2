import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { type Database, openDatabase, SCHEMA } from "../src/db.js";
import { loadMigrations, migrate } from "../src/migrate.js";
import { SCHEMA_GUARDS } from "../src/store.js";

/**
 * The backend's migration runner (decision 2026-12-05-backend-migrations). Every store the tests open goes through it
 * (`Store.open`); these check what the others take for granted: a second start is a no-op, a database made by the old
 * every-start schema step records 001 without a change, and a failed migration leaves nothing behind.
 */

const open: Database[] = [];
afterEach(async () => {
  for (const db of open.splice(0)) await db.close();
});
async function fresh(): Promise<Database> {
  const db = await openDatabase({});
  open.push(db);
  return db;
}

/** The schema as the catalog describes it: tables, columns, constraints, indexes and row level security, without the runner's own table. */
async function shape(db: Database): Promise<string> {
  const rows = async (sql: string) => JSON.stringify((await db.query(sql, [SCHEMA])).rows);
  return [
    await rows(
      `SELECT table_name, column_name, data_type, is_nullable, column_default, is_identity FROM information_schema.columns
       WHERE table_schema = $1 AND table_name <> 'schema_migrations' ORDER BY table_name, column_name`,
    ),
    await rows(
      `SELECT c.conrelid::regclass::text AS tbl, pg_get_constraintdef(c.oid) AS def FROM pg_constraint c JOIN pg_namespace n ON n.oid = c.connamespace
       WHERE n.nspname = $1 AND c.conrelid::regclass::text NOT LIKE '%schema_migrations' ORDER BY 1, 2`,
    ),
    await rows(`SELECT tablename, indexdef FROM pg_indexes WHERE schemaname = $1 AND tablename <> 'schema_migrations' ORDER BY 1, 2`),
    await rows(
      `SELECT c.relname, c.relrowsecurity, c.relforcerowsecurity FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname = $1 AND c.relkind IN ('r', 'p') AND c.relname <> 'schema_migrations' ORDER BY 1`,
    ),
  ].join("\n");
}

const recorded = async (db: Database) =>
  (await db.query<{ name: string }>("SELECT name FROM schema_migrations ORDER BY name")).rows.map((r) => r.name);

test("a fresh database gets every migration once; a second start applies nothing and changes nothing", async () => {
  const db = await fresh();
  const all = (await loadMigrations()).map((m) => m.name);
  assert.ok(all.length >= 1);
  assert.deepEqual(await migrate(db, { guards: SCHEMA_GUARDS }), all);
  assert.deepEqual(await recorded(db), all);
  const before = await shape(db);
  assert.match(before, /"users"/);

  assert.deepEqual(await migrate(db, { guards: SCHEMA_GUARDS }), [], "nothing pending");
  assert.deepEqual(await recorded(db), all);
  assert.equal(await shape(db), before);
  // The runner's own table is guarded like every other.
  const rls = (await db.query<{ on: boolean }>("SELECT relrowsecurity AS on FROM pg_class WHERE oid = 'schema_migrations'::regclass")).rows[0]!.on;
  assert.equal(rls, true);
});

test("an existing production database (made by the old every-start schema step) records 001 and changes nothing", async () => {
  const db = await fresh();
  const [first] = await loadMigrations();
  assert.equal(first!.name, "001_initial_schema.sql");
  // What Store.open did on main before the runner: SCHEMA_SQL (the statements of 001) split on ";" and the guards, in one
  // serializable transaction, at every start, with no record of it.
  await db.transaction(async (tx) => {
    for (const statement of first!.sql.split(";").map((s) => s.trim()).filter(Boolean)) await tx.query(statement);
    for (const guard of SCHEMA_GUARDS) await tx.query(guard);
  });
  await db.query("INSERT INTO users (user_id, composio_user_id, created_at) VALUES ('u-1', 'c-1', 1)");
  await db.query("INSERT INTO device_joins (device_user_id, user_id, provider, created_at, renewed_at) VALUES ('d-1', 'u-1', 'google', 1, 2)");
  const before = await shape(db);
  const data = JSON.stringify([(await db.query("SELECT * FROM users")).rows, (await db.query("SELECT * FROM device_joins")).rows]);

  assert.deepEqual(await migrate(db, { guards: SCHEMA_GUARDS }), ["001_initial_schema.sql"]);
  assert.equal(await shape(db), before, "the schema is as the old start left it");
  assert.equal(JSON.stringify([(await db.query("SELECT * FROM users")).rows, (await db.query("SELECT * FROM device_joins")).rows]), data, "and the rows too");
  assert.equal((await db.query("SELECT 1 FROM devices")).rows.length, 0, "a join already renewed gets no new iPhone row");
  assert.deepEqual(await recorded(db), ["001_initial_schema.sql"]);

  assert.deepEqual(await migrate(db, { guards: SCHEMA_GUARDS }), [], "a start afterwards applies nothing");
});

test("a migration that fails is rolled back whole and not recorded; the next start tries it again", async () => {
  const db = await fresh();
  const migrations = await loadMigrations();
  const broken = { name: "999_broken.sql", sql: "CREATE TABLE half_done (a INTEGER);\nSELECT 1 / 0;" };
  await assert.rejects(migrate(db, { migrations: [...migrations, broken], guards: SCHEMA_GUARDS }), /division by zero/);
  assert.deepEqual(await recorded(db), migrations.map((m) => m.name), "the good ones before it stay applied");
  assert.equal((await db.query("SELECT to_regclass('half_done') AS t")).rows[0]!.t, null, "nothing of the failed one is left");

  // The lock and the settings were let go: a fixed migration applies at the next start.
  const fixed = { name: "999_broken.sql", sql: "CREATE TABLE half_done (a INTEGER);" };
  assert.deepEqual(await migrate(db, { migrations: [...migrations, fixed], guards: SCHEMA_GUARDS }), ["999_broken.sql"]);
  const rls = (await db.query<{ on: boolean }>("SELECT relrowsecurity AS on FROM pg_class WHERE oid = 'half_done'::regclass")).rows[0]!.on;
  assert.equal(rls, true, "a table a migration adds has row level security when its transaction commits");
  const timeout = (await db.query<{ lock_timeout: string }>("SHOW lock_timeout")).rows[0]!.lock_timeout;
  assert.equal(timeout, "0", "the migration's lock timeout is not left on the connection");
});
