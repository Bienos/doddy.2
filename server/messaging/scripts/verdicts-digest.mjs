#!/usr/bin/env node
// The owner's weekly digest of the main voice agent's scoring verdicts (src/voiceVerdicts.ts), as Markdown on stdout.
// Run `npm run build` first, in a shell that has the server's DATABASE_URL (a Render shell of doddy-messaging has it):
//
//   npm run verdicts:digest                     # the last 7 days, up to 5 conversation ids per failing criterion
//   npm run verdicts:digest -- --days 14 --ids 10
//
// It only reads: counts per criterion, failure rates, the tools most often in failed conversations, conversation ids
// to open in the ElevenLabs console, and a draft test case per failing criterion whose user words the owner writes.
// The table holds no rationale, transcript or account, so none can be printed. Never prints the database address.
// Exit code: 0 printed, 64 for a bad option, 2 when DATABASE_URL is missing or the database can't be read.

import { pathToFileURL } from "node:url";

const USAGE = "usage: npm run verdicts:digest -- [--days N] [--ids N]   (days 1 to 30, default 7; ids 0 to 50, default 5)";

/** Parses the options. Pure. Returns { days, ids } or { error }. */
export function parseArgs(argv) {
  const out = { days: 7, ids: 5 };
  const args = [...argv];
  while (args.length) {
    const a = args.shift();
    if (a === "--days" || a === "--ids") {
      const n = Number(args.shift());
      const [min, max] = a === "--days" ? [1, 30] : [0, 50];
      if (!Number.isInteger(n) || n < min || n > max) return { error: `${a} needs a whole number from ${min} to ${max}` };
      out[a.slice(2)] = n;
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
  const { digestMarkdown, voiceVerdictDigest } = await import("../dist/src/voiceVerdicts.js");
  const db = createPool(env.DATABASE_URL);
  try {
    stdout(digestMarkdown(await voiceVerdictDigest(db, { days: opts.days, ids: opts.ids, ...(io.now ? { now: io.now } : {}) })));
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
