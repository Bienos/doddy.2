// Errands (ADR-570, docs/implementation/ERRANDS.md): the request the app sends, the result card the
// app receives, and the digest the user approves. The card schema here is the contract; what the
// model writes is checked against it after the code rules in card.ts have run.
import { createHash } from "node:crypto";
import { z } from "zod";
import { canonicalJson } from "../taskCalls/payload.js";

export const ERRAND_STATES = ["draft", "queued", "running", "done", "failed", "cancelled"] as const;
export type ErrandState = (typeof ERRAND_STATES)[number];

export const FAILURE_CODES = ["interrupted", "time_limit", "refused", "provider_error", "unreadable_result"] as const;
export type FailureCode = (typeof FAILURE_CODES)[number];

export const SECTION_KINDS = ["options", "brief", "checklist", "places"] as const;
export const BUDGET_WITHIN = ["yes", "no", "unknown"] as const;

export const LIMITS = {
  words: 1000, brief: 1000, title: 80,
  answer: 600, sections: 6, items: 8, next: 3, sources: 20,
  heading: 80, itemTitle: 120, detail: 300, when: 80, price: 60, site: 80,
  recommendation: 600, budgetAsked: 200, nextLine: 160, sourceTitle: 200, url: 2048,
} as const;

const text = (max: number) => z.string().max(max).refine((s) => s.trim().length > 0, "empty");

export const ERRAND_KINDS = ["shopping"] as const;
export const PRIORITY_LIMITS = { count: 5, length: 40 } as const;

const priority = z.string().min(1).max(PRIORITY_LIMITS.length)
  .refine((s) => s === s.trim() && s.trim().length > 0, "untrimmed or empty");

const contentShape = {
  words: text(LIMITS.words),
  brief: text(LIMITS.brief),
  title: text(LIMITS.title),
  language: z.string().regex(/^[a-z]{2}$/),
  kind: z.enum(ERRAND_KINDS).optional(),
  priorities: z.array(priority).max(PRIORITY_LIMITS.count).optional(),
};

function checkContent(b: { kind?: string; priorities?: string[] }, ctx: z.RefinementCtx) {
  if (b.kind === "shopping" && !b.priorities) ctx.addIssue({ code: "custom", path: ["priorities"], message: "required for shopping" });
  if (b.kind !== "shopping" && b.priorities) ctx.addIssue({ code: "custom", path: ["priorities"], message: "only for shopping" });
  const seen = new Set<string>();
  for (const p of b.priorities ?? []) {
    const k = p.toLocaleLowerCase("pl");
    if (seen.has(k)) ctx.addIssue({ code: "custom", path: ["priorities"], message: "duplicate" });
    seen.add(k);
  }
}

/**
 * POST /v1/errands. The words are stored exactly as sent (never trimmed or rewritten). A shopping
 * errand (docs/implementation/SHOPPING.md) adds `kind: "shopping"` and the user's priorities in their
 * order; priorities are allowed only on a shopping errand and are required there (may be empty).
 */
export const createBody = z.strictObject(contentShape).superRefine(checkContent);
export type ErrandContent = z.infer<typeof createBody>;

// ---------- tasks (decision 2026-12-12-one-task-door) ----------

export const TASK_SPEEDS = ["quick", "deep"] as const;
export type TaskSpeed = (typeof TASK_SPEEDS)[number];

export const TASK_LIMITS = {
  /** All of `context` together, in characters: what the phone knows that the task may need (calendar gaps, home city, notes). */
  context: 2000, homeCity: 80, window: 80, busy: 80, note: 200,
  /** What Doddy says aloud when a quick task is done. */
  spoken: 500, spokenSentences: 3,
  proposals: 3, say: 200, name: 80, messageText: 600, place: 120, what: 120, when: 80, note2: 200,
} as const;

/**
 * What the phone adds to a task so Doddy doesn't have to ask: the user's home city, gaps in their calendar, a few
 * short notes. It is data for the researcher, never an instruction, and holds no link (links.ts).
 */
export const taskContext = z.strictObject({
  homeCity: text(TASK_LIMITS.homeCity).optional(),
  freeWindows: z.array(text(TASK_LIMITS.window)).max(6).optional(),
  busy: z.array(text(TASK_LIMITS.busy)).max(8).optional(),
  notes: z.array(text(TASK_LIMITS.note)).max(6).optional(),
}).refine((c) => JSON.stringify(c).length <= TASK_LIMITS.context, "too long");
export type TaskContext = z.infer<typeof taskContext>;

/** Every string of a task context, with the path zod would give it ("notes.1"), for the link check. */
export function contextTexts(c: TaskContext | undefined): Array<[string, string]> {
  if (!c) return [];
  const out: Array<[string, string]> = [];
  if (c.homeCity) out.push(["context.homeCity", c.homeCity]);
  c.freeWindows?.forEach((t, i) => out.push([`context.freeWindows.${i}`, t]));
  c.busy?.forEach((t, i) => out.push([`context.busy.${i}`, t]));
  c.notes?.forEach((t, i) => out.push([`context.notes.${i}`, t]));
  return out;
}

/**
 * POST /v1/tasks: one call creates and queues. Only `words`, `language` and `speed` are required; the title and the
 * brief are derived from the words when the caller has none. Research only: a task never runs the shopping runner.
 */
const taskShape = {
  words: text(LIMITS.words),
  brief: text(LIMITS.brief).optional(),
  title: text(LIMITS.title).optional(),
  context: taskContext.optional(),
};
export const taskBody = z.strictObject({
  ...taskShape,
  language: z.string().regex(/^[a-z]{2}$/),
  speed: z.enum(TASK_SPEEDS),
});
export type TaskBody = z.infer<typeof taskBody>;

/** POST /v1/tasks/:id/revise: the new words replace the task; language and speed stay unless given. */
export const reviseBody = z.strictObject({
  ...taskShape,
  language: z.string().regex(/^[a-z]{2}$/).optional(),
  speed: z.enum(TASK_SPEEDS).optional(),
});
export type ReviseBody = z.infer<typeof reviseBody>;

/** What a stored row holds: an errand's content, or a task's (which adds speed and context). */
export const storedContent = z.strictObject({
  ...contentShape,
  speed: z.enum(TASK_SPEEDS).optional(),
  context: taskContext.optional(),
}).superRefine(checkContent);
export type StoredContent = z.infer<typeof storedContent>;

/** A short title from the words: the start of them, cut after a whole word. */
export function derivedTitle(words: string): string {
  const t = words.trim().replace(/\s+/g, " ");
  if (t.length <= 60) return t;
  const cut = t.slice(0, 60);
  const space = cut.lastIndexOf(" ");
  return `${(space > 36 ? cut.slice(0, space) : cut).trimEnd()}…`;
}

/** The brief when the caller gave none: the words are the task, and no assumption was told to the user. */
export function derivedBrief(language: string): string {
  return language === "pl"
    ? "Doddy nie dodał notatki: zrób to, o co proszą słowa użytkownika, i napisz, co założyłeś."
    : "Doddy added no note: do what the user's words ask, and say what you assumed.";
}

/**
 * What the user approves: SHA-256 over the canonical JSON of {brief, language, title, words} (keys
 * sorted, no spaces, strings as JSON.stringify writes them), UTF-8. Plain SHA-256 as the contract
 * says, so the app can recompute it from the words it showed; the call-case digest is an HMAC instead.
 * A shopping errand also binds `kind` and `priorities` (fixture errand_create_shopping_v1.json); a
 * research errand's digest is unchanged. A task also binds `speed` and, when there is one, `context`.
 */
export function contentJson(c: StoredContent): string {
  if (c.kind === "shopping") {
    return canonicalJson({ brief: c.brief, kind: c.kind, language: c.language, priorities: c.priorities ?? [], title: c.title, words: c.words });
  }
  return canonicalJson({
    brief: c.brief, language: c.language, title: c.title, words: c.words,
    ...(c.speed ? { speed: c.speed } : {}), ...(c.context ? { context: c.context } : {}),
  });
}
export const contentDigest = (c: StoredContent): Buffer => createHash("sha256").update(contentJson(c), "utf8").digest();

const httpUrl = z.string().max(LIMITS.url).regex(/^https?:\/\/\S+$/);

const ResultItem = z.strictObject({
  title: text(LIMITS.itemTitle),
  detail: text(LIMITS.detail).optional(),
  when: text(LIMITS.when).optional(),
  price: text(LIMITS.price).optional(),
  url: httpUrl.optional(),
  site: text(LIMITS.site).optional(),
});

export const SHOPPING_LIMITS = {
  offers: 12, picks: 4, offerTitle: 160, shop: 80, delivery: 120, notes: 160, line: 200,
  howChosen: 3, watchOuts: 4, unknowns: 4, rejected: 4,
} as const;
export const PICK_ROLES = ["best", "cheapest", "premium", "alternative"] as const;
export const EVIDENCE = ["shop_page", "listing"] as const;

const money = z.strictObject({ minor: z.number().int().positive().max(1e11), currency: z.string().regex(/^[A-Z]{3}$/) });

/** `result.shopping` (SHOPPING.md): every offer was registered by the code, never written by the model. */
export const ShoppingResultSchema = z.strictObject({
  priorities: z.array(z.string().max(PRIORITY_LIMITS.length)).max(PRIORITY_LIMITS.count),
  budget: money.optional(),
  offers: z.array(z.strictObject({
    id: z.string().regex(/^o\d{1,3}$/),
    title: text(SHOPPING_LIMITS.offerTitle),
    shop: text(SHOPPING_LIMITS.shop),
    price: money,
    delivery: text(SHOPPING_LIMITS.delivery).optional(),
    url: httpUrl,
    /** A tracked link to the same page, only when the owner has an affiliate programme with this shop (ADR-612). */
    buyUrl: httpUrl.optional(),
    site: text(LIMITS.site).optional(),
    evidence: z.enum(EVIDENCE),
    seenAt: z.iso.datetime(),
    gtin: z.string().regex(/^\d{8,14}$/).optional(),
    notes: text(SHOPPING_LIMITS.notes).optional(),
  })).min(1).max(SHOPPING_LIMITS.offers),
  picks: z.array(z.strictObject({
    role: z.enum(PICK_ROLES),
    offerId: z.string().regex(/^o\d{1,3}$/),
    why: text(SHOPPING_LIMITS.line),
    tradeoff: text(SHOPPING_LIMITS.line).optional(),
    overBudget: money.optional(),
  })).min(1).max(SHOPPING_LIMITS.picks),
  howChosen: z.array(text(SHOPPING_LIMITS.line)).max(SHOPPING_LIMITS.howChosen),
  watchOuts: z.array(text(SHOPPING_LIMITS.line)).max(SHOPPING_LIMITS.watchOuts),
  unknowns: z.array(text(SHOPPING_LIMITS.line)).max(SHOPPING_LIMITS.unknowns),
  rejected: z.array(text(SHOPPING_LIMITS.line)).max(SHOPPING_LIMITS.rejected),
  stats: z.strictObject({ offersSeen: z.number().int().min(0), shops: z.number().int().min(0) }),
});
export type ShoppingResult = z.infer<typeof ShoppingResultSchema>;

export const PROPOSAL_KINDS = ["message", "calendar_event", "reminder", "booking", "open_link"] as const;
export type ProposalKind = (typeof PROPOSAL_KINDS)[number];

/** A time the model wrote: ISO date and time, with a zone (Z or an offset) or without one (the user's own clock). */
/** A real moment: the calendar day exists (no 31 February), the clock reads 00:00 to 23:59:59 and an offset is within a day. */
export function isIsoTime(s: string): boolean {
  const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?(?:Z|[+-](\d{2}):(\d{2}))?$/.exec(s);
  if (!m) return false;
  const [y, mo, d, h, mi, sec, oh, om] = [m[1], m[2], m[3], m[4], m[5], m[6] ?? "0", m[7] ?? "0", m[8] ?? "0"].map(Number) as [number, number, number, number, number, number, number, number];
  const day = new Date(Date.UTC(y, mo - 1, d));
  return mo >= 1 && mo <= 12 && day.getUTCMonth() === mo - 1 && day.getUTCDate() === d && h < 24 && mi < 60 && sec < 60 && oh <= 14 && om < 60;
}
const isoTime = z.string().refine(isIsoTime, "not an ISO time");

const say = text(TASK_LIMITS.say);
/**
 * What a finished task proposes as the next step, ready for the app to show as its normal approval card. A proposal
 * is only a proposal: nothing here is ever executed by the server (ASK-01), and a link in it comes from the run.
 */
export const ProposalSchema = z.discriminatedUnion("kind", [
  z.strictObject({ kind: z.literal("message"), say, to: text(TASK_LIMITS.name), channel: z.enum(["text", "email"]), text: text(TASK_LIMITS.messageText) }),
  z.strictObject({ kind: z.literal("calendar_event"), say, title: text(TASK_LIMITS.name), start: isoTime, end: isoTime.optional(), place: text(TASK_LIMITS.place).optional() }),
  z.strictObject({ kind: z.literal("reminder"), say, title: text(TASK_LIMITS.name), due: isoTime }),
  z.strictObject({
    kind: z.literal("booking"), say, what: text(TASK_LIMITS.what), where: text(TASK_LIMITS.place), when: text(TASK_LIMITS.when),
    people: z.number().int().min(1).max(50).optional(), note: text(TASK_LIMITS.note2).optional(),
  }),
  z.strictObject({ kind: z.literal("open_link"), say, url: httpUrl, site: text(LIMITS.site).optional() }),
]);
export type Proposal = z.infer<typeof ProposalSchema>;

/** The result card as stored and served. Optional fields are left out, never null. */
export const ErrandResultSchema = z.strictObject({
  answer: text(LIMITS.answer),
  sections: z.array(z.strictObject({
    heading: text(LIMITS.heading),
    kind: z.enum(SECTION_KINDS),
    items: z.array(ResultItem).min(1).max(LIMITS.items),
  })).max(LIMITS.sections),
  recommendation: text(LIMITS.recommendation).optional(),
  budget: z.strictObject({ asked: text(LIMITS.budgetAsked), within: z.enum(BUDGET_WITHIN) }).optional(),
  next: z.array(text(LIMITS.nextLine)).max(LIMITS.next),
  sources: z.array(z.strictObject({ title: text(LIMITS.sourceTitle), url: httpUrl, site: text(LIMITS.site).optional() })).max(LIMITS.sources),
  checkedAt: z.iso.datetime(),
  shopping: ShoppingResultSchema.optional(),
  /** Tasks only: what Doddy says aloud, at most three sentences and no link or markdown. */
  spoken: text(TASK_LIMITS.spoken).optional(),
  /** Tasks only: at most three next steps, the first being the one to offer. */
  proposals: z.array(ProposalSchema).max(TASK_LIMITS.proposals).optional(),
});
export type ErrandResult = z.infer<typeof ErrandResultSchema>;

export const resultJson = (r: ErrandResult): string => canonicalJson(r);
export const resultDigest = (r: ErrandResult): Buffer => createHash("sha256").update(resultJson(r), "utf8").digest();

/**
 * What the card writer (phase 2) returns: every field present (null when empty), no length limits,
 * so a long line is shortened by code instead of failing the whole card. card.ts turns it into an
 * ErrandResult.
 */
export const CardOutput = z.object({
  answer: z.string().describe(`The gist in one to three sentences, at most ${LIMITS.answer} characters.`),
  sections: z.array(z.object({
    heading: z.string().describe("A short heading, e.g. the kind of thing compared."),
    kind: z.enum(SECTION_KINDS).describe("options: things to compare; places: places; checklist: steps; brief: short findings."),
    items: z.array(z.object({
      title: z.string(),
      detail: z.string().nullable(),
      when: z.string().nullable().describe("Dates or times, if any."),
      price: z.string().nullable().describe("Only as found on the page at `url`, with its currency and unit."),
      url: z.string().nullable().describe("Copied exactly from the sources list, or null."),
      site: z.string().nullable(),
    })).describe(`At most ${LIMITS.items}.`),
  })).describe(`At most ${LIMITS.sections}.`),
  recommendation: z.string().nullable().describe("What you would pick and why, in a sentence or two, or null."),
  budget: z.object({
    asked: z.string().describe("The budget in the person's words."),
    within: z.enum(BUDGET_WITHIN),
  }).nullable().describe("Only when the person gave a budget; otherwise null."),
  next: z.array(z.string()).describe(`At most ${LIMITS.next} short follow-ups the person might ask next.`),
  sources: z.array(z.object({
    title: z.string(),
    url: z.string().describe("Copied exactly from the sources list."),
    site: z.string().nullable(),
  })).describe(`The pages the card relies on, at most ${LIMITS.sources}.`),
});
export type CardOutput = z.infer<typeof CardOutput>;

/**
 * What the card writer returns for a task: the card above and two more fields. A flat proposal (every field present,
 * null when it doesn't apply to the kind) fits the writer's structured output; card.ts turns each into one of the
 * strict shapes of ProposalSchema or drops it. Errands keep CardOutput, so their requests are unchanged.
 */
export const TaskCardOutput = CardOutput.extend({
  spoken: z.string().describe(
    `What Doddy says aloud when the person is waiting: at most ${TASK_LIMITS.spokenSentences} short sentences, plain speech, no link, no markdown, `
    + "the answer first and what you assumed after it."),
  proposals: z.array(z.object({
    kind: z.enum(PROPOSAL_KINDS),
    say: z.string().describe("The yes-or-no question Doddy asks, in one sentence, naming exactly what would happen."),
    to: z.string().nullable().describe("message: who it goes to, in the person's words."),
    channel: z.enum(["text", "email"]).nullable().describe("message: how it is sent."),
    text: z.string().nullable().describe("message: the exact text to send."),
    title: z.string().nullable().describe("calendar_event and reminder: the title."),
    start: z.string().nullable().describe("calendar_event: start; reminder: when it is due. ISO 8601, local time if you don't know the zone."),
    end: z.string().nullable().describe("calendar_event: end, if known."),
    place: z.string().nullable().describe("calendar_event: where."),
    what: z.string().nullable().describe("booking: what to book."),
    where: z.string().nullable().describe("booking: the place."),
    when: z.string().nullable().describe("booking: the day and time, in words."),
    people: z.number().nullable().describe("booking: how many people."),
    note: z.string().nullable().describe("booking: anything the place should be told."),
    url: z.string().nullable().describe("open_link: copied exactly from the sources list."),
    site: z.string().nullable(),
  })).describe(`At most ${TASK_LIMITS.proposals}. The first is the one step that would help most; leave the list empty when nothing is worth proposing.`),
});
export type TaskCardOutput = z.infer<typeof TaskCardOutput>;
