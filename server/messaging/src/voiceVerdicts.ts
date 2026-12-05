// Verdicts of the main voice agent's conversation scoring (DOD-11 observable privacy, DOD-02 honesty).
//
// ElevenLabs judges every conversation of the live main agent against the criteria in voice-agent/evaluation.json
// (and its own frustration check) and sends the verdicts with the workspace post-call webhook, the one the task-call
// and phone agents share. This is that webhook's third consumer: it keeps one row per conversation and criterion, so
// the owner can see each week which criteria fail and turn those conversations into new agent tests.
//
// What is stored is deliberately small: the agent and conversation ids, the day, each criterion's id and result,
// ElevenLabs' call_successful, a duration bucket, the termination reason and the names of the tools called. NEVER the
// judge's rationale (it quotes and paraphrases what the user said), the transcript, any other user content, the
// account or a phone number. The owner reads the words, when needed, in the ElevenLabs console by conversation id.
// Rows are deleted 30 days after their day by the worker's hourly tidy.
import type { Db } from "./db.js";

export const VERDICT_KEEP_DAYS = 30;
export const DIGEST_DAYS_DEFAULT = 7;
export const DIGEST_IDS_DEFAULT = 5;

export type VerdictResult = "success" | "failure" | "unknown";
export type DurationBucket = "unknown" | "under_30s" | "30s_to_2m" | "2m_to_5m" | "5m_to_15m" | "over_15m";

export interface VoiceVerdictDeps {
  /** The main voice agent (ELEVENLABS_MAIN_AGENT_ID); payloads of any other agent are not read. Absent: nothing is stored. */
  mainAgentId?: string;
  /** HMAC secret of the workspace post-call webhook (ELEVENLABS_WEBHOOK_SECRET). */
  webhookSecret?: string;
  now?: () => Date;
}

export interface ReadVerdicts {
  agentId: string;
  conversationId: string;
  day: string; // YYYY-MM-DD, UTC
  callSuccessful: VerdictResult | null;
  durationBucket: DurationBucket;
  terminationReason: string | null;
  toolNames: string[];
  criteria: { id: string; result: VerdictResult }[];
}

export type VerdictOutcome = "stored" | "ignored" | "unreadable" | "noCriteria";

const RESULTS: readonly string[] = ["success", "failure", "unknown"];
const CONVERSATION_ID = /^[A-Za-z0-9_-]{1,128}$/;
const CRITERION_ID = /^[A-Za-z0-9_-]{1,64}$/;
const TOOL_NAME = /^[A-Za-z0-9_-]{1,64}$/;
const MAX_CRITERIA = 64;
const MAX_TOOLS = 64;

const asResult = (v: unknown): VerdictResult | null =>
  typeof v === "string" && RESULTS.includes(v.toLowerCase()) ? (v.toLowerCase() as VerdictResult) : null;

export function durationBucket(secs: unknown): DurationBucket {
  if (typeof secs !== "number" || !Number.isFinite(secs) || secs < 0) return "unknown";
  if (secs < 30) return "under_30s";
  if (secs < 120) return "30s_to_2m";
  if (secs < 300) return "2m_to_5m";
  if (secs < 900) return "5m_to_15m";
  return "over_15m";
}

/** The termination reason, one line, at most 120 characters; ElevenLabs writes it (e.g. "end_call tool was called."). */
function terminationReason(v: unknown): string | null {
  if (typeof v !== "string") return null;
  const s = v.replace(/\s+/g, " ").trim().slice(0, 120);
  return s || null;
}

/**
 * The verdicts of a post_call_transcription payload, or null when it isn't one or can't be read. Pure. Reads only the
 * fields listed above: the rationale and every transcript message are skipped here, so they never reach the database.
 * `evaluation_criteria_results` is a map by criterion id; a list of the same objects is accepted too.
 */
export function readVerdicts(json: unknown, now: Date): ReadVerdicts | null {
  const env = json as { type?: unknown; data?: unknown } | null;
  if (!env || typeof env !== "object" || env.type !== "post_call_transcription") return null;
  const d = env.data as Record<string, unknown> | null | undefined;
  if (!d || typeof d !== "object") return null;
  if (typeof d.agent_id !== "string" || !CONVERSATION_ID.test(d.agent_id)) return null;
  if (typeof d.conversation_id !== "string" || !CONVERSATION_ID.test(d.conversation_id)) return null;
  const analysis = d.analysis as { evaluation_criteria_results?: unknown; call_successful?: unknown } | null | undefined;
  if (!analysis || typeof analysis !== "object") return null;
  const raw = analysis.evaluation_criteria_results;
  if (raw !== undefined && raw !== null && typeof raw !== "object") return null;
  const entries: [string | undefined, unknown][] = Array.isArray(raw)
    ? raw.map((x) => [undefined, x])
    : raw && typeof raw === "object" ? Object.entries(raw as Record<string, unknown>) : [];
  const criteria = new Map<string, VerdictResult>();
  for (const [key, value] of entries.slice(0, MAX_CRITERIA)) {
    if (!value || typeof value !== "object") continue;
    const v = value as { criteria_id?: unknown; result?: unknown };
    const id = typeof v.criteria_id === "string" ? v.criteria_id : key;
    const result = asResult(v.result);
    if (!id || !CRITERION_ID.test(id) || !result) continue;
    criteria.set(id, result);
  }

  const metadata = (d.metadata && typeof d.metadata === "object" ? d.metadata : {}) as
    { start_time_unix_secs?: unknown; call_duration_secs?: unknown; termination_reason?: unknown };
  const start = typeof metadata.start_time_unix_secs === "number" && Number.isFinite(metadata.start_time_unix_secs)
    ? new Date(metadata.start_time_unix_secs * 1000) : now;
  const day = (Number.isNaN(start.getTime()) ? now : start).toISOString().slice(0, 10);

  // Tool names only: never a tool's arguments or its result, which can carry the user's words.
  const tools = new Set<string>();
  if (Array.isArray(d.transcript)) {
    for (const turn of d.transcript as { tool_calls?: unknown }[]) {
      if (!Array.isArray(turn?.tool_calls)) continue;
      for (const call of turn.tool_calls as { tool_name?: unknown }[]) {
        const name = call?.tool_name;
        if (typeof name === "string" && TOOL_NAME.test(name) && tools.size < MAX_TOOLS) tools.add(name);
      }
    }
  }
  return {
    agentId: d.agent_id, conversationId: d.conversation_id, day,
    callSuccessful: asResult(analysis.call_successful),
    durationBucket: durationBucket(metadata.call_duration_secs),
    terminationReason: terminationReason(metadata.termination_reason),
    toolNames: [...tools].sort(),
    criteria: [...criteria].map(([id, result]) => ({ id, result })),
  };
}

/**
 * Stores the verdicts of one main-agent conversation. Another agent's payload is "ignored" before anything else is
 * read. A conversation delivered again replaces its rows (one per conversation and criterion), never counts twice.
 */
export async function onVerdictsPostCall(db: Pick<Db, "query">, deps: VoiceVerdictDeps, json: unknown): Promise<VerdictOutcome> {
  const agentId = (json as { data?: { agent_id?: unknown } } | null)?.data?.agent_id;
  if (!deps.mainAgentId || agentId !== deps.mainAgentId) return "ignored";
  const now = (deps.now ?? (() => new Date()))();
  const v = readVerdicts(json, now);
  if (!v) return "unreadable";
  if (!v.criteria.length) return "noCriteria";
  // One statement: all of a conversation's criteria land together or not at all.
  await db.query(
    `INSERT INTO voice_verdicts (conversation_id, criterion_id, agent_id, day, result, call_successful, duration_bucket,
       termination_reason, tool_names, received_at)
     SELECT $1, c.id, $2, $3::date, c.result, $4, $5, $6, $7::text[], $8
       FROM unnest($9::text[], $10::text[]) AS c(id, result)
     ON CONFLICT (conversation_id, criterion_id) DO UPDATE SET
       agent_id = EXCLUDED.agent_id, day = EXCLUDED.day, result = EXCLUDED.result, call_successful = EXCLUDED.call_successful,
       duration_bucket = EXCLUDED.duration_bucket, termination_reason = EXCLUDED.termination_reason,
       tool_names = EXCLUDED.tool_names, received_at = EXCLUDED.received_at`,
    [v.conversationId, v.agentId, v.day, v.callSuccessful, v.durationBucket, v.terminationReason, v.toolNames, now,
      v.criteria.map((c) => c.id), v.criteria.map((c) => c.result)]);
  return "stored";
}

/** Deletes verdicts whose day is more than VERDICT_KEEP_DAYS ago. Run by the worker's hourly tidy. */
export async function pruneVoiceVerdicts(db: Pick<Db, "query">, now = new Date()): Promise<number> {
  const cutoff = new Date(now.getTime() - VERDICT_KEEP_DAYS * 86_400_000).toISOString().slice(0, 10);
  const { rowCount } = await db.query("DELETE FROM voice_verdicts WHERE day < $1::date", [cutoff]);
  return rowCount ?? 0;
}

// ---------- the owner's digest ----------

export interface CriterionDigest {
  id: string;
  success: number;
  failure: number;
  unknown: number;
  /** failure / (success + failure); null when no conversation had a yes/no verdict. */
  failureRate: number | null;
  /** Newest first, at most `ids` of them: open each in the ElevenLabs console to read it. */
  failedConversations: string[];
}

export interface VerdictDigest {
  from: string; // first day included, YYYY-MM-DD
  to: string; // last day included
  conversations: number;
  /** Conversations with at least one failed criterion. */
  failedConversations: number;
  criteria: CriterionDigest[];
  /** Tool names most often present in conversations with a failed criterion: [name, conversations]. */
  toolsInFailures: [string, number][];
}

/** The aggregate of the last `days` days (today included). Counts only; no row's content beyond ids is read. */
export async function voiceVerdictDigest(
  db: Pick<Db, "query">, opts: { now?: Date; days?: number; ids?: number; topTools?: number } = {},
): Promise<VerdictDigest> {
  const now = opts.now ?? new Date();
  const days = opts.days ?? DIGEST_DAYS_DEFAULT;
  const ids = opts.ids ?? DIGEST_IDS_DEFAULT;
  const to = now.toISOString().slice(0, 10);
  const from = new Date(now.getTime() - (days - 1) * 86_400_000).toISOString().slice(0, 10);
  const { rows: counts } = await db.query<{ criterion_id: string; success: number; failure: number; unknown: number }>(
    `SELECT criterion_id,
            count(*) FILTER (WHERE result = 'success')::int AS success,
            count(*) FILTER (WHERE result = 'failure')::int AS failure,
            count(*) FILTER (WHERE result = 'unknown')::int AS unknown
       FROM voice_verdicts WHERE day BETWEEN $1::date AND $2::date
      GROUP BY criterion_id ORDER BY criterion_id`, [from, to]);
  const { rows: failed } = await db.query<{ criterion_id: string; conversation_id: string }>(
    `SELECT criterion_id, conversation_id FROM (
       SELECT criterion_id, conversation_id,
              row_number() OVER (PARTITION BY criterion_id ORDER BY day DESC, received_at DESC, conversation_id) AS n
         FROM voice_verdicts WHERE day BETWEEN $1::date AND $2::date AND result = 'failure') f
      WHERE n <= $3 ORDER BY criterion_id, n`, [from, to, ids]);
  const { rows: totals } = await db.query<{ conversations: number; failed: number }>(
    `SELECT count(DISTINCT conversation_id)::int AS conversations,
            count(DISTINCT conversation_id) FILTER (WHERE result = 'failure')::int AS failed
       FROM voice_verdicts WHERE day BETWEEN $1::date AND $2::date`, [from, to]);
  const { rows: tools } = await db.query<{ tool: string; conversations: number }>(
    `SELECT t.tool, count(*)::int AS conversations FROM (
       SELECT DISTINCT conversation_id, unnest(tool_names) AS tool FROM voice_verdicts
        WHERE day BETWEEN $1::date AND $2::date
          AND conversation_id IN (SELECT conversation_id FROM voice_verdicts
                                   WHERE day BETWEEN $1::date AND $2::date AND result = 'failure')) t
      GROUP BY t.tool ORDER BY conversations DESC, t.tool LIMIT $3`, [from, to, opts.topTools ?? 10]);
  const byCriterion = new Map<string, string[]>();
  for (const r of failed) byCriterion.set(r.criterion_id, [...(byCriterion.get(r.criterion_id) ?? []), r.conversation_id]);
  return {
    from, to,
    conversations: totals[0]?.conversations ?? 0,
    failedConversations: totals[0]?.failed ?? 0,
    criteria: counts.map((c) => ({
      id: c.criterion_id, success: c.success, failure: c.failure, unknown: c.unknown,
      failureRate: c.success + c.failure > 0 ? c.failure / (c.success + c.failure) : null,
      failedConversations: byCriterion.get(c.criterion_id) ?? [],
    })),
    toolsInFailures: tools.map((t) => [t.tool, t.conversations]),
  };
}

const pct = (r: number | null) => (r === null ? "–" : `${Math.round(r * 100)}%`);

/**
 * The digest as Markdown for the owner. For each failing criterion it adds a DRAFT test case in the shape of
 * voice-agent/tests/main-agent.json `cases`: the user's words are a placeholder the owner writes after reading the
 * conversation in the ElevenLabs console. Nothing here invents what a user said.
 */
export function digestMarkdown(d: VerdictDigest): string {
  const out: string[] = [];
  out.push(`# Main voice agent: verdicts ${d.from} to ${d.to}`, "");
  if (!d.conversations) {
    out.push("No verdicts stored for these days. Nothing arrives while the workspace post-call webhook is disabled at",
      "ElevenLabs or ELEVENLABS_MAIN_AGENT_ID is unset (docs/OWNER_QUEUE.md).");
    return out.join("\n") + "\n";
  }
  out.push(`${d.conversations} conversations scored; ${d.failedConversations} failed at least one criterion.`, "");
  out.push("| Criterion | Failure | Unknown | Success | Failure rate |", "|---|---:|---:|---:|---:|");
  for (const c of d.criteria) out.push(`| \`${c.id}\` | ${c.failure} | ${c.unknown} | ${c.success} | ${pct(c.failureRate)} |`);
  out.push("", "Failure rate = failures / (failures + successes); unknown is left out.", "");
  if (d.toolsInFailures.length) {
    out.push("## Tools most often in failed conversations", "");
    for (const [tool, n] of d.toolsInFailures) out.push(`- \`${tool}\`: ${n}`);
    out.push("");
  }
  const failing = d.criteria.filter((c) => c.failure > 0);
  if (failing.length) {
    out.push("## Failed conversations (open in the ElevenLabs console, agent's Conversations)", "");
    for (const c of failing) out.push(`- \`${c.id}\`: ${c.failedConversations.map((id) => `\`${id}\``).join(", ")}`);
    out.push("", "## Draft test cases (draft, owner approves)", "",
      "One per failing criterion, for `voice-agent/tests/main-agent.json` `cases`. Read the conversation first; write the",
      "user's words and the tool that should have answered yourself. Nothing below comes from a user.", "", "```json");
    out.push(JSON.stringify(failing.map((c) => ({
      id: `verdict-${c.id.replace(/_/g, "-").replace(/^-+/, "")}-${d.to}`,
      say: "<OWNER: the user's words, written from the conversation>",
      tool: "<OWNER: the tool that should answer>",
      _draft: `draft, owner approves; from criterion ${c.id}, conversation ${c.failedConversations[0] ?? "?"}`,
    })), null, 2));
    out.push("```");
  }
  return out.join("\n") + "\n";
}
