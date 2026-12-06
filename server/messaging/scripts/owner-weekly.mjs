#!/usr/bin/env node
// The owner's weekly report (src/ownerWeekly.ts): the numbers that say whether Doddy is getting better, this window
// against the one before, each with its target and a status (ok, watch, bad, not measured). Run `npm run build` first,
// in a shell that has the server's DATABASE_URL (a Render shell of doddy-messaging has it):
//
//   npm run owner:weekly                              # the last 7 days against the 7 before, Markdown
//   npm run owner:weekly -- --days 14 --format html > week.html
//
// It only reads, and prints aggregates only (DOD-11): no account id, no conversation id, no message or words; a count
// of 1 to 4 reads "<5". Memory recall comes from the benchmark committed in this repository (invented notes, not real
// users). Never prints the database address.
// Exit code: 0 printed, 64 for a bad option, 2 when DATABASE_URL is missing or the database can't be read.

import { fileURLToPath, pathToFileURL } from "node:url";

const MAX_DAYS = 14;
const USAGE = `usage: npm run owner:weekly -- [--days N] [--format md|html]   (days 1 to ${MAX_DAYS}, default 7; format default md)`;
/** The repository root, for the committed recall benchmark: server/messaging/scripts/ → ../../.. */
const REPO_ROOT = fileURLToPath(new URL("../../../", import.meta.url));

/** Parses the options. Pure. Returns { days, format } or { error }. */
export function parseArgs(argv) {
  const out = { days: 7, format: "md" };
  const args = [...argv];
  while (args.length) {
    const a = args.shift();
    if (a === "--days") {
      const n = Number(args.shift());
      if (!Number.isInteger(n) || n < 1 || n > MAX_DAYS) return { error: `--days needs a whole number from 1 to ${MAX_DAYS} (two windows must fit in the 30 days kept)` };
      out.days = n;
    } else if (a === "--format") {
      const f = args.shift();
      if (f !== "md" && f !== "html") return { error: "--format is md or html" };
      out.format = f;
    } else return { error: `unknown option ${a}` };
  }
  return out;
}

/** Returns the exit code. `io` is for tests: env, stdout, stderr, now, repoRoot. */
export async function run(argv, io = {}) {
  const env = io.env ?? process.env;
  const stdout = io.stdout ?? ((s) => process.stdout.write(s));
  const stderr = io.stderr ?? ((s) => process.stderr.write(`${s}\n`));
  const opts = parseArgs(argv);
  if (opts.error) {
    stderr(`${opts.error}\n${USAGE}`);
    return 64;
  }
  if (!env.DATABASE_URL) {
    stderr("DATABASE_URL is not set: run this where the server's settings are (a Render shell of the messaging service).");
    return 2;
  }
  const { createPool } = await import("../dist/src/db.js");
  const { ownerWeekly, ownerWeeklyHtml, ownerWeeklyMarkdown } = await import("../dist/src/ownerWeekly.js");
  const db = createPool(env.DATABASE_URL);
  try {
    const report = await ownerWeekly(db, { days: opts.days, repoRoot: io.repoRoot ?? REPO_ROOT, ...(io.now ? { now: io.now } : {}) });
    stdout(opts.format === "html" ? ownerWeeklyHtml(report) : ownerWeeklyMarkdown(report));
    return 0;
  } catch (err) {
    // A database error's message can hold the address; only its code is shown.
    stderr(`stopped: ${typeof err?.code === "string" ? `database error ${err.code}` : "error"}`);
    return 2;
  } finally {
    await db.end().catch(() => {});
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) process.exit(await run(process.argv.slice(2)));
