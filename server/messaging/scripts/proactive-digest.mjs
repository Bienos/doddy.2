#!/usr/bin/env node
// The owner's aggregates of what Doddy told users unasked and what the gate held back (src/proactiveGate.ts), as
// Markdown on stdout. Run `npm run build` first, in a shell that has the server's DATABASE_URL (a Render shell of
// doddy-messaging has it):
//
//   npm run proactive:digest                    # the last 7 days
//   npm run proactive:digest -- --days 30
//
// It only reads, and prints counts only: unasked notifications per active account per day, texts, and how many items
// were held for the brief, never told, or could not be sent, per source and per rule. The table holds no message text
// and no item, so none can be printed; no account is printed either. Never prints the database address.
// Exit code: 0 printed, 64 for a bad option, 2 when DATABASE_URL is missing or the database can't be read.

import { pathToFileURL } from "node:url";

const USAGE = "usage: npm run proactive:digest -- [--days N]   (days 1 to 30, default 7)";

/** Parses the options. Pure. Returns { days } or { error }. */
export function parseArgs(argv) {
  const out = { days: 7 };
  const args = [...argv];
  while (args.length) {
    const a = args.shift();
    if (a === "--days") {
      const n = Number(args.shift());
      if (!Number.isInteger(n) || n < 1 || n > 30) return { error: "--days needs a whole number from 1 to 30" };
      out.days = n;
    } else return { error: `unknown option ${a}` };
  }
  return out;
}

/** Returns the exit code. `io` is for tests: env, stdout, stderr, now. */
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
  const { proactiveDigest, proactiveDigestMarkdown } = await import("../dist/src/proactiveGate.js");
  const db = createPool(env.DATABASE_URL);
  try {
    stdout(proactiveDigestMarkdown(await proactiveDigest(db, { days: opts.days, ...(io.now ? { now: io.now } : {}) })));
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
