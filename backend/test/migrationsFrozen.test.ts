// Merged backend migrations are frozen (decision 2026-12-05-backend-migrations), as the messaging server's are
// (server/messaging/test/migrationsFrozen.test.ts). migrate() in src/migrate.ts records each file by its name and applies
// the files in name order, once. So renaming an applied file runs it a second time, editing one changes fresh databases
// (tests, a new deploy) but never the production database that already applied it, and a new file that sorts before an
// applied one runs in one order on a fresh database and in another on an existing one.
//
// FROZEN is every migration on `main`, in order, with the SHA-256 of its content. A pull request that adds a migration
// appends its name and hash here in the same commit; its number must sort after the last entry. Never rename, reorder,
// edit or remove an entry: change the schema in a new file.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readdirSync } from "node:fs";
import { test } from "node:test";
import { loadMigrations, MIGRATION_FILE, MIGRATIONS_DIR } from "../src/migrate.js";

const FROZEN: readonly { name: string; sha256: string }[] = [
  { name: "001_initial_schema.sql", sha256: "7124e7cc003af07bb09414165649cf0355e5041b80deff29133a814179c82811" },
];

const sha256 = (text: string) => createHash("sha256").update(text, "utf8").digest("hex");

test("merged migrations keep their names, their order and their content", async () => {
  const migrations = await loadMigrations();
  assert.deepEqual(
    migrations.slice(0, FROZEN.length).map((m) => m.name),
    FROZEN.map((m) => m.name),
    `a merged migration was renamed or removed, or a new file sorts before one: number a new file after ${FROZEN.at(-1)!.name}`,
  );
  for (const [i, frozen] of FROZEN.entries()) {
    assert.equal(sha256(migrations[i]!.sql), frozen.sha256, `${frozen.name} was edited after it was merged: put the change in a new migration`);
  }
});

test("every migration file is listed, so a rename or an edit after merge is caught", async () => {
  assert.deepEqual(
    (await loadMigrations()).map((m) => ({ name: m.name, sha256: sha256(m.sql) })),
    FROZEN,
    "append a new migration's name and SHA-256 to FROZEN in the same commit",
  );
});

test("every .sql file in backend/migrations is named NNN_words.sql with its own number, so none is skipped", () => {
  const files = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith(".sql"));
  assert.deepEqual(files.filter((f) => !MIGRATION_FILE.test(f)), [], "a migration the runner would not see");
  const numbers = files.map((f) => f.slice(0, 3));
  assert.equal(new Set(numbers).size, numbers.length, "two migration files share a number");
});
